import { execFile } from "node:child_process";
import { constants as fsConstants } from "node:fs";
import * as fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";

import { inheritedEnv } from "../../common/child-env.js";
import { DeviceOpsError } from "../device/device-ops.js";

/**
 * Read-only Git diff + scope engine for the Changes sheet.
 *
 * Ported from the v2 connector's `local/git_ops.py` with the same fixed
 * subcommands, caps and response shapes. The workspace is read-only here:
 * every git invocation is a fixed `diff` / `rev-parse` / `merge-base` / `log`
 * / `ls-files` / `for-each-ref` / `symbolic-ref`, never a shell, and paths
 * come from `git` itself (never from the model's text).
 */

export const CHANGES_DEFAULT_MAX_BYTES = 2 * 1024 * 1024;
export const CHANGES_DEFAULT_MAX_FILES = 500;

const MAX_PATCH_CHARS_PER_FILE = 256_000;
const MAX_UNTRACKED_BYTES = 256_000;
const MAX_UNTRACKED_FILES = 200;
const MAX_LS_FILES_BYTES = 1_000_000;
const MAX_FALLBACK_PATHS = 64;
const MAX_SCOPE_COMMITS = 50;
const MAX_SCOPE_SUBJECT_CHARS = 200;
const SCOPES_BUDGET_MS = 12_000;
const SCOPES_STEP_TIMEOUT_MS = 5_000;
const GIT_TIMEOUT_MS = 20_000;
const EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904";
const REVISION_RE = /^[A-Za-z0-9_][A-Za-z0-9_./~^@{}-]{0,199}$/;
// eslint-disable-next-line no-control-regex
const CONTROL_RE = /[\u0000-\u001f\u007f]/;
const SHA_RE = /^(?:[0-9a-f]{40}|[0-9a-f]{64})$/;
const INTEGRATION_REFS = ["origin/core", "origin/main", "origin/master"] as const;

export type ChangesFileStatus = "modified" | "added" | "deleted" | "renamed";

export interface ChangesFile {
  path: string;
  oldPath: string | null;
  status: ChangesFileStatus;
  added: number;
  removed: number;
  binary: boolean;
  patch: string;
  truncated: boolean;
}

export interface ChangesDiffResult {
  isGit: boolean;
  root: string;
  base: string;
  head: string | null;
  files: ChangesFile[];
  fileCount: number;
  truncated: boolean;
}

export interface ChangesScopeOption {
  id: string;
  source: string;
  base: string | null;
  head: string | null;
}

export interface ChangesScopeCommit {
  sha: string;
  shortSha: string;
  subject: string;
  authorTime: string;
  parents: string[];
}

export interface ChangesScopesResult {
  supported: true;
  isGit: boolean;
  root: string;
  branch: string | null;
  upstream: string | null;
  base: string | null;
  baseRef: string | null;
  options: ChangesScopeOption[];
  commits: ChangesScopeCommit[];
  commitsTruncated: boolean;
}

export interface ChangesDiffParams {
  root: string;
  base?: string | null;
  head?: string | null;
  maxBytes?: number;
  maxFiles?: number;
  /** Edited paths of the session (the repository may sit below the workspace root). */
  paths?: readonly string[];
}

interface GitRun {
  code: number;
  stdout: Buffer;
  stderr: string;
  truncated: boolean;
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
  root: string,
  args: readonly string[],
  maxBytes: number,
  timeoutMs: number,
): Promise<GitRun> {
  return new Promise((resolve, reject) => {
    execFile(
      "git",
      ["-C", root, "-c", "core.quotePath=false", ...args],
      {
        encoding: "buffer",
        maxBuffer: maxBytes + 1,
        timeout: timeoutMs,
        windowsHide: true,
        env: gitEnv(),
      },
      (error, stdout, stderr) => {
        const out = Buffer.isBuffer(stdout) ? stdout : Buffer.from(stdout ?? "");
        const errText = (Buffer.isBuffer(stderr) ? stderr : Buffer.from(stderr ?? "")).toString("utf8");
        if (!error) {
          resolve({ code: 0, stdout: out, stderr: errText, truncated: false });
          return;
        }
        const err = error as NodeJS.ErrnoException & { killed?: boolean };
        if (err.code === "ERR_CHILD_PROCESS_STDIO_MAXBUFFER") {
          resolve({ code: 0, stdout: out, stderr: errText, truncated: true });
          return;
        }
        if (err.code === "ENOENT") {
          reject(new DeviceOpsError("git_unavailable", "git is not installed on the connector host", { cause: error }));
          return;
        }
        if (err.killed) {
          reject(new DeviceOpsError("git_failed", "git timed out", { cause: error }));
          return;
        }
        resolve({
          code: typeof err.code === "number" ? err.code : 1,
          stdout: out,
          stderr: errText,
          truncated: false,
        });
      },
    );
  });
}

