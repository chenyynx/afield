import { spawn } from "node:child_process";
import { closeSync, lstatSync, openSync, readSync, readdirSync, realpathSync, statSync } from "node:fs";
import os from "node:os";
import path from "node:path";

import { inheritedEnv } from "../../common/child-env.js";
import { cumulativeChanges, type CumulativeResult } from "./cumulative-diff.js";
import type { ChangeRow } from "./session-rows.js";
import {
  editChains,
  encodedSize,
  literallyUnder,
  MAX_CHANGES_BYTES,
  MAX_CHANGES_FILES,
  MAX_CHANGES_RESPONSE_BYTES,
  turnChanges,
  type ChangesFilePayload,
  type ChangesPayload,
} from "./turn-changes.js";

/**
 * Files the session edited that a repository's `git diff` can never show
 * (memory notes, scratch files, `.gitignore`d files), ported from v2's
 * `git_ops._outside_repo_paths` and the server's outside-repository merge.
 *
 * The connector owns both the workspace and the timeline in v3, so the
 * classification and the merge run here without a round trip.
 */

const MAX_CLASSIFY_PATHS = 500;
const MAX_CLASSIFY_PATH_CHARS = 4096;
const MAX_CLASSIFY_TOTAL_CHARS = 256 * 1024;
const MAX_CLASSIFY_ALIAS_CHARS = 256 * 1024;
const CLASSIFY_BUDGET_MS = 5_000;
const MAX_PATHSPEC_CHARS_PER_CALL = 64 * 1024;
const MAX_LS_FILES_BYTES = 1_000_000;

const CASE_INSENSITIVE_NAMES = process.platform === "win32" || process.platform === "darwin";

export interface OutsideClassifyReply {
  outside: string[];
  aliases: Record<string, string>;
  ignored: string[];
  incomplete: boolean;
}

function expandHome(raw: string): string {
  if (raw === "~") return os.homedir();
  if (raw.startsWith("~/")) return path.join(os.homedir(), raw.slice(2));
  return raw;
}

/** `resolve(strict=False)`: resolve symlinks in the existing prefix, keep the tail lexical. */
function resolveNonStrict(target: string): string {
  try {
    return realpathSync(target);
  } catch {
    // fall through to resolve the parent
  }
  const tail: string[] = [];
  let current = path.resolve(target);
  for (;;) {
    const parent = path.dirname(current);
    if (parent === current) return path.join(current, ...tail.reverse());
    tail.push(path.basename(current));
    try {
      return path.join(realpathSync(parent), ...tail.reverse());
    } catch {
      current = parent;
    }
  }
}

function lexists(target: string): boolean {
  try {
    lstatSync(target);
    return true;
  } catch {
    return false;
  }
}

function isGitMarkerName(name: string): boolean {
  return (CASE_INSENSITIVE_NAMES ? name.toLowerCase() : name) === ".git";
}

/** How the host's default volumes compare names (APFS/NTFS: NFC + case-folded). */
function nameKey(name: string): string {
  if (!CASE_INSENSITIVE_NAMES) return name;
  return name.normalize("NFC").toLowerCase();
}

/** Whether the path could be a file on a diff page (a regular file, or nothing yet). */
function isShownKind(target: string): boolean {
  try {
    const info = statSync(target);
    return info.isFile();
  } catch {
    return true;
  }
}

/** Whether `dir/.git` can make git treat `dir` as a repository (non-empty only). */
function validGitMarker(dir: string): boolean {
  const marker = path.join(dir, ".git");
  let info;
  try {
    info = lstatSync(marker);
  } catch {
    return false;
  }
  if (info.isSymbolicLink()) {
    try {
      info = statSync(marker);
    } catch {
      return false;
    }
  }
  if (info.isDirectory()) {
    try {
      return statSync(path.join(marker, "HEAD")).isFile();
    } catch {
      return false;
    }
  }
  if (!info.isFile()) return false;
  let text: string;
  let fd: number | null = null;
  try {
    fd = openSync(marker, "r");
    const buf = Buffer.alloc(4096 + 16);
    const bytes = readSync(fd, buf, 0, buf.length, 0);
    text = buf.subarray(0, bytes).toString("utf8").trim();
  } catch {
    return false;
  } finally {
    if (fd !== null) {
      try {
        closeSync(fd);
      } catch {
        // ignore close failures
      }
    }
  }
  if (!text.startsWith("gitdir:")) return false;
  let target = text.slice("gitdir:".length).trim();
  if (!path.isAbsolute(target)) target = path.join(dir, target);
  try {
    return statSync(target).isDirectory();
  } catch {
    return false;
  }
}

