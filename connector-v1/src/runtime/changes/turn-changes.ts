import path from "node:path";

import type { ChangeRow, RowChange } from "./session-rows.js";

/**
 * The v2 Changes semantics for rows that come from the connector's own
 * timeline (`scope=turn`, the non-git reconstruction and the outside-repo
 * merge): pure functions over `ChangeRow[]`, ported from the v2 server's
 * `sessions_changes.py` so both products show the same files and counts.
 */

export const MAX_CHANGES_BYTES = 2 * 1024 * 1024;
export const MAX_CHANGES_FILES = 500;
/** Hard ceiling for the serialized Changes payload (JSON escaping can grow raw patches several-fold). */
export const MAX_CHANGES_RESPONSE_BYTES = 14 * 1024 * 1024;
export const MAX_TURN_FILES = 500;
/** One file-change row budget for the timeline window (the v2 server's 501-row window). */
export const MAX_FILE_CHANGE_ROWS = MAX_TURN_FILES + 1;
export const MAX_TURN_PATCH_CHARS = 256_000;
export const MAX_EDIT_STEPS = 200;
/** Total characters of edit snippets replayed per file (the device tunnel frame has a limit). */
export const MAX_EDIT_CHARS = 2 * 1024 * 1024;
export const MAX_TURN_ID_CHARS = 256;
export const MAX_CHANGE_PATHS = 50;
/** PATH_MAX on Linux: a longer string cannot name a file. */
export const MAX_PATH_CHARS = 4096;
/** Bound for a path list sent for repository resolution. */
export const MAX_PATH_LIST_BYTES = 256 * 1024;
/** The scope menu lists at most this many turns with file changes. */
export const MAX_SCOPE_TURNS = 20;

export interface ChangesFilePayload {
  path: string;
  old_path: string | null;
  status: string;
  added: number;
  removed: number;
  binary: boolean;
  patch: string;
  truncated: boolean;
  source?: string;
  outside_repo?: boolean;
  ignored?: boolean;
}

export interface ChangesPayload {
  is_git: boolean;
  root: string;
  base: string | null;
  head: string | null;
  files: ChangesFilePayload[];
  file_count: number;
  truncated: boolean;
  scope?: string;
  commit?: string;
  turn?: string | null;
  source?: string;
  outside_incomplete?: boolean;
  outside_windowed?: boolean;
}

export interface TurnSummary {
  id: string;
  fileCount: number;
  startedAt: string | null;
  endedAt: string | null;
  partial: boolean;
}

export type EditChainStep =
  | { action: "create" }
  | { action: "edit"; old: string; new: string; replaceAll: boolean };

export interface EditChain {
  path: string;
  steps: EditChainStep[];
}

type ChainStep = EditChainStep | { action: "unsupported" };

