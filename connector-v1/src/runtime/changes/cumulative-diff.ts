import { constants as fsConstants } from "node:fs";
import * as fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";

import type { ChangesFilePayload, EditChain, EditChainStep } from "./turn-changes.js";

/**
 * Cumulative diffs for files that live outside any git repository, ported
 * from v2's `local/cumulative_diff.py`.
 *
 * The current file on disk is the final state; undoing the session's edit
 * chain in reverse reconstructs the pre-session text, so the Changes sheet
 * shows one cumulative diff instead of a pile of per-edit hunks. Only a chain
 * of literal Edit-style replacements (plus a first Write/create) is
 * reconstructible; anything else is reported as not reconstructible and the
 * caller keeps the per-edit patches.
 */

export const CUMULATIVE_MAX_FILES = 500;
export const CUMULATIVE_MAX_STEPS_PER_FILE = 200;
const MAX_STEP_CHARS = 1_000_000;
const MAX_FILE_BYTES = 2 * 1024 * 1024;
const MAX_TOTAL_BYTES = 2 * 1024 * 1024;
const MAX_PATCH_CHARS = 256_000;
const MAX_DIFF_CELLS = 4_000_000;
const MAX_DIFF_LINES = 20_000;
const CONTEXT_LINES = 3;
const DEADLINE_MS = 10_000;

interface Step {
  action: "create" | "edit";
  old?: string;
  new?: string;
  replaceAll: boolean;
}

export interface CumulativeResult {
  files: ChangesFilePayload[];
  fileCount: number;
  truncated: boolean;
  source: "cumulative";
}

function expandHome(raw: string): string {
  if (raw === "~") return os.homedir();
  if (raw.startsWith("~/")) return path.join(os.homedir(), raw.slice(2));
  return raw;
}

function stepsOf(chain: EditChain): Step[] | null {
  const raw = chain.steps;
  if (!Array.isArray(raw) || raw.length === 0) return null;
  // A prefix would reconstruct from an intermediate body; refuse the chain.
  if (raw.length > CUMULATIVE_MAX_STEPS_PER_FILE) return null;
  const steps: Step[] = [];
  for (const entry of raw as EditChainStep[]) {
    const action = entry.action;
    if (action !== "create" && action !== "edit") return null;
    const oldText = action === "edit" ? entry.old : undefined;
    const newText = action === "edit" ? entry.new : undefined;
    if (action === "edit" && (typeof oldText !== "string" || typeof newText !== "string")) return null;
    if (typeof oldText === "string" && oldText.length > MAX_STEP_CHARS) return null;
    if (typeof newText === "string" && newText.length > MAX_STEP_CHARS) return null;
    steps.push({
      action,
      ...(oldText !== undefined ? { old: oldText } : {}),
      ...(newText !== undefined ? { new: newText } : {}),
      replaceAll: action === "edit" ? entry.replaceAll === true : false,
    });
  }
  return steps;
}

/** Read a regular UTF-8 file under `root` without ever blocking or escaping it. */
async function readRegular(rootReal: string, rawPath: string): Promise<string | null> {
  if (!rawPath.trim()) return null;
  let target: string;
  try {
    target = path.resolve(expandHome(rawPath));
    target = await fs.realpath(target);
    const rel = path.relative(rootReal, target);
    if (rel === ".." || rel.startsWith(".." + path.sep) || path.isAbsolute(rel)) return null;
  } catch {
    return null;
  }
  let handle: fs.FileHandle | null = null;
  try {
    handle = await fs.open(target, fsConstants.O_RDONLY | (fsConstants.O_NONBLOCK ?? 0));
    const info = await handle.stat();
    if (!info.isFile() || info.size > MAX_FILE_BYTES) return null;
    const chunks: Buffer[] = [];
    let total = 0;
    while (total <= MAX_FILE_BYTES) {
      const chunk = Buffer.alloc(64 * 1024);
      const { bytesRead } = await handle.read(chunk, 0, chunk.length, null);
      if (bytesRead === 0) break;
      chunks.push(chunk.subarray(0, bytesRead));
      total += bytesRead;
    }
    const data = Buffer.concat(chunks, Math.max(0, total));
    if (data.length > MAX_FILE_BYTES) return null;
    if (data.subarray(0, 8192).includes(0)) return null;
    return data.toString("utf8");
  } catch {
    return null;
  } finally {
    await handle?.close().catch(() => undefined);
  }
}

function countOccurrences(text: string, needle: string): number {
  if (needle === "") return text.length === 0 ? 1 : text.length + 1;
  let count = 0;
  let from = 0;
  for (;;) {
    const index = text.indexOf(needle, from);
    if (index === -1) return count;
    count += 1;
    from = index + needle.length;
  }
}