async function runText(
  root: string,
  args: readonly string[],
  timeoutMs = GIT_TIMEOUT_MS,
): Promise<string | null> {
  const run = await runGitCapped(root, args, 64 * 1024, timeoutMs);
  if (run.code !== 0) return null;
  return run.stdout.toString("utf8").trim();
}

function gitFailure(run: GitRun): DeviceOpsError {
  const detail = run.stderr.trim().split("\n").slice(0, 3).join(" ").slice(0, 500);
  return new DeviceOpsError("git_failed", detail || `git exited with ${run.code}`);
}

/** The revision grammar `git diff` accepts from the client (`base`/`head`). */
export function validateRevision(value: unknown, name: string): string | null {
  if (value === undefined || value === null || value === "") return null;
  if (typeof value !== "string") {
    throw new DeviceOpsError("invalid_argument", `${name} must be a string`);
  }
  if (CONTROL_RE.test(value) || !REVISION_RE.test(value)) {
    throw new DeviceOpsError("invalid_argument", `${name} is not a valid revision`);
  }
  return value;
}

async function exists(target: string): Promise<boolean> {
  try {
    await fs.access(target);
    return true;
  } catch {
    return false;
  }
}

async function isDirectory(target: string): Promise<boolean> {
  try {
    return (await fs.stat(target)).isDirectory();
  } catch {
    return false;
  }
}

async function requireExistingDir(dir: string): Promise<string> {
  if (typeof dir !== "string" || dir.trim().length === 0 || dir.includes("\0")) {
    throw new DeviceOpsError("invalid_path", "root must be a non-empty path");
  }
  const target = path.resolve(dir);
  let info;
  try {
    info = await fs.stat(target);
  } catch (err) {
    const code = (err as NodeJS.ErrnoException).code;
    if (code === "ENOENT" || code === "ENOTDIR") {
      throw new DeviceOpsError("not_found", `not found: ${target}`);
    }
    if (code === "EACCES" || code === "EPERM") {
      throw new DeviceOpsError("permission_denied", `permission denied: ${target}`);
    }
    throw new DeviceOpsError("invalid_path", `cannot access ${target}`);
  }
  if (!info.isDirectory()) {
    throw new DeviceOpsError("not_a_directory", `not a directory: ${target}`);
  }
  return target;
}

function truncateChars(value: string, max: number): string {
  const chars = Array.from(value);
  return chars.length > max ? chars.slice(0, max).join("") : value;
}

/**
 * Git quotes unusual paths in C style (`"a\303\244.txt"`). Decode the octal
 * UTF-8 bytes back to the real path; anything undecodable falls back to the
 * quoted text without the quotes.
 */
function unquotePath(value: string): string {
  const trimmed = value.trim();
  if (trimmed.length >= 2 && trimmed.startsWith('"') && trimmed.endsWith('"')) {
    const inner = trimmed.slice(1, -1);
    const bytes: number[] = [];
    for (let i = 0; i < inner.length; i += 1) {
      const ch = inner[i]!;
      if (ch !== "\\") {
        bytes.push(...Buffer.from(ch, "utf8"));
        continue;
      }
      const next = inner[i + 1];
      if (next === undefined) break;
      i += 1;
      if (next === "n") bytes.push(0x0a);
      else if (next === "t") bytes.push(0x09);
      else if (next === "r") bytes.push(0x0d);
      else if (next === "b") bytes.push(0x08);
      else if (next === "f") bytes.push(0x0c);
      else if (next === "v") bytes.push(0x0b);
      else if (next === "a") bytes.push(0x07);
      else if (next === "\\" || next === '"') bytes.push(next.charCodeAt(0));
      else if (next >= "0" && next <= "7") {
        let oct = next;
        while (oct.length < 3) {
          const more = inner[i + 1];
          if (more === undefined || more < "0" || more > "7") break;
          oct += more;
          i += 1;
        }
        bytes.push(parseInt(oct, 8) & 0xff);
      } else {
        bytes.push(...Buffer.from(next, "utf8"));
      }
    }
    return Buffer.from(bytes).toString("utf8");
  }
  return trimmed;
}