type Verdict = "inside" | "nested" | "internal" | "outside";

/** Where `candidate` sits relative to the repository identified by `repoKey` (dev, ino). */
function ownedByRepo(candidate: string, repoKey: { dev: bigint; ino: bigint }): Verdict {
  let current = path.dirname(candidate);
  let nested = false;
  for (;;) {
    let info: { dev: bigint; ino: bigint } | null = null;
    try {
      const st = statSync(current, { bigint: true });
      info = { dev: st.dev, ino: st.ino };
    } catch {
      info = null;
    }
    if (info && info.dev === repoKey.dev && info.ino === repoKey.ino) return nested ? "nested" : "inside";
    if (isGitMarkerName(path.basename(current))) return "internal";
    if (info && !nested && validGitMarker(current)) nested = true;
    const parent = path.dirname(current);
    if (parent === current) return "outside";
    current = parent;
  }
}

function identityKey(candidate: string): string {
  try {
    const info = statSync(candidate, { bigint: true });
    return `inode:${info.dev}:${info.ino}`;
  } catch {
    return `path:${candidate}`;
  }
}

function gitEnv(): NodeJS.ProcessEnv {
  return {
    ...inheritedEnv(),
    GIT_OPTIONAL_LOCKS: "0",
    GIT_TERMINAL_PROMPT: "0",
    GIT_PAGER: "cat",
    LC_ALL: "C",
  };
}

function runGitCapped(
  cwd: string,
  args: readonly string[],
  maxBytes: number,
  timeoutMs: number,
): Promise<{ stdout: Buffer; capped: boolean }> {
  return new Promise((resolve) => {
    const child = spawn("git", ["-C", cwd, ...args], {
      env: gitEnv(),
      stdio: ["ignore", "pipe", "ignore"],
      windowsHide: true,
    });
    const chunks: Buffer[] = [];
    let size = 0;
    let capped = false;
    let finished = false;
    const finish = (): void => {
      if (finished) return;
      finished = true;
      clearTimeout(timer);
      resolve({ stdout: Buffer.concat(chunks, Math.min(size, maxBytes + 1)), capped });
    };
    const timer = setTimeout(() => {
      capped = true;
      child.kill("SIGKILL");
    }, Math.max(1, timeoutMs));
    child.stdout.on("data", (chunk: Buffer) => {
      if (capped) return;
      chunks.push(chunk);
      size += chunk.length;
      if (size > maxBytes) {
        capped = true;
        child.kill("SIGKILL");
      }
    });
    child.on("error", () => {
      capped = true;
      finish();
    });
    child.on("close", () => finish());
  });
}