function isRec(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/** JSON-serialized UTF-8 byte size, the unit the v2 server's ceilings used. */
export function encodedSize(value: unknown): number {
  return Buffer.byteLength(JSON.stringify(value), "utf8");
}

/**
 * Group the same file written as a relative or absolute path. `~` is left
 * alone (the connector's user may differ); relative paths join the session
 * root lexically.
 */
export function canonicalPath(root: string, raw: string): string {
  const text = raw.trim();
  if (text.startsWith("~")) return text;
  if (/^[A-Za-z]:[\\/]/u.test(text) || text.startsWith("\\\\")) return text;
  const normalized = path.normalize(text);
  if (path.isAbsolute(normalized)) return normalized;
  return path.normalize(path.join(root, normalized));
}

/** Whether `candidate` is spelled inside `root` (no filesystem access). */
export function literallyUnder(root: string | null | undefined, candidate: string): boolean {
  if (!root || !path.isAbsolute(candidate) || !path.isAbsolute(root)) return false;
  const rel = path.relative(path.normalize(root), path.normalize(candidate));
  return rel === "" || (rel !== ".." && !rel.startsWith(".." + path.sep) && !path.isAbsolute(rel));
}

/** A turn file's path relative to the session cwd when spelled inside it. */
export function displayPath(root: string, filePath: string): string {
  if (filePath !== root && literallyUnder(root, filePath)) {
    return path.relative(path.normalize(root), filePath);
  }
  return filePath;
}

/**
 * Count hunk body lines; a content line may itself start `---`/`+++`.
 * File headers are skipped by position (a `@@` hunk header starts the body),
 * and a header-less fragment (Codex's patchUpdated) counts its `+`/`-` lines.
 */
export function diffCounts(patch: string): [number, number] {
  let added = 0;
  let removed = 0;
  const lines = patch.split(/\r?\n/u);
  const hasHunk = lines.some((line) => line.startsWith("@@"));
  let inHunk = false;
  for (const line of lines) {
    if (line.startsWith("diff --git")) {
      inHunk = false;
      continue;
    }
    if (line.startsWith("@@")) {
      inHunk = true;
      continue;
    }
    if (hasHunk) {
      if (!inHunk) continue;
    } else if (line.startsWith("--- ") || line.startsWith("+++ ") || line.startsWith("\\ No newline")) {
      continue;
    }
    if (line.startsWith("+")) added += 1;
    else if (line.startsWith("-")) removed += 1;
  }
  return [added, removed];
}

/** Render a Write-create body as a standard added-file unified diff. */
export function addedFilePatch(filePath: string, raw: string): [string, number] {
  const text = raw.replace(/\r\n/gu, "\n").replace(/\r/gu, "\n");
  const lines = text.split("\n");
  if (lines.length > 0 && lines[lines.length - 1] === "") lines.pop();
  const count = lines.length;
  const body = lines.map((line) => `+${line}`).join("\n");
  let patch =
    `diff --git a/${filePath} b/${filePath}\n` +
    "new file mode 100644\n" +
    "--- /dev/null\n" +
    `+++ b/${filePath}\n` +
    `@@ -0,0 +1,${count} @@\n`;
  if (body) patch += body + "\n";
  if (raw && !raw.endsWith("\n")) patch += "\\ No newline at end of file\n";
  return [patch, count];
}

export interface TurnChangesOptions {
  truncatedRows?: boolean;
  only?: ReadonlySet<string>;
  alias?: ReadonlyMap<string, string>;
  maxChars?: number;
}

interface TurnEntry {
  path: string;
  patches: string[];
  added: number;
  removed: number;
  truncated: boolean;
  created: boolean;
  deleted: boolean;
}

/**
 * The given rows' file changes as a Changes payload (the non-git fallback and
 * the `scope=turn` page). Each edit is concatenated with a `diff --git`
 * separator, so a file edited three times keeps every hunk and the counts
 * sum them. A Write only renders when its result proves it created the file.
 */
export function turnChanges(
  rows: readonly ChangeRow[],
  root: string,
  opts: TurnChangesOptions = {},
): ChangesPayload | null {
  const entries = new Map<string, TurnEntry>();
  const entryFor = (filePath: string): TurnEntry => {
    let entry = entries.get(filePath);
    if (!entry) {
      entry = {
        path: filePath,
        patches: [],
        added: 0,
        removed: 0,
        truncated: false,
        created: false,
        deleted: false,
      };
      entries.set(filePath, entry);
    }
    return entry;
  };
  for (const row of rows) {
    if (!row.settled) continue;
    const toolKey = (row.toolName ?? "").toLowerCase();
    for (const change of row.changes) {
      const rawPath = change.path;
      if (typeof rawPath !== "string" || !rawPath.trim()) continue;
      let target = canonicalPath(root, rawPath);
      const aliased = opts.alias?.get(target);
      if (aliased !== undefined) target = aliased;
      if (opts.only && !opts.only.has(target)) continue;
      if (toolKey === "write") {
        // A Write's `diff` is the raw file body and its action is always
        // "add"; only a proven create has a pre-image of nothing.
        if (row.writeKind !== "create") continue;
        const entry = entryFor(target);
        entry.created = true;
        const [patch, added] = addedFilePatch(target, change.patch);
        entry.added += added;
        entry.patches.push(patch);
        continue;
      }
      const entry = entryFor(target);
      if (change.action === "add") entry.created = true;
      else if (change.action === "delete") entry.deleted = true;
      const [added, removed] = diffCounts(change.patch);
      entry.added += added;
      entry.removed += removed;
      if (change.patch) {
        let patch = change.patch;
        if (!patch.startsWith("diff --git ")) patch = `diff --git a/${target} b/${target}\n` + patch;
        entry.patches.push(patch);
      }
    }
  }
  if (entries.size === 0) return null;
  const files: ChangesFilePayload[] = [];
  let truncated = opts.truncatedRows === true;
  let totalChars = 0;
  const budget = opts.maxChars ?? MAX_CHANGES_BYTES;
  for (const entry of entries.values()) {
    let patch = entry.patches.map((part) => (part.endsWith("\n") ? part : part + "\n")).join("");
    if (patch.length > MAX_TURN_PATCH_CHARS) {
      patch = patch.slice(0, MAX_TURN_PATCH_CHARS);
      entry.truncated = true;
    }
    if (totalChars + patch.length > budget) {
      truncated = true;
      break;
    }
    totalChars += patch.length;
    files.push({
      path: entry.path,
      old_path: null,
      status: entry.deleted ? "deleted" : entry.created ? "added" : "modified",
      added: entry.added,
      removed: entry.removed,
      binary: false,
      patch,
      truncated: entry.truncated,
    });
  }
  if (files.length > MAX_TURN_FILES) {
    files.length = MAX_TURN_FILES;
    truncated = true;
  }
  return {
    is_git: true,
    root,
    base: "turn",
    head: null,
    files,
    file_count: files.length,
    truncated,
    source: "turn",
  };
}

/**
 * The per-file edit chains cumulative reconstruction can undo in reverse.
 * Only literal old/new snippets (Claude Edit/MultiEdit, a first Write/create,
 * or a whole-content pair from another adapter) qualify; anything else drops
 * the chain and keeps the per-edit patches.
 */
export function editChains(
  rows: readonly ChangeRow[],
  root: string,
  opts: { only?: ReadonlySet<string>; alias?: ReadonlyMap<string, string> } = {},
): EditChain[] {
  const chains = new Map<string, ChainStep[]>();
  let budget = 0;
  for (const row of rows) {
    if (!row.settled) continue;
    const toolKey = (row.toolName ?? "").toLowerCase();
    const input = row.input ?? {};
    const byPath = new Map<string, RowChange[]>();
    for (const change of row.changes) {
      if (!change.path.trim()) continue;
      let target = canonicalPath(root, change.path);
      const aliased = opts.alias?.get(target);
      if (aliased !== undefined) target = aliased;
      if (opts.only && !opts.only.has(target)) continue;
      const list = byPath.get(target);
      if (list) list.push(change);
      else byPath.set(target, [change]);
    }
    for (const [target, changes] of byPath) {
      let steps = chains.get(target);
      if (!steps) {
        steps = [];
        chains.set(target, steps);
      }
      if (steps.length >= MAX_EDIT_STEPS) {
        // Never reconstruct from a prefix: a partial chain starts at an
        // intermediate body and would understate the session.
        steps.push({ action: "unsupported" });
        continue;
      }
      const action = changes[0]?.action ?? "unknown";
      if (action === "add") {
        if (toolKey === "write" && row.writeKind !== "create") steps.push({ action: "unsupported" });
        else steps.push({ action: "create" });
        continue;
      }
      if (action !== "update") {
        steps.push({ action: "unsupported" });
        continue;
      }
      if (toolKey === "edit") {
        const oldText = input["old_string"];
        const newText = input["new_string"];
        if (typeof oldText === "string" && typeof newText === "string") {
          budget += oldText.length + newText.length;
          if (budget > MAX_EDIT_CHARS) steps.push({ action: "unsupported" });
          else {
            steps.push({ action: "edit", old: oldText, new: newText, replaceAll: input["replace_all"] === true });
          }
        } else {
          steps.push({ action: "unsupported" });
        }
        continue;
      }
      if (toolKey === "multiedit") {
        const edits = input["edits"];
        if (!Array.isArray(edits)) {
          steps.push({ action: "unsupported" });
          continue;
        }
        for (const edit of edits) {
          if (!isRec(edit)) continue;
          const oldText = edit["old_string"];
          const newText = edit["new_string"];
          if (typeof oldText !== "string" || typeof newText !== "string") {
            steps.push({ action: "unsupported" });
            break;
          }
          budget += oldText.length + newText.length;
          if (budget > MAX_EDIT_CHARS) {
            steps.push({ action: "unsupported" });
            break;
          }
          steps.push({ action: "edit", old: oldText, new: newText, replaceAll: edit["replace_all"] === true });
        }
        continue;
      }
      if (toolKey === "write") {
        // A Write overwrite replaced a body the timeline never carried.
        steps.push({ action: "unsupported" });
        continue;
      }
      for (const change of changes) {
        if (!change.rawWrite && typeof change.contentOld === "string" && typeof change.contentNew === "string") {
          budget += change.contentOld.length + change.contentNew.length;
          if (budget > MAX_EDIT_CHARS) {
            steps.push({ action: "unsupported" });
            break;
          }
          steps.push({ action: "edit", old: change.contentOld, new: change.contentNew, replaceAll: false });
        } else {
          steps.push({ action: "unsupported" });
          break;
        }
      }
    }
  }
  const result: EditChain[] = [];
  for (const [target, rawSteps] of chains) {
    if (rawSteps.length === 0) continue;
    let steps = rawSteps;
    if (steps[0]?.action === "create") steps = steps.slice(0, 1);
    if (steps.some((step) => step.action === "unsupported")) continue;
    result.push({
      path: target,
      steps: steps.filter((step): step is EditChainStep => step.action !== "unsupported").slice(0, MAX_EDIT_STEPS),
    });
  }
  return result;
}

/** The session's edited paths (bounded, order-preserving) for repository resolution. */
export function changePaths(rows: readonly ChangeRow[]): string[] {
  const paths: string[] = [];
  const seen = new Set<string>();
  let total = 0;
  for (const row of rows) {
    for (const change of row.changes) {
      const raw = change.path;
      if (typeof raw !== "string") continue;
      const trimmed = raw.trim();
      if (!trimmed || seen.has(trimmed)) continue;
      if (trimmed.length > MAX_PATH_CHARS) continue;
      const size = encodedSize(trimmed) + 1;
      if (total + size > MAX_PATH_LIST_BYTES) return paths;
      total += size;
      seen.add(trimmed);
      paths.push(trimmed);
      if (paths.length >= MAX_CHANGE_PATHS) return paths;
    }
  }
  return paths;
}

/**
 * Every path the session's settled file-change rows name, canonical, newest
 * first while bounded (so a bound drops the oldest edits) and returned oldest
 * first. These are the candidates the connector sorts into "this repository"
 * and "elsewhere".
 */
export function editedPaths(rows: readonly ChangeRow[], root: string): { paths: string[]; cut: boolean } {
  const blocks: string[][] = [];
  const seen = new Set<string>();
  let count = 0;
  let total = 0;
  let cut = false;
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index]!;
    if (!row.settled) continue;
    const block: string[] = [];
    for (const change of row.changes) {
      const raw = change.path;
      if (typeof raw !== "string" || !raw.trim()) continue;
      if (raw.length > MAX_PATH_CHARS) continue;
      const target = canonicalPath(root, raw);
      if (seen.has(target)) continue;
      if (target.split(/[\\/]/u).includes(".git")) continue;
      const size = encodedSize(target) + 1;
      if (count >= MAX_TURN_FILES || total + size > MAX_PATH_LIST_BYTES) {
        cut = true;
        break;
      }
      count += 1;
      total += size;
      seen.add(target);
      block.push(target);
    }
    blocks.push(block);
    if (cut) break;
  }
  const paths: string[] = [];
  for (let index = blocks.length - 1; index >= 0; index -= 1) {
    for (const entry of blocks[index]!) paths.push(entry);
  }
  return { paths, cut };
}

