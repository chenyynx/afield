import type {
  CallOptions,
  SlotKind,
  SlotSnapshot,
  SlotSummary,
  Snapshot,
  TimelineSlice,
  ToolItem,
  Turn,
} from "@afield/aap";

import { buildUnifiedDiffPatch, isUnifiedDiffPatch } from "../agents/compact-diff.js";

/**
 * The Changes RPCs' evidence: one row per settled file-editing tool call in a
 * session's AAP timeline (M2 #10, Wave 4b).
 *
 * The control plane stores no conversation content, so the connector derives
 * turn scope, the non-git reconstruction and the outside-repository merge
 * from the same timeline it serves to clients. `Turn.id` plays the role the
 * v2 server's `source.turnId` played (the end-of-turn pill groups by it), and
 * a subagent slot's rows are attributed to the main turn that dispatched it
 * (`SlotSummary.parent_turn_id`, inherited through nested slots).
 */

export type RowAction = "add" | "update" | "delete" | "unknown";

/** One file change made by a tool call. */
export interface RowChange {
  /** The path exactly as the runtime reported it (absolute or cwd-relative). */
  path: string;
  action: RowAction;
  /**
   * Patch text. Claude's Edit/MultiEdit carry the same pseudo unified diff v2
   * produced (`--- path` / `+++ path` / `@@` / `-old` / `+new`); ACP/Agy diffs
   * and compacted entries carry a real unified patch; Codex carries its patch
   * fragment; a Write carries the raw file body (`rawWrite`).
   */
  patch: string;
  /** True when `patch` is the raw body a Write wrote, not a diff. */
  rawWrite: boolean;
  /** Whole-file pre/post text of a content-pair diff; fed to cumulative replay. */
  contentOld?: string;
  contentNew?: string;
}

/** One file-editing tool call. */
export interface ChangeRow {
  /** Main timeline turn id; null for a row whose dispatching turn is unknown. */
  turnId: string | null;
  /** A subagent slot row (counts for the turn page, not for turn ordering). */
  isChild: boolean;
  turnStartedAt?: string;
  turnEndedAt?: string | null;
  itemId: string;
  seq: number;
  /** The runtime's tool name when the adapter declares one (`claude/tool`). */
  toolName: string | null;
  toolKind: string;
  status: string;
  /** True only for a terminal, successful call (failed/live calls are not evidence). */
  settled: boolean;
  /** For a Write: whether the result proves create vs overwrite vs unknown. */
  writeKind: "create" | "update" | "unknown";
  input?: Record<string, unknown>;
  changes: RowChange[];
}

/** The page the Changes RPCs need; `deadlineAt` is a `Date.now()` instant. */
export interface ChangesTimelineSource {
  getSnapshot(
    params: { session_id: string; max_turns?: number; slot_kinds?: SlotKind[] },
    ctx: CallOptions,
  ): Promise<Snapshot>;
  getTimeline(
    params: { session_id: string; max_turns: number; before_turn_seq?: number },
    ctx: CallOptions,
  ): Promise<TimelineSlice>;
  getSlot(params: { session_id: string; slot_id: string; max_turns?: number }, ctx: CallOptions): Promise<SlotSnapshot>;
}

/** Turns fetched per timeline page while walking back for the change window. */
export const CHANGES_PAGE_TURNS = 20;
/** Hard cap on pages walked for one Changes read (600 turns at the page size). */
export const CHANGES_MAX_PAGES = 30;
/** Turns fetched per subagent slot timeline. */
export const CHANGES_SLOT_MAX_TURNS = 20;
/** Hard cap on slot timelines fetched for one window. */
export const CHANGES_MAX_SLOTS = 40;