/** The repository-relative paths git itself lists (tracked, or untracked and not ignored). */
async function gitListed(repo: string, relative: readonly string[], deadline: number): Promise<Set<string> | null> {
  const listed = new Set<string>();
  let batch: string[] = [];
  let size = 0;
  const flush = async (): Promise<boolean> => {
    if (batch.length === 0) return true;
    const remaining = deadline - Date.now();
    if (remaining <= 200) return false;
    const run = await runGitCapped(
      repo,
      ["--literal-pathspecs", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", ...batch],
      MAX_LS_FILES_BYTES,
      remaining,
    );
    if (run.capped) {
      // A cut listing cannot say a later path is absent: treat it as no answer.
      return false;
    }
    for (const entry of run.stdout.toString("utf8").split("\u0000")) {
      if (entry) listed.add(entry);
    }
    batch = [];
    size = 0;
    return true;
  };
  for (const rel of relative) {
    if (size + rel.length > MAX_PATHSPEC_CHARS_PER_CALL && !(await flush())) return null;
    batch.push(rel);
    size += rel.length + 1;
  }
  if (!(await flush())) return null;
  return listed;
}

/** `relative` respelled with the names actually stored on disk (case-insensitive hosts only). */
function onDiskRelative(
  repo: string,
  relative: string,
  listings: Map<string, string[] | null>,
): string | null {
  let current = repo;
  const parts: string[] = [];
  for (const part of relative.split("/")) {
    if (part === "" || part === ".") continue;
    if (!listings.has(current)) {
      try {
        listings.set(current, readdirSync(current));
      } catch {
        listings.set(current, null);
      }
    }
    const names = listings.get(current);
    if (!names) return null;
    let match: string | undefined = names.includes(part) ? part : undefined;
    if (match === undefined) {
      const wanted = nameKey(part);
      match = names.find((name) => nameKey(name) === wanted);
    }
    if (match === undefined) return null;
    parts.push(match);
    current = path.join(current, match);
  }
  return parts.length > 0 ? parts.join("/") : null;
}

/**
 * The given paths that this repository's diff can never show, or null when
 * the repository itself could not be identified. Only stats, directory
 * listings (case-insensitive hosts), reading a `.git` file's `gitdir:` line
 * and read-only `git ls-files` runs happen here; no file content is read.
 */
export async function classifyOutsidePaths(
  root: string,
  repo: string,
  rawPaths: readonly string[] | undefined,
  budgetSeconds?: number,
): Promise<OutsideClassifyReply | null> {
  if (!Array.isArray(rawPaths)) return null;
  let repoResolved: string;
  let repoKey: { dev: bigint; ino: bigint };
  try {
    const st = statSync(repo, { bigint: true });
    repoKey = { dev: st.dev, ino: st.ino };
    repoResolved = realpathSync(repo);
  } catch {
    return null;
  }
  let budgetMs = CLASSIFY_BUDGET_MS;
  if (typeof budgetSeconds === "number" && Number.isFinite(budgetSeconds)) {
    budgetMs = Math.min(budgetMs, Math.max(0, budgetSeconds * 1000));
  }
  const deadline = Date.now() + budgetMs;
  let incomplete = rawPaths.length > MAX_CLASSIFY_PATHS;
  let total = 0;
  interface ClassRow {
    raw: string;
    candidate: string;
    verdict: Verdict;
    relative: string | null;
  }
  const rows: ClassRow[] = [];
  const seen = new Set<string>();
  for (const raw of rawPaths.slice(0, MAX_CLASSIFY_PATHS)) {
    if (typeof raw !== "string" || !raw.trim() || seen.has(raw)) continue;
    if (raw.length > MAX_CLASSIFY_PATH_CHARS || raw.includes("\u0000")) {
      incomplete = true;
      continue;
    }
    if (total + raw.length > MAX_CLASSIFY_TOTAL_CHARS || Date.now() > deadline) {
      incomplete = true;
      break;
    }
    total += raw.length;
    seen.add(raw);
    let candidate: string;
    try {
      const expanded = expandHome(raw);
      candidate = resolveNonStrict(path.isAbsolute(expanded) ? expanded : path.join(root, expanded));
    } catch {
      continue;
    }
    if (!isShownKind(candidate)) continue;
    const verdict = ownedByRepo(candidate, repoKey);
    if (verdict === "internal") continue;
    let relative: string | null = null;
    const rel = path.relative(repoResolved, candidate);
    if (rel !== "" && rel !== "." && rel !== ".." && !rel.startsWith(".." + path.sep) && !path.isAbsolute(rel)) {
      relative = rel.split(path.sep).join("/");
    }
    rows.push({ raw, candidate, verdict, relative });
  }

  const toAsk = rows
    .filter(
      (row) =>
        row.relative !== null &&
        (row.verdict === "nested" || (row.verdict === "inside" && lexists(row.candidate))),
    )
    .map((row) => row.relative!);
  let listed: Set<string> | null = toAsk.length > 0 ? await gitListed(repo, toAsk, deadline) : new Set<string>();
  if (listed === null) incomplete = true;
  const keys = new Set<string>(listed ? [...listed].map(nameKey) : []);
  const respelled = new Map<string, string>();
  if (listed !== null && CASE_INSENSITIVE_NAMES) {
    const listings = new Map<string, string[] | null>();
    for (const row of rows) {
      if (
        row.relative === null ||
        (row.verdict !== "inside" && row.verdict !== "nested") ||
        keys.has(nameKey(row.relative)) ||
        !lexists(row.candidate)
      ) {
        continue;
      }
      if (Date.now() > deadline) {
        incomplete = true;
        break;
      }
      const stored = onDiskRelative(repoResolved, row.relative, listings);
      if (stored !== null && stored !== row.relative) respelled.set(row.relative, stored);
    }
    if (respelled.size > 0) {
      const again = await gitListed(repo, [...new Set(respelled.values())], deadline);
      if (again === null) {
        listed = null;
        incomplete = true;
      } else {
        for (const rel of again) keys.add(nameKey(rel));
      }
    }
  }
  const gitLists = (relative: string | null): boolean => {
    if (relative === null) return false;
    if (keys.has(nameKey(relative))) return true;
    const stored = respelled.get(relative);
    return stored !== undefined && keys.has(nameKey(stored));
  };

  const outside: string[] = [];
  const aliases: Record<string, string> = {};
  const ignored: string[] = [];
  const byIdentity = new Map<string, string>();
  let aliasChars = 0;
  for (const row of rows) {
    let isIgnored = false;
    let isOutside: boolean;
    if (row.verdict === "nested") {
      // Git's listing wins; without it the nested checkout owns the file.
      isOutside = listed === null || !gitLists(row.relative);
    } else if (row.verdict === "inside") {
      isIgnored = listed !== null && row.relative !== null && !gitLists(row.relative) && lexists(row.candidate);
      isOutside = isIgnored;
    } else {
      isOutside = true;
    }
    if (!isOutside) continue;
    const key = identityKey(row.candidate);
    const primary = byIdentity.get(key);
    if (primary === undefined) {
      byIdentity.set(key, row.raw);
      outside.push(row.raw);
      if (isIgnored) ignored.push(row.raw);
    } else if (aliasChars + primary.length > MAX_CLASSIFY_ALIAS_CHARS) {
      // This spelling stays in the repository's bucket; the answer says so.
      incomplete = true;
    } else {
      aliasChars += primary.length;
      aliases[row.raw] = primary;
    }
  }
  return { outside, aliases, ignored, incomplete };
}

function withOutsideFlag(result: ChangesPayload, incomplete: boolean, windowed: boolean): ChangesPayload {
  let flagged = result;
  const entries: Array<readonly ["outside_incomplete" | "outside_windowed", boolean]> = [
    ["outside_incomplete", incomplete],
    ["outside_windowed", windowed],
  ];
  for (const [key, on] of entries) {
    if (!on) continue;
    const candidate: ChangesPayload = { ...flagged, [key]: true };
    if (encodedSize(candidate) <= MAX_CHANGES_RESPONSE_BYTES) flagged = candidate;
  }
  return flagged;
}

export interface OutsideMergeInput {
  cwd: string;
  result: ChangesPayload;
  reply: OutsideClassifyReply | null;
  candidates: readonly string[];
  candidatesIncomplete: boolean;
  rows: readonly ChangeRow[];
  rowsTruncated: boolean;
  deadlineAt?: number;
}

const MIN_CUMULATIVE_MS = 1000;
const CUMULATIVE_TIMEOUT_MS = 20_000;

/**
 * Merge the session's edits outside the repository into its git page.
 * Appended after the git files with `outside_repo: true` and their own
 * `source`; `truncated` stays the git page's own verdict, incompleteness is
 * reported through `outside_incomplete` / `outside_windowed`.
 */
export async function withOutsideRepoFiles(input: OutsideMergeInput): Promise<ChangesPayload> {
  const { cwd, result, reply, candidates, rows } = input;
  let incomplete = input.candidatesIncomplete || reply?.incomplete === true;
  const windowed = input.rowsTruncated;
  if (!reply) return withOutsideFlag(result, incomplete, windowed);
  const gitFiles = result.files;
  const allowed = new Set(candidates);
  const primaries = [...new Set(reply.outside)].filter(
    (entry): entry is string => typeof entry === "string" && allowed.has(entry),
  );
  const groups = new Map<string, string[]>();
  for (const primary of primaries) groups.set(primary, [primary]);
  for (const [spelling, primary] of Object.entries(reply.aliases)) {
    if (allowed.has(spelling) && groups.has(primary) && !groups.has(spelling)) {
      groups.get(primary)!.push(spelling);
    }
  }
  const repoRoot = result.root;
  const taken = new Set<string>();
  for (const file of gitFiles) {
    for (const value of [file.path, file.old_path]) {
      if (typeof value !== "string" || !value) continue;
      taken.add(value);
      if (repoRoot.startsWith("/")) taken.add(path.normalize(path.join(repoRoot, value)));
    }
  }
  const ignoredPrimaries = new Set(reply.ignored.filter((entry) => groups.has(entry)));
  const alias = new Map<string, string>();
  const ignored = new Set<string>();
  for (const [primary, members] of groups) {
    if (members.some((member) => taken.has(member))) continue;
    const shown = members.find((member) => literallyUnder(cwd, member)) ?? members[0]!;
    for (const member of members) alias.set(member, shown);
    if (ignoredPrimaries.has(primary)) ignored.add(shown);
  }
  const only = new Set(alias.values());
  if (only.size === 0) return withOutsideFlag(result, incomplete, windowed);
  if (result.truncated) return withOutsideFlag(result, true, windowed);

  const chainOnly = new Set([...only].filter((entry) => literallyUnder(cwd, entry)));
  const chains = input.rowsTruncated || chainOnly.size === 0 ? [] : editChains(rows, cwd, { only: chainOnly, alias });
  let cumulative: CumulativeResult | null = null;
  if (chains.length > 0) {
    const remaining = (input.deadlineAt ?? Number.POSITIVE_INFINITY) - Date.now();
    if (remaining >= MIN_CUMULATIVE_MS) {
      try {
        cumulative = await cumulativeChanges(cwd, chains, {
          deadlineAt: Math.min(Date.now() + CUMULATIVE_TIMEOUT_MS, input.deadlineAt ?? Number.POSITIVE_INFINITY),
        });
      } catch {
        cumulative = null;
      }
    }
  }
  const fallback = turnChanges(rows, cwd, {
    truncatedRows: input.rowsTruncated,
    only,
    alias,
    maxChars: Number.MAX_SAFE_INTEGER,
  });
  const ordered = new Map<string, { file: ChangesFilePayload; source: string }>();
  for (const file of fallback?.files ?? []) ordered.set(file.path, { file, source: "turn" });
  for (const file of cumulative?.files ?? []) {
    if (file && typeof file.path === "string" && chainOnly.has(file.path)) {
      ordered.set(file.path, { file, source: "cumulative" });
    }
  }
  if (ordered.size === 0) return withOutsideFlag(result, incomplete, windowed);

  let remainingFiles = MAX_CHANGES_FILES - gitFiles.length;
  let remainingBytes =
    MAX_CHANGES_BYTES -
    gitFiles.reduce(
      (sum, file) => sum + Buffer.byteLength(typeof file.patch === "string" ? file.patch : "", "utf8"),
      0,
    );
  const recency = new Map<string, number>();
  candidates.forEach((candidate, index) => {
    const shown = alias.get(candidate);
    if (shown !== undefined) recency.set(shown, Math.max(recency.get(shown) ?? -1, index));
  });
  const display = new Map<string, number>();
  let displayIndex = 0;
  for (const filePath of ordered.keys()) display.set(filePath, displayIndex++);
  const newestFirst = [...ordered.entries()].sort(
    (a, b) => (recency.get(b[0]) ?? -1) - (recency.get(a[0]) ?? -1),
  );
  let added: ChangesFilePayload[] = [];
  for (const [filePath, { file, source }] of newestFirst) {
    if (taken.has(filePath)) continue;
    const patch = typeof file.patch === "string" ? file.patch : "";
    const size = Buffer.byteLength(patch, "utf8");
    if (remainingFiles <= 0 || size > remainingBytes) {
      incomplete = true;
      continue;
    }
    remainingFiles -= 1;
    remainingBytes -= size;
    taken.add(filePath);
    added.push({ ...file, source, outside_repo: true, ...(ignored.has(filePath) ? { ignored: true } : {}) });
  }
  const baseSize = encodedSize({ ...result, outside_incomplete: true, outside_windowed: true }) + 8;
  if (baseSize > MAX_CHANGES_RESPONSE_BYTES) {
    if (added.length > 0) incomplete = true;
    added = [];
  } else {
    const sizes = added.map((file) => encodedSize(file) + 1);
    let total = baseSize + sizes.reduce((a, b) => a + b, 0);
    while (added.length > 0 && total > MAX_CHANGES_RESPONSE_BYTES) {
      added.pop();
      total -= sizes.pop()!;
      incomplete = true;
    }
  }
  if (added.length === 0) return withOutsideFlag(result, incomplete, windowed);
  added.sort((a, b) => (display.get(a.path) ?? 0) - (display.get(b.path) ?? 0));
  const merged: ChangesPayload = { ...result, files: [...gitFiles, ...added], file_count: gitFiles.length + added.length };
  return withOutsideFlag(merged, incomplete, windowed);
}