/**
 * The turns whose every row is provably inside the row window. Rows are in
 * creation order and a session runs one main turn at a time, so a main row of
 * another turn before a turn's first main row proves that turn started after
 * it. Child rows prove nothing.
 */
export function turnsWholeInWindow(rows: readonly ChangeRow[]): Set<string> {
  const whole = new Set<string>();
  const seenMain = new Set<string>();
  for (const row of rows) {
    if (row.isChild) continue;
    const turnId = row.turnId;
    if (turnId === null || turnId === "" || seenMain.has(turnId)) continue;
    if (seenMain.size > 0) whole.add(turnId);
    seenMain.add(turnId);
  }
  return whole;
}

/**
 * The turns the window holds, newest first, and whether the list may be
 * missing turns. A turn is listed when at least one settled row names a file;
 * newest is by each turn's latest settled main row (a background subagent's
 * child rows must not lift an older turn above the pill's).
 */
export function turnSummaries(
  rows: readonly ChangeRow[],
  root: string,
  rowsTruncated: boolean,
): { turns: TurnSummary[]; cut: boolean } {
  const turns = new Map<
    string,
    { paths: Set<string>; last: number; lastMain: number | null; startedAt: string | null; endedAt: string | null }
  >();
  rows.forEach((row, index) => {
    const turnId = row.turnId;
    if (turnId === null || turnId === "" || turnId.length > MAX_TURN_ID_CHARS) return;
    let entry = turns.get(turnId);
    if (!entry) {
      entry = { paths: new Set(), last: index, lastMain: null, startedAt: row.turnStartedAt ?? null, endedAt: null };
      turns.set(turnId, entry);
    }
    entry.last = index;
    const updated = row.turnEndedAt ?? row.turnStartedAt ?? null;
    if (typeof updated === "string") entry.endedAt = updated;
    if (!row.settled) return;
    if (!row.isChild) entry.lastMain = index;
    for (const change of row.changes) {
      const raw = change.path;
      if (typeof raw === "string" && raw.trim() && raw.length <= MAX_PATH_CHARS) {
        entry.paths.add(canonicalPath(root, raw));
      }
    }
  });
  const listed = [...turns.entries()]
    .filter(([, entry]) => entry.paths.size > 0)
    .sort((a, b) => {
      const aHas = a[1].lastMain === null ? 0 : 1;
      const bHas = b[1].lastMain === null ? 0 : 1;
      if (aHas !== bHas) return bHas - aHas;
      const aMain = a[1].lastMain ?? -1;
      const bMain = b[1].lastMain ?? -1;
      if (aMain !== bMain) return bMain - aMain;
      return b[1].last - a[1].last;
    });
  const cut = listed.length > MAX_SCOPE_TURNS || rowsTruncated;
  const whole = rowsTruncated ? turnsWholeInWindow(rows) : new Set<string>();
  const result = listed.slice(0, MAX_SCOPE_TURNS).map(([id, entry]) => ({
    id,
    fileCount: entry.paths.size,
    startedAt: entry.startedAt,
    endedAt: entry.endedAt,
    partial: rowsTruncated && !whole.has(id),
  }));
  return { turns: result, cut };
}