function stripAB(value: string): string {
  if (value.startsWith("a/") || value.startsWith("b/")) return value.slice(2);
  return value;
}

function pathsFromDiffGit(line: string): [string, string] {
  const rest = line.slice("diff --git ".length).replace(/\n$/u, "");
  if (rest.startsWith('"')) {
    const parts = rest.match(/"(?:[^"\\]|\\.)*"/g) ?? [];
    if (parts.length >= 2) {
      return [stripAB(unquotePath(parts[0]!)), stripAB(unquotePath(parts[1]!))];
    }
  }
  const marker = rest.indexOf(" b/");
  if (marker >= 0) {
    return [stripAB(rest.slice(0, marker)), stripAB(rest.slice(marker + 1))];
  }
  return [stripAB(rest), stripAB(rest)];
}

class FileBuilder {
  path: string;
  oldPath: string | null;
  status: ChangesFileStatus = "modified";
  added = 0;
  removed = 0;
  binary = false;
  patch: string[] = [];
  truncated = false;

  constructor(filePath: string, oldPath: string | null) {
    this.path = filePath;
    this.oldPath = oldPath;
  }

  toMapping(): ChangesFile {
    const joined = this.patch.join("");
    const chars = Array.from(joined);
    let patch = joined;
    if (chars.length > MAX_PATCH_CHARS_PER_FILE) {
      patch = chars.slice(0, MAX_PATCH_CHARS_PER_FILE).join("");
      this.truncated = true;
    }
    return {
      path: this.path,
      oldPath: this.oldPath,
      status: this.status,
      added: this.added,
      removed: this.removed,
      binary: this.binary,
      patch,
      truncated: this.truncated,
    };
  }
}

/** Split keeping line endings (Python `splitlines(keepends=True)` semantics). */
function splitLinesKeepEnds(text: string): string[] {
  return text.match(/[^\n]*\n|[^\n]+$/g) ?? [];
}

export function parsePatch(text: string): ChangesFile[] {
  const files: FileBuilder[] = [];
  let current: FileBuilder | null = null;
  let inHunk = false;
  for (const line of splitLinesKeepEnds(text)) {
    if (line.startsWith("diff --git ")) {
      if (current) files.push(current);
      const [, right] = pathsFromDiffGit(line);
      current = new FileBuilder(right, null);
      current.patch.push(line);
      inHunk = false;
      continue;
    }
    if (!current) continue;
    current.patch.push(line);
    if (line.startsWith("new file mode")) current.status = "added";
    else if (line.startsWith("deleted file mode")) current.status = "deleted";
    else if (line.startsWith("rename from ")) {
      current.status = "renamed";
      current.oldPath = unquotePath(line.slice("rename from ".length).replace(/\n$/u, ""));
    } else if (line.startsWith("rename to ")) {
      current.status = "renamed";
      current.path = unquotePath(line.slice("rename to ".length).replace(/\n$/u, ""));
    } else if (line.startsWith("Binary files ") || line.startsWith("GIT binary patch")) {
      current.binary = true;
    } else if (line.startsWith("@@")) inHunk = true;
    else if (inHunk && line.startsWith("+")) current.added += 1;
    else if (inHunk && line.startsWith("-")) current.removed += 1;
    else if (line.startsWith("\\")) continue;
  }
  if (current) files.push(current);
  return files.map((file) => file.toMapping());
}

/**
 * The branch's fork point. `@{upstream}` alone is wrong once the branch has
 * been pushed (its upstream is itself, so the merge-base is HEAD and every
 * commit the session made disappears). The integration line is `origin/core`
 * for AA repositories; `origin/main` / `origin/master` cover the rest. When
 * HEAD is already the integration branch, uncommitted worktree is the only new
 * state, so `HEAD` is the right base.
 */