/** Apply the chain forward; a mismatch means the reverse was not exact. */
function replay(original: string, steps: readonly Step[]): string | null {
  let text = original;
  for (const step of steps) {
    if (step.action !== "edit" || step.old === undefined || step.new === undefined) return null;
    if (step.replaceAll) return null;
    if (countOccurrences(text, step.old) !== 1) return null;
    text = text.replace(step.old, step.new);
  }
  return text;
}

/** Undo the edit chain, or return null when it cannot be reconstructed. */
function originalText(current: string, steps: readonly Step[]): string | null {
  if (steps[0]?.action === "create") return "";
  let text = current;
  for (let index = steps.length - 1; index >= 0; index -= 1) {
    const step = steps[index]!;
    if (step.action !== "edit" || step.old === undefined || step.new === undefined || !step.new) return null;
    if (step.replaceAll) return null;
    // The Edit tool replaced a unique occurrence; the current file must
    // still hold exactly that one occurrence for the undo to be exact.
    if (countOccurrences(text, step.new) !== 1) return null;
    text = text.replace(step.new, step.old);
  }
  if (replay(text, steps) !== current) return null;
  return text;
}

/** Every line with its terminator; only a final unterminated line lacks one. */
function lines(text: string): string[] {
  if (!text) return [];
  const parts = text.split("\n");
  const finalNewline = parts.length > 0 && parts[parts.length - 1] === "";
  if (finalNewline) {
    parts.pop();
    return parts.map((line) => line + "\n");
  }
  return [...parts.slice(0, -1).map((line) => line + "\n"), parts[parts.length - 1]!];
}

type LineKind = "equal" | "delete" | "insert";
type Op = [LineKind, string];

/** Minimal equal/delete/insert script, or null past the quadratic bound. */
function lineOps(oldLines: readonly string[], newLines: readonly string[]): Op[] | null {
  let start = 0;
  while (start < oldLines.length && start < newLines.length && oldLines[start] === newLines[start]) start += 1;
  let endOld = oldLines.length;
  let endNew = newLines.length;
  while (endOld > start && endNew > start && oldLines[endOld - 1] === newLines[endNew - 1]) {
    endOld -= 1;
    endNew -= 1;
  }
  const oldMid = oldLines.slice(start, endOld);
  const newMid = newLines.slice(start, endNew);
  if (
    oldMid.length * newMid.length > MAX_DIFF_CELLS ||
    Math.max(oldMid.length, newMid.length) > MAX_DIFF_LINES
  ) {
    return null;
  }
  const rows = oldMid.length + 1;
  const cols = newMid.length + 1;
  const table: Uint32Array[] = [];
  for (let i = 0; i < rows; i += 1) table.push(new Uint32Array(cols));
  for (let i = 1; i < rows; i += 1) {
    const row = table[i]!;
    const previous = table[i - 1]!;
    const oldLine = oldMid[i - 1]!;
    for (let j = 1; j < cols; j += 1) {
      if (oldLine === newMid[j - 1]) row[j] = previous[j - 1]! + 1;
      else row[j] = previous[j]! >= row[j - 1]! ? previous[j]! : row[j - 1]!;
    }
  }
  const changes: Op[] = [];
  let i = oldMid.length;
  let j = newMid.length;
  while (i > 0 || j > 0) {
    if (i > 0 && j > 0 && oldMid[i - 1] === newMid[j - 1]) {
      changes.push(["equal", oldMid[i - 1]!]);
      i -= 1;
      j -= 1;
    } else if (j > 0 && (i === 0 || table[i]![j - 1]! >= table[i - 1]![j]!)) {
      changes.push(["insert", newMid[j - 1]!]);
      j -= 1;
    } else {
      changes.push(["delete", oldMid[i - 1]!]);
      i -= 1;
    }
  }
  changes.reverse();
  return [
    ...oldLines.slice(0, start).map((line): Op => ["equal", line]),
    ...changes,
    ...oldLines.slice(endOld).map((line): Op => ["equal", line]),
  ];
}

function bodyLine(prefix: string, token: string, marker: boolean): string[] {
  const body = prefix + token;
  if (token.endsWith("\n")) return [body];
  if (!marker) return [body + "\n"];
  return [body + "\n", "\\ No newline at end of file\n"];
}

type NumberedOp = [LineKind, string, number, number];