/**
 * One turn's own edits: the concatenation of its settled rows' patches. Later
 * turns and the user's own edits never show through; the payload carries no
 * payload-level `source`, each file carries `source: "turn"`.
 */
export function turnScopePage(
  rows: readonly ChangeRow[],
  root: string,
  turnId: string | null,
  opts: { rowsTruncated: boolean },
): ChangesPayload {
  const selected = turnId !== null ? rows.filter((row) => row.turnId === turnId) : [];
  const partial = Boolean(opts.rowsTruncated && turnId !== null && !turnsWholeInWindow(rows).has(turnId));
  const page = selected.length > 0 ? turnChanges(selected, root, { truncatedRows: partial }) : null;
  let files: ChangesFilePayload[] = [];
  let truncated = partial;
  if (page) {
    truncated = page.truncated;
    files = page.files.map((file) => ({ ...file, path: displayPath(root, file.path), source: "turn" }));
  }
  let result: ChangesPayload = {
    is_git: true,
    root,
    base: "turn",
    head: null,
    files,
    file_count: files.length,
    truncated,
    scope: "turn",
    turn: turnId,
  };
  const sizes = files.map((file) => encodedSize(file) + 1);
  let total = encodedSize({ ...result, files: [], truncated: true }) + 8 + sizes.reduce((a, b) => a + b, 0);
  let count = files.length;
  while (count > 0 && total > MAX_CHANGES_RESPONSE_BYTES) {
    count -= 1;
    total -= sizes[count]!;
    truncated = true;
  }
  if (count !== files.length || truncated !== result.truncated) {
    const kept = files.slice(0, count);
    result = { ...result, files: kept, file_count: kept.length, truncated };
  }
  return result;
}