function isRec(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function str(value: unknown): string | undefined {
  return typeof value === "string" && value.length > 0 ? value : undefined;
}

/** Lines the way Python's `str.splitlines()` splits: one trailing newline ends the last line. */
function splitLinesText(text: string): string[] {
  if (!text) return [];
  const lines = text.split(/\r\n|\r|\n/u);
  if (lines.length > 0 && lines[lines.length - 1] === "") lines.pop();
  return lines;
}

/** The Claude kind pseudo-diff v2 produced for an Edit/MultiEdit/NotebookEdit. */
function editDiff(path: string, oldText: string, newText: string, includeHeader: boolean): string {
  const lines: string[] = [];
  if (includeHeader) lines.push(`--- ${path}`, `+++ ${path}`);
  lines.push("@@");
  for (const line of splitLinesText(oldText)) lines.push(`-${line}`);
  for (const line of splitLinesText(newText)) lines.push(`+${line}`);
  return lines.join("\n");
}

/** Whether `text` is a unified diff / patch fragment (Codex sends these without headers). */
export function looksLikePatchFragment(text: string): boolean {
  const lines = text.split(/\r?\n/u).filter((line) => line.length > 0);
  if (lines.length === 0) return false;
  if (lines.some((line) => line.startsWith("@@") || line.startsWith("diff --git "))) return true;
  if (lines.some((line) => line.startsWith("--- ")) && lines.some((line) => line.startsWith("+++ "))) return true;
  // A bare hunk body (`+hello\n`): every line is prefixed and at least one is a change.
  return (
    lines.every((line) => /^[+\- \\]/u.test(line)) &&
    lines.some((line) => line.startsWith("+") || line.startsWith("-"))
  );
}

function baseAction(kind: string): RowAction {
  if (kind === "write") return "add";
  if (kind === "delete") return "delete";
  if (kind === "edit") return "update";
  return "unknown";
}

function toolNameOf(tool: ToolItem): string | null {
  const ext = tool.ext;
  const fromExt = isRec(ext) ? ext["claude/tool"] : undefined;
  return typeof fromExt === "string" && fromExt.length > 0 ? fromExt : null;
}

function writeKindOf(tool: ToolItem): "create" | "update" | "unknown" {
  const ext = isRec(tool.ext) ? tool.ext : {};
  const declared = ext["claude/file_write_kind"];
  if (declared === "create" || declared === "update") return declared;
  // The settled lineStat is the cross-adapter authority: a counted Write is a
  // create, a skipped one is the Write-update verdict.
  const stat = ext["afield/line_stat"];
  if (isRec(stat)) {
    if (stat.kind === "skipped") return "update";
    if (stat.kind === "counted") return "create";
  }
  return "unknown";
}

function fallbackPathOf(input: Record<string, unknown> | undefined, locationPath: string | undefined): string {
  const i = input ?? {};
  return str(i.file_path) ?? str(i.notebook_path) ?? str(i.path) ?? locationPath ?? "";
}

const CLAUDE_EDIT_TOOLS = new Set(["Edit", "MultiEdit", "NotebookEdit"]);
const CLAUDE_WRITE_TOOLS = new Set(["Write"]);

function changesFromDiffs(
  diffs: NonNullable<ToolItem["diffs"]>,
  kind: string,
  toolName: string | null,
): RowChange[] {
  const out: RowChange[] = [];
  let header = true;
  const action = baseAction(kind);
  const isClaudeSnippetTool = toolName !== null && (CLAUDE_EDIT_TOOLS.has(toolName) || CLAUDE_WRITE_TOOLS.has(toolName));
  for (const diff of diffs) {
    const path = typeof diff.path === "string" ? diff.path : "";
    if (!path.trim()) continue;
    const oldText = typeof diff.old_text === "string" ? diff.old_text : undefined;
    const newText = typeof diff.new_text === "string" ? diff.new_text : "";

    if (toolName !== null && CLAUDE_WRITE_TOOLS.has(toolName)) {
      out.push({ path, action: "add", patch: newText, rawWrite: true });
      header = false;
      continue;
    }
    if (isClaudeSnippetTool) {
      // A large Edit was compacted into a real unified patch by the hub.
      if (isUnifiedDiffPatch(oldText, newText)) {
        out.push({ path, action, patch: newText, rawWrite: false });
      } else {
        out.push({ path, action, patch: editDiff(path, oldText ?? "", newText, header), rawWrite: false });
      }
      header = false;
      continue;
    }
    if (isUnifiedDiffPatch(oldText, newText)) {
      out.push({ path, action, patch: newText, rawWrite: false });
      continue;
    }
    if (oldText === undefined && looksLikePatchFragment(newText)) {
      // Codex's native fileChange carries a unified diff fragment, not a body.
      out.push({ path, action: kind === "delete" ? "delete" : "update", patch: newText, rawWrite: false });
      continue;
    }
    if (oldText !== undefined) {
      out.push({
        path,
        action,
        patch: buildUnifiedDiffPatch(path, oldText, newText),
        rawWrite: false,
        contentOld: oldText,
        contentNew: newText,
      });
      continue;
    }
    // No old text: the runtime says the file was created.
    out.push({
      path,
      action: kind === "delete" ? "delete" : "add",
      patch: buildUnifiedDiffPatch(path, "", newText),
      rawWrite: false,
      contentOld: "",
      contentNew: newText,
    });
  }
  return out;
}

function changesFromInput(input: Record<string, unknown> | undefined, kind: string, toolName: string | null): RowChange[] {
  const i = input ?? {};
  const path = fallbackPathOf(input, undefined);
  if (!path.trim()) return [];
  const action = baseAction(kind);
  if (toolName === "Write" && typeof i.content === "string") {
    return [{ path, action: "add", patch: i.content, rawWrite: true }];
  }
  if (toolName === "Edit" && typeof i.new_string === "string") {
    return [
      {
        path,
        action,
        patch: editDiff(path, typeof i.old_string === "string" ? i.old_string : "", i.new_string, true),
        rawWrite: false,
      },
    ];
  }
  if (toolName === "MultiEdit" && Array.isArray(i.edits)) {
    const out: RowChange[] = [];
    let header = true;
    for (const edit of i.edits) {
      if (!isRec(edit) || typeof edit.new_string !== "string") continue;
      out.push({
        path,
        action,
        patch: editDiff(path, typeof edit.old_string === "string" ? edit.old_string : "", edit.new_string, header),
        rawWrite: false,
      });
      header = false;
    }
    return out;
  }
  if (toolName === "NotebookEdit" && typeof i.new_source === "string") {
    return [{ path, action, patch: editDiff(path, "", i.new_source, true), rawWrite: false }];
  }
  return [{ path, action, patch: "", rawWrite: false }];
}

/** One tool item's file changes, or null when the item is not a file edit. */
export function changesForToolItem(tool: ToolItem): RowChange[] | null {
  const kind = tool.kind;
  const diffs = Array.isArray(tool.diffs) ? tool.diffs : undefined;
  const fileKind = kind === "edit" || kind === "write" || kind === "delete";
  if (!fileKind && (!diffs || diffs.length === 0)) return null;
  const toolName = toolNameOf(tool);
  const input = isRec(tool.input) ? tool.input : undefined;
  let changes: RowChange[] = [];
  if (diffs && diffs.length > 0) {
    changes = changesFromDiffs(diffs, kind, toolName);
  }
  if (changes.length === 0) {
    changes = changesFromInput(input, kind, toolName);
  }
  if (changes.length === 0) {
    const path = fallbackPathOf(input, tool.locations?.[0]?.path);
    if (!path.trim()) return null;
    changes = [{ path, action: baseAction(kind), patch: "", rawWrite: false }];
  }
  return changes;
}

function rowFromItem(
  item: ToolItem,
  ctx: { turnId: string | null; isChild: boolean; turnStartedAt?: string; turnEndedAt?: string | null },
): ChangeRow | null {
  const changes = changesForToolItem(item);
  if (!changes) return null;
  const toolName = toolNameOf(item);
  const writeKind = writeKindOf(item);
  return {
    turnId: ctx.turnId,
    isChild: ctx.isChild,
    ...(ctx.turnStartedAt !== undefined ? { turnStartedAt: ctx.turnStartedAt } : {}),
    ...(ctx.turnEndedAt !== undefined ? { turnEndedAt: ctx.turnEndedAt } : {}),
    itemId: item.id,
    seq: item.seq,
    toolName,
    toolKind: item.kind,
    status: item.status,
    settled: item.status === "completed",
    writeKind,
    ...(isRec(item.input) ? { input: item.input } : {}),
    changes,
  };
}

/**
 * Flatten turns into change rows in creation order (turns ascending, items
 * ascending). `turnIdOf` names the turn a row belongs to: the turn's own id
 * for the main timeline, the dispatching turn for a subagent slot.
 */
export function rowsFromTurns(
  turns: readonly Turn[],
  opts: {
    isChild?: boolean;
    turnIdOf?: (turn: Turn) => string | null;
    turnMeta?: (turn: Turn) => { startedAt?: string; endedAt?: string | null };
  } = {},
): ChangeRow[] {
  const rows: ChangeRow[] = [];
  for (const turn of turns) {
    const turnId = opts.turnIdOf ? opts.turnIdOf(turn) : turn.id;
    const meta = opts.turnMeta?.(turn);
    const startedAt = meta?.startedAt ?? turn.started_at;
    const endedAt = meta ? (meta.endedAt ?? null) : (turn.ended_at ?? turn.started_at ?? null);
    for (const item of turn.items) {
      if (item.type !== "tool") continue;
      const row = rowFromItem(item, {
        turnId,
        isChild: opts.isChild === true,
        ...(startedAt !== undefined ? { turnStartedAt: startedAt } : {}),
        turnEndedAt: endedAt,
      });
      if (row) rows.push(row);
    }
  }
  return rows;
}

function slotExt(slot: SlotSummary): Record<string, unknown> {
  return isRec(slot.ext) ? slot.ext : {};
}

/**
 * The main turn a slot's rows belong to. A slot dispatched by a main turn
 * names it in `parent_turn_id`; a nested subagent slot inherits it through
 * the same parent-slot link the client uses (`claude/parent_slot_id`).
 */
function slotParentTurn(slot: SlotSummary, byId: ReadonlyMap<string, SlotSummary>): string | null {
  let cur: SlotSummary | undefined = slot;
  const seen = new Set<string>();
  while (cur && !seen.has(cur.id)) {
    seen.add(cur.id);
    if (typeof cur.parent_turn_id === "string" && cur.parent_turn_id.length > 0) return cur.parent_turn_id;
    const parentSlotId: unknown = slotExt(cur)["claude/parent_slot_id"];
    cur = typeof parentSlotId === "string" && parentSlotId.length > 0 ? byId.get(parentSlotId) : undefined;
  }
  return null;
}

/**
 * Walk the session timeline for the Changes window: newest turns first up to
 * `maxRows` file-change rows (the v2 server's 501-row window), stopping when
 * older turns exist (`truncated: true`) or the deadline is reached. Subagent
 * slot timelines whose dispatching turn is in the window are folded in as
 * child rows of that turn.
 */
export async function collectSessionChangeRows(
  source: ChangesTimelineSource,
  childId: string,
  opts: { maxRows: number; deadlineAt: number; ctx?: CallOptions },
): Promise<{ rows: ChangeRow[]; truncated: boolean }> {
  const ctx = opts.ctx ?? {};
  const snap = await source.getSnapshot(
    { session_id: childId, max_turns: CHANGES_PAGE_TURNS, slot_kinds: ["timeline"] },
    ctx,
  );
  let turns: Turn[] = [...snap.turns];
  let rows: ChangeRow[] = rowsFromTurns(turns);
  let hasMore = snap.has_more;
  let pages = 1;
  while (
    hasMore &&
    rows.length < opts.maxRows &&
    pages < CHANGES_MAX_PAGES &&
    Date.now() < opts.deadlineAt
  ) {
    const oldest = turns[0];
    if (!oldest) break;
    const slice = await source.getTimeline(
      { session_id: childId, max_turns: CHANGES_PAGE_TURNS, before_turn_seq: oldest.seq },
      ctx,
    );
    if (slice.turns.length === 0) {
      hasMore = slice.has_more;
      break;
    }
    turns = [...slice.turns, ...turns];
    rows = [...rowsFromTurns(slice.turns), ...rows];
    hasMore = slice.has_more;
    pages += 1;
  }
  let truncated = hasMore;
  // The window is the newest `maxRows` rows (the v2 server's 501-row window);
  // a page can push it past the ceiling, and the oldest rows are dropped.
  if (rows.length > opts.maxRows) {
    rows = rows.slice(rows.length - opts.maxRows);
    truncated = true;
  }

  const windowTurnIds = new Set(turns.map((t) => t.id));
  const byId = new Map<string, SlotSummary>();
  for (const slot of snap.slots) byId.set(slot.id, slot);
  const turnById = new Map(turns.map((t) => [t.id, t]));
  const childRows: ChangeRow[] = [];
  let fetched = 0;
  for (const slot of snap.slots) {
    if (slot.kind !== "timeline") continue;
    const turnId = slotParentTurn(slot, byId);
    if (!turnId || !windowTurnIds.has(turnId)) continue;
    if (fetched >= CHANGES_MAX_SLOTS || Date.now() >= opts.deadlineAt) {
      truncated = true;
      break;
    }
    try {
      const slotSnap = await source.getSlot(
        { session_id: childId, slot_id: slot.id, max_turns: CHANGES_SLOT_MAX_TURNS },
        ctx,
      );
      fetched += 1;
      if (slotSnap.kind !== "timeline") continue;
      if (slotSnap.has_more) truncated = true;
      const main = turnById.get(turnId);
      const meta = main
        ? { startedAt: main.started_at, endedAt: main.ended_at ?? main.started_at ?? null }
        : {};
      childRows.push(
        ...rowsFromTurns(slotSnap.turns, {
          isChild: true,
          turnIdOf: () => turnId,
          turnMeta: () => meta,
        }),
      );
    } catch {
      // A slot whose timeline cannot be read leaves the window incomplete.
      truncated = true;
    }
  }
  if (childRows.length > 0) rows = [...rows, ...childRows];
  return { rows, truncated };
}