/** Group ops into hunks with context, carrying line numbers per op. */
function hunks(ops: readonly Op[]): NumberedOp[][] {
  const numbered: NumberedOp[] = [];
  let oldLine = 1;
  let newLine = 1;
  for (const [kind, token] of ops) {
    numbered.push([kind, token, oldLine, newLine]);
    if (kind === "equal" || kind === "delete") oldLine += 1;
    if (kind === "equal" || kind === "insert") newLine += 1;
  }
  const changeIndexes: number[] = [];
  numbered.forEach(([kind], index) => {
    if (kind !== "equal") changeIndexes.push(index);
  });
  if (changeIndexes.length === 0) return [];
  const groups: NumberedOp[][] = [];
  let start = Math.max(0, changeIndexes[0]! - CONTEXT_LINES);
  let last = changeIndexes[0]!;
  for (const index of changeIndexes.slice(1)) {
    if (index - last > CONTEXT_LINES * 2 + 1) {
      const end = Math.min(numbered.length, last + CONTEXT_LINES + 1);
      groups.push(numbered.slice(start, end));
      start = Math.max(0, index - CONTEXT_LINES);
    }
    last = index;
  }
  const end = Math.min(numbered.length, last + CONTEXT_LINES + 1);
  groups.push(numbered.slice(start, end));
  return groups;
}

function buildPatch(filePath: string, oldText: string, newText: string): [string, number, number] | null {
  const ops = lineOps(lines(oldText), lines(newText));
  if (ops === null) return null;
  let added = 0;
  let removed = 0;
  for (const [kind] of ops) {
    if (kind === "insert") added += 1;
    else if (kind === "delete") removed += 1;
  }
  if (added === 0 && removed === 0) return null;
  const status = !oldText ? "added" : !newText ? "deleted" : "modified";
  const out: string[] = [`diff --git a/${filePath} b/${filePath}\n`];
  if (status === "added") out.push("new file mode 100644\n");
  else if (status === "deleted") out.push("deleted file mode 100644\n");
  out.push(status === "added" ? "--- /dev/null\n" : `--- a/${filePath}\n`);
  out.push(status === "deleted" ? "+++ /dev/null\n" : `+++ b/${filePath}\n`);
  for (const hunk of hunks(ops)) {
    const oldStart = hunk[0]![2];
    const newStart = hunk[0]![3];
    const oldCount = hunk.filter(([kind]) => kind !== "insert").length;
    const newCount = hunk.filter(([kind]) => kind !== "delete").length;
    // A pure insertion/deletion names the line before the affected range.
    const oldHeader = oldCount > 0 ? oldStart : Math.max(0, oldStart - 1);
    const newHeader = newCount > 0 ? newStart : Math.max(0, newStart - 1);
    out.push(`@@ -${oldHeader},${oldCount} +${newHeader},${newCount} @@\n`);
    for (const [kind, token] of hunk) {
      if (kind === "equal") out.push(...bodyLine(" ", token, true));
      else if (kind === "delete") out.push(...bodyLine("-", token, true));
      else out.push(...bodyLine("+", token, true));
    }
  }
  let patch = out.join("");
  if (patch.length > MAX_PATCH_CHARS) patch = patch.slice(0, MAX_PATCH_CHARS);
  return [patch, added, removed];
}

export async function cumulativeChanges(
  root: string,
  chains: readonly EditChain[],
  opts: { maxFiles?: number; maxBytes?: number; deadlineAt?: number } = {},
): Promise<CumulativeResult> {
  const empty: CumulativeResult = { files: [], fileCount: 0, truncated: false, source: "cumulative" };
  const maxFiles =
    typeof opts.maxFiles === "number" && Number.isInteger(opts.maxFiles) && opts.maxFiles > 0
      ? Math.min(opts.maxFiles, CUMULATIVE_MAX_FILES)
      : CUMULATIVE_MAX_FILES;
  const maxBytes =
    typeof opts.maxBytes === "number" && Number.isInteger(opts.maxBytes) && opts.maxBytes > 0
      ? Math.min(opts.maxBytes, MAX_TOTAL_BYTES)
      : MAX_TOTAL_BYTES;
  let rootReal: string;
  try {
    rootReal = await fs.realpath(root);
  } catch {
    return empty;
  }
  const deadline = Math.min(Date.now() + DEADLINE_MS, opts.deadlineAt ?? Number.POSITIVE_INFINITY);
  const files: ChangesFilePayload[] = [];
  let truncated = chains.length > maxFiles;
  let total = 0;
  for (const entry of chains.slice(0, maxFiles)) {
    if (Date.now() > deadline) {
      truncated = true;
      break;
    }
    const steps = stepsOf(entry);
    if (!steps) continue;
    const current = await readRegular(rootReal, entry.path);
    if (current === null) continue;
    const original = originalText(current, steps);
    if (original === null) continue;
    const built = buildPatch(entry.path, original, current);
    if (!built) continue;
    const [patch, added, removed] = built;
    if (total + patch.length > maxBytes) {
      truncated = true;
      break;
    }
    total += patch.length;
    files.push({
      path: entry.path,
      old_path: null,
      status: !original ? "added" : !current ? "deleted" : "modified",
      added,
      removed,
      binary: false,
      patch,
      truncated: patch.length >= MAX_PATCH_CHARS,
    });
  }
  return { files, fileCount: files.length, truncated, source: "cumulative" };
}