/** Prefer the cumulative reconstruction per path; keep the per-edit fallback for the rest. */
export function mergeChanges(
  cumulative: { files?: ChangesFilePayload[]; truncated?: boolean } | null,
  fallback: ChangesPayload | null,
  root: string,
  opts: { truncatedRows?: boolean } = {},
): ChangesPayload | null {
  const cumulativeFiles = cumulative?.files;
  if (!Array.isArray(cumulativeFiles) || cumulativeFiles.length === 0) return fallback;
  const merged = new Map<string, ChangesFilePayload>();
  if (fallback && Array.isArray(fallback.files)) {
    for (const file of fallback.files) {
      if (file && typeof file.path === "string") merged.set(file.path, file);
    }
  }
  let used = 0;
  for (const file of cumulativeFiles) {
    if (file && typeof file.path === "string") {
      merged.set(file.path, file);
      used += 1;
    }
  }
  if (used === 0) return fallback;
  const files: ChangesFilePayload[] = [];
  let totalChars = 0;
  let truncated =
    opts.truncatedRows === true || Boolean(cumulative?.truncated) || Boolean(fallback?.truncated);
  for (const file of merged.values()) {
    const patch = typeof file.patch === "string" ? file.patch : "";
    if (totalChars + patch.length > MAX_CHANGES_BYTES) {
      truncated = true;
      break;
    }
    totalChars += patch.length;
    files.push(file);
  }
  if (files.length > MAX_TURN_FILES) {
    files.length = MAX_TURN_FILES;
    truncated = true;
  }
  return {
    is_git: true,
    root,
    base: "turn",
    head: null,
    files,
    file_count: files.length,
    truncated,
    source: "cumulative",
  };
}