async function defaultBase(repo: string): Promise<string> {
  const head = await runText(repo, ["rev-parse", "HEAD"]);
  for (const name of INTEGRATION_REFS) {
    const tip = await runText(repo, ["rev-parse", "--verify", "--quiet", name]);
    if (!tip) continue;
    const mergeBase = await runText(repo, ["merge-base", "HEAD", name]);
    // An unrelated `origin/core` must not stop the search.
    if (!mergeBase) continue;
    if (mergeBase === head) return "HEAD";
    return mergeBase;
  }
  const upstream = await runText(repo, ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"]);
  if (upstream) {
    const mergeBase = await runText(repo, ["merge-base", "HEAD", upstream]);
    if (mergeBase && mergeBase !== head) return mergeBase;
  }
  return "HEAD";
}

function isBinary(data: Buffer): boolean {
  return data.subarray(0, 8192).includes(0);
}

/** A unified-diff-style added-file patch for an untracked text file. */
function syntheticAddedPatch(relPath: string, data: Buffer, truncated: boolean): [string, number, boolean] {
  let text = data.toString("utf8").replace(/\r\n/gu, "\n").replace(/\r/gu, "\n");
  if (text.endsWith("\n")) text = text.slice(0, -1);
  const lines = text ? text.split("\n") : [];
  const count = lines.length;
  const body = lines.map((line) => `+${line}`).join("\n");
  const patch =
    `diff --git a/${relPath} b/${relPath}\n` +
    "new file mode 100644\n" +
    "--- /dev/null\n" +
    `+++ b/${relPath}\n` +
    `@@ -0,0 +1,${count} @@\n` +
    `${body}\n`;
  return [patch, count, truncated];
}

async function untrackedFiles(root: string, limit: number): Promise<string[]> {
  const run = await runGitCapped(root, ["ls-files", "--others", "--exclude-standard", "-z"], MAX_LS_FILES_BYTES, GIT_TIMEOUT_MS);
  if (run.code !== 0 && !run.truncated) throw gitFailure(run);
  let entries = run.stdout.toString("utf8").split("\0");
  if (run.truncated && entries.length > 0) entries = entries.slice(0, -1);
  const paths: string[] = [];
  for (const entry of entries) {
    if (!entry) continue;
    paths.push(entry);
    if (paths.length >= limit) break;
  }
  return paths;
}

async function readUntracked(root: string, rel: string): Promise<Buffer | null> {
  try {
    const resolvedRoot = await fs.realpath(root);
    const target = await fs.realpath(path.resolve(root, rel));
    const relative = path.relative(resolvedRoot, target);
    if (relative === ".." || relative.startsWith(`..${path.sep}`) || path.isAbsolute(relative)) return null;
    const handle = await fs.open(target, fsConstants.O_RDONLY | fsConstants.O_NONBLOCK);
    try {
      const info = await handle.stat();
      if (!info.isFile()) return null;
      const buffer = Buffer.alloc(MAX_UNTRACKED_BYTES + 1);
      const { bytesRead } = await handle.read(buffer, 0, buffer.length, 0);
      return buffer.subarray(0, bytesRead);
    } finally {
      await handle.close();
    }
  } catch {
    return null;
  }
}

function jsonSize(text: string): number {
  return Buffer.byteLength(JSON.stringify(text), "utf8");
}

/**
 * Append untracked files as added-file patches; returns whether capped. The
 * synthetic patches share the response budget with the tracked diff, so 200
 * files of 256 KB cannot bypass `maxBytes`.
 */
async function appendUntracked(
  root: string,
  files: ChangesFile[],
  limit: number,
  budgetBytes: number,
): Promise<boolean> {
  const paths = await untrackedFiles(root, limit + 1);
  let truncated = paths.length > limit;
  let remaining = Math.max(0, budgetBytes);
  for (const rel of paths.slice(0, limit)) {
    const raw = await readUntracked(root, rel);
    if (raw === null) continue;
    let data = raw;
    let capped = data.length > MAX_UNTRACKED_BYTES;
    if (capped) data = data.subarray(0, MAX_UNTRACKED_BYTES);
    let patch = "";
    let added = 0;
    let binary = false;
    if (isBinary(data)) {
      binary = true;
    } else {
      const built = syntheticAddedPatch(rel, data, capped);
      patch = built[0];
      added = built[1];
      capped = built[2];
    }
    const size = jsonSize(patch);
    if (size > remaining) {
      truncated = true;
      break;
    }
    remaining -= size;
    files.push({
      path: rel,
      oldPath: null,
      status: "added",
      added,
      removed: 0,
      binary,
      patch,
      truncated: capped,
    });
  }
  return truncated;
}

/**
 * The repository that owns the turn's edited files: a session's cwd is not
 * always a repository (Claude Code can be launched from a parent directory
 * and edit files inside a worktree below it). A path outside the root is
 * ignored; if several repositories were touched, the one with the most edited
 * paths wins (ties go to the deeper root).
 */
async function fallbackRepoRoot(root: string, rawPaths: readonly string[] | undefined): Promise<string | null> {
  if (!rawPaths || rawPaths.length === 0) return null;
  const resolvedRoot = path.resolve(root);
  const counts = new Map<string, number>();
  for (const raw of rawPaths.slice(0, MAX_FALLBACK_PATHS)) {
    if (typeof raw !== "string" || raw.trim().length === 0) continue;
    let candidate: string;
    if (raw === "~") candidate = os.homedir();
    else if (raw.startsWith("~/") || raw.startsWith("~\\")) candidate = path.join(os.homedir(), raw.slice(2));
    else candidate = path.resolve(resolvedRoot, raw);
    const relative = path.relative(resolvedRoot, candidate);
    if (relative === ".." || relative.startsWith(`..${path.sep}`) || path.isAbsolute(relative)) continue;
    let current = (await isDirectory(candidate)) ? candidate : path.dirname(candidate);
    for (;;) {
      if (await exists(path.join(current, ".git"))) {
        counts.set(current, (counts.get(current) ?? 0) + 1);
        break;
      }
      if (current === resolvedRoot || path.dirname(current) === current) break;
      current = path.dirname(current);
    }
  }
  if (counts.size === 0) return null;
  let best: string | null = null;
  let bestCount = -1;
  let bestDepth = -1;
  for (const [dir, count] of counts) {
    const depth = dir.split(path.sep).length;
    if (count > bestCount || (count === bestCount && depth > bestDepth)) {
      best = dir;
      bestCount = count;
      bestDepth = depth;
    }
  }
  return best;
}

async function resolveTop(root: string, rawPaths?: readonly string[]): Promise<string | null> {
  const top = await runText(root, ["rev-parse", "--show-toplevel"]);
  if (top) return top;
  const fallback = await fallbackRepoRoot(root, rawPaths);
  if (!fallback) return null;
  return (await runText(fallback, ["rev-parse", "--show-toplevel"])) ?? null;
}

function normalizeLimit(value: number | undefined, fallback: number): number {
  if (value === undefined || !Number.isInteger(value) || value <= 0) return fallback;
  return Math.min(value, fallback);
}

/** Branch (or any sha range) diff of the worktree at `root`, with untracked files as added-file patches. */
export async function diffChanges(params: ChangesDiffParams): Promise<ChangesDiffResult> {
  const root = await requireExistingDir(params.root);
  const base = validateRevision(params.base, "base");
  const head = validateRevision(params.head, "head");
  const maxBytes = normalizeLimit(params.maxBytes, CHANGES_DEFAULT_MAX_BYTES);
  const maxFiles = normalizeLimit(params.maxFiles, CHANGES_DEFAULT_MAX_FILES);

  const top = await resolveTop(root, params.paths);
  if (!top) {
    return {
      isGit: false,
      root,
      base: base ?? "HEAD",
      head: head ?? null,
      files: [],
      fileCount: 0,
      truncated: false,
    };
  }
  const repo = top;
  let effectiveBase = base;
  if (effectiveBase === null) {
    effectiveBase = await defaultBase(repo);
    if (effectiveBase === "HEAD" && (await runText(repo, ["rev-parse", "--verify", "HEAD"])) === null) {
      effectiveBase = EMPTY_TREE;
    }
  }
  const args = [
    "diff",
    "--no-color",
    "--no-ext-diff",
    "--no-textconv",
    "--find-renames",
    "--src-prefix=a/",
    "--dst-prefix=b/",
    "--patch",
    effectiveBase,
  ];
  if (head !== null) args.push(head);
  args.push("--");
  const run = await runGitCapped(repo, args, maxBytes, GIT_TIMEOUT_MS);
  if (run.code !== 0 && !run.truncated) throw gitFailure(run);

  let truncated = run.truncated;
  let files = parsePatch(run.stdout.toString("utf8"));
  if (files.length > maxFiles) {
    files = files.slice(0, maxFiles);
    truncated = true;
  }
  if (head === null && !truncated) {
    const remaining = maxFiles - files.length;
    const budget = Math.max(0, maxBytes - run.stdout.byteLength);
    if (remaining > 0) {
      if (await appendUntracked(repo, files, Math.min(remaining, MAX_UNTRACKED_FILES), budget)) {
        truncated = true;
      }
    } else if ((await untrackedFiles(repo, 1)).length > 0) {
      truncated = true;
    }
  }
  return {
    isGit: true,
    root: repo,
    base: effectiveBase,
    head: head ?? null,
    files,
    fileCount: files.length,
    truncated,
  };
}

class Budget {
  private readonly deadline: number;

  constructor(seconds: number) {
    this.deadline = Date.now() + seconds * 1000;
  }

  step(): number {
    const remaining = this.deadline - Date.now();
    if (remaining <= 200) throw new DeviceOpsError("git_failed", "git scopes ran out of time");
    return Math.min(SCOPES_STEP_TIMEOUT_MS, remaining);
  }
}

/** (merge-base sha, integration ref name) — the same search as `defaultBase`. */
async function integrationRef(repo: string, budget: Budget): Promise<[string | null, string | null]> {
  for (const name of INTEGRATION_REFS) {
    if (!(await runText(repo, ["rev-parse", "--verify", "--quiet", name], budget.step()))) continue;
    const mergeBase = await runText(repo, ["merge-base", "HEAD", name], budget.step());
    if (mergeBase) return [mergeBase, name];
  }
  return [null, null];
}

async function scopeCommits(
  repo: string,
  base: string,
  budget: Budget,
): Promise<[ChangesScopeCommit[], boolean]> {
  const run = await runGitCapped(
    repo,
    [
      "log",
      "--no-color",
      // `log.showSignature=true` would prefix gpg text onto %H.
      "--no-show-signature",
      // A merge's first-parent diff is the whole merged line, not this commit's change.
      "--no-merges",
      `--max-count=${MAX_SCOPE_COMMITS + 1}`,
      "--format=%H%x00%h%x00%P%x00%aI%x00%s%x1e",
      `${base}..HEAD`,
      "--",
    ],
    512 * 1024,
    budget.step(),
  );
  if (run.code !== 0 && !run.truncated) throw gitFailure(run);
  const commits: ChangesScopeCommit[] = [];
  for (const raw of run.stdout.toString("utf8").split("\x1e")) {
    const record = raw.replace(/^\n+|\n+$/gu, "");
    if (!record) continue;
    const parts = record.split("\x00");
    if (parts.length !== 5) continue;
    const [sha, shortSha, parentsRaw, authorTime, subject] = parts as [string, string, string, string, string];
    if (!SHA_RE.test(sha)) continue;
    commits.push({
      sha,
      shortSha,
      parents: parentsRaw ? parentsRaw.split(/\s+/u).filter(Boolean) : [],
      authorTime,
      subject: truncateChars(subject, MAX_SCOPE_SUBJECT_CHARS),
    });
  }
  const truncated = run.truncated || commits.length > MAX_SCOPE_COMMITS;
  return [commits.slice(0, MAX_SCOPE_COMMITS), truncated];
}

/**
 * What the Changes scope menu can offer, as ready-made base/head pairs. The
 * client never composes git revisions: each option carries the exact
 * `base`/`head` to send back to `get_changes`, as SHAs.
 *
 * - `all`: the fork point from the integration line to the worktree (the
 *   default `get_changes` base).
 * - `ownEdits`: `HEAD` to the worktree, untracked files included; omitted
 *   when `all` already is that (on the integration branch).
 * - `pushedCommits`: the upstream's fork point from the integration line to
 *   the upstream tip; omitted when the upstream adds nothing.
 * - commits: `<fork point>..HEAD` without merges, newest first.
 */
export async function changeScopes(rootInput: string, paths?: readonly string[]): Promise<ChangesScopesResult> {
  const root = await requireExistingDir(rootInput);
  const budget = new Budget(SCOPES_BUDGET_MS / 1000);
  const top = await resolveTop(root, paths);
  if (!top) {
    return {
      supported: true,
      isGit: false,
      root,
      branch: null,
      upstream: null,
      base: null,
      baseRef: null,
      options: [],
      commits: [],
      commitsTruncated: false,
    };
  }
  const repo = top;
  const branch = await runText(repo, ["symbolic-ref", "--quiet", "--short", "HEAD"], budget.step());
  const headSha = await runText(repo, ["rev-parse", "--verify", "--quiet", "HEAD"], budget.step());
  if (!headSha) {
    // Unborn: only the worktree exists. `get_changes` renders it against the
    // empty tree, so the default option is the only one.
    return {
      supported: true,
      isGit: true,
      root: repo,
      branch,
      upstream: null,
      base: null,
      baseRef: null,
      options: [{ id: "all", source: "pushedCommitsAndOwnEdits", base: null, head: null }],
      commits: [],
      commitsTruncated: false,
    };
  }
  try {
    // The upstream's *name* is display only; every revision sent back is a SHA.
    const upstream = await runText(
      repo,
      ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"],
      budget.step(),
    );
    let upstreamSha = upstream
      ? await runText(repo, ["rev-parse", "--verify", "--quiet", "@{upstream}"], budget.step())
      : null;
    if (upstreamSha && !SHA_RE.test(upstreamSha)) upstreamSha = null;
    const [forkSha, baseRef] = await integrationRef(repo, budget);
    const defaultBaseValue = forkSha ? (forkSha === headSha ? "HEAD" : forkSha) : await defaultBase(repo);
    const baseSha = defaultBaseValue === "HEAD" ? headSha : defaultBaseValue;

    const options: ChangesScopeOption[] = [
      { id: "all", source: "pushedCommitsAndOwnEdits", base: defaultBaseValue, head: null },
    ];
    if (defaultBaseValue !== "HEAD") {
      // On the integration line itself "all" already is HEAD..worktree.
      options.push({ id: "ownEdits", source: "ownEdits", base: "HEAD", head: null });
    }
    if (upstreamSha && baseRef) {
      const pushedBase = await runText(repo, ["merge-base", baseRef, upstreamSha], budget.step());
      if (pushedBase && pushedBase !== upstreamSha) {
        options.push({ id: "pushedCommits", source: "pushedCommits", base: pushedBase, head: upstreamSha });
      }
    }

    let commits: ChangesScopeCommit[] = [];
    let commitsTruncated = false;
    if (baseSha !== headSha) {
      try {
        [commits, commitsTruncated] = await scopeCommits(repo, baseSha, budget);
      } catch (err) {
        if (err instanceof DeviceOpsError && err.code === "git_failed") commitsTruncated = true;
        else throw err;
      }
    }
    return {
      supported: true,
      isGit: true,
      root: repo,
      branch,
      upstream: upstreamSha ? upstream : null,
      base: baseSha,
      baseRef: forkSha && defaultBaseValue !== "HEAD" ? baseRef : null,
      options,
      commits,
      commitsTruncated,
    };
  } catch (err) {
    if (err instanceof DeviceOpsError && err.code === "git_failed") {
      // The menu is an extra: a slow or failing repository still gets its
      // default view, never a failed sheet.
      return {
        supported: true,
        isGit: true,
        root: repo,
        branch,
        upstream: null,
        base: null,
        baseRef: null,
        options: [{ id: "all", source: "pushedCommitsAndOwnEdits", base: null, head: null }],
        commits: [],
        commitsTruncated: true,
      };
    }
    throw err;
  }
}
