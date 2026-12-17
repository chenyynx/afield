import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import type { SlotSnapshot, Snapshot, TimelineSlice, Turn } from "@afield/aap";

import { DeviceOpsError } from "../src/runtime/device/device-ops.js";
import { getChangeScopes, getChanges, type ChangesHost } from "../src/runtime/changes/changes-service.js";
import { cumulativeChanges } from "../src/runtime/changes/cumulative-diff.js";
import {
  classifyOutsidePaths,
  withOutsideRepoFiles,
} from "../src/runtime/changes/outside-repo.js";
import {
  collectSessionChangeRows,
  rowsFromTurns,
  type ChangeRow,
  type ChangesTimelineSource,
} from "../src/runtime/changes/session-rows.js";
import {
  addedFilePatch,
  changePaths,
  diffCounts,
  editedPaths,
  editChains,
  turnChanges,
  turnScopePage,
  turnSummaries,
  turnsWholeInWindow,
} from "../src/runtime/changes/turn-changes.js";

const GIT_ENV = {
  ...process.env,
  GIT_AUTHOR_NAME: "Test",
  GIT_AUTHOR_EMAIL: "test@example.com",
  GIT_COMMITTER_NAME: "Test",
  GIT_COMMITTER_EMAIL: "test@example.com",
};

function tempDir(t: test.TestContext, prefix: string): string {
  const dir = mkdtempSync(path.join(os.tmpdir(), prefix));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function git(cwd: string, args: string[]): string {
  return execFileSync("git", ["-c", "core.quotePath=false", ...args], {
    cwd,
    env: GIT_ENV,
    encoding: "utf8",
  }).trim();
}

async function expectCode(fn: () => Promise<unknown>, code: string): Promise<void> {
  await assert.rejects(fn, (err: unknown) => {
    assert.ok(err instanceof DeviceOpsError, `expected DeviceOpsError, got ${String(err)}`);
    assert.equal(err.code, code);
    return true;
  });
}

// ── AAP timeline fixtures ───────────────────────────────────────────────────────────────────────────────────────

function turnOf(id: string, seq: number, items: unknown[], extra: Partial<Turn> = {}): Turn {
  return {
    id,
    seq,
    status: "completed",
    started_at: "2026-12-17T10:00:00.000Z",
    ended_at: "2026-12-17T10:01:00.000Z",
    items: items as Turn["items"],
    ...extra,
  };
}

function claudeEdit(
  id: string,
  seq: number,
  filePath: string,
  oldString: string,
  newString: string,
  opts: { status?: string; replaceAll?: boolean } = {},
): unknown {
  return {
    id,
    seq,
    type: "tool",
    title: `Edit ${filePath}`,
    kind: "edit",
    status: opts.status ?? "completed",
    input: {
      file_path: filePath,
      old_string: oldString,
      new_string: newString,
      ...(opts.replaceAll ? { replace_all: true } : {}),
    },
    locations: [{ path: filePath }],
    diffs: [{ path: filePath, old_text: oldString, new_text: newString }],
    ext: { "claude/tool": "Edit", "afield/line_stat": { kind: "counted", added: 1, removed: 1 } },
  };
}

function claudeWrite(
  id: string,
  seq: number,
  filePath: string,
  content: string,
  writeKind: "create" | "update" | undefined,
  status = "completed",
): unknown {
  return {
    id,
    seq,
    type: "tool",
    title: `Write ${filePath}`,
    kind: "write",
    status,
    input: { file_path: filePath, content },
    locations: [{ path: filePath }],
    diffs: [{ path: filePath, new_text: content }],
    ext: {
      "claude/tool": "Write",
      ...(writeKind ? { "claude/file_write_kind": writeKind } : {}),
      "afield/line_stat":
        writeKind === "update"
          ? { kind: "skipped", reason: "write_update" }
          : { kind: "counted", added: content.split("\n").length, removed: 0 },
    },
  };
}

function claudeMultiEdit(
  id: string,
  seq: number,
  filePath: string,
  edits: Array<{ old_string: string; new_string: string }>,
): unknown {
  return {
    id,
    seq,
    type: "tool",
    title: `MultiEdit ${filePath}`,
    kind: "edit",
    status: "completed",
    input: { file_path: filePath, edits },
    locations: [{ path: filePath }],
    diffs: edits.map((e) => ({ path: filePath, old_text: e.old_string, new_text: e.new_string })),
    ext: { "claude/tool": "MultiEdit", "afield/line_stat": { kind: "counted", added: edits.length, removed: edits.length } },
  };
}

function codexFileChange(id: string, seq: number, filePath: string, diff: string): unknown {
  return {
    id,
    seq,
    type: "tool",
    title: `Edit ${filePath}`,
    kind: "edit",
    status: "completed",
    input: { paths: [filePath] },
    locations: [{ path: filePath }],
    diffs: [{ path: filePath, new_text: diff }],
  };
}

function acpFileChange(
  id: string,
  seq: number,
  filePath: string,
  diffs: Array<{ old_text?: string; new_text: string }>,
  kind = "edit",
): unknown {
  return {
    id,
    seq,
    type: "tool",
    title: `edit ${filePath}`,
    kind,
    status: "completed",
    diffs: diffs.map((diff) => ({ path: filePath, ...diff })),
  };
}

function acpEdit(id: string, seq: number, filePath: string, oldText: string, newText: string): unknown {
  return {
    id,
    seq,
    type: "tool",
    title: `edit ${filePath}`,
    kind: "edit",
    status: "completed",
    diffs: [{ path: filePath, old_text: oldText, new_text: newText }],
  };
}

function changesHost(cwd: string | null, rows: ChangeRow[] | Error, truncated = false): ChangesHost {
  return {
    resolveSessionCwd: (id) => (id === "claude:child-1" ? cwd : null),
    readSessionChangeRows: async () => {
      if (rows instanceof Error) throw rows;
      return { rows, truncated };
    },
  };
}

// ── row building ───────────────────────────────────────────────────────────────────────────────────────────────

test("rowsFromTurns builds Edit, Write, MultiEdit, Codex and ACP rows", () => {
  const turns = [
    turnOf("turn-1", 1, [
      claudeEdit("e1", 1, "/work/repo/a.ts", "one\ntwo", "one\nTWO"),
      claudeWrite("w1", 2, "/work/repo/new.ts", "hello\nworld\n", "create"),
      claudeWrite("w2", 3, "/work/repo/old.ts", "body\n", "update"),
      claudeMultiEdit("m1", 4, "/work/repo/m.ts", [
        { old_string: "a", new_string: "A" },
        { old_string: "b", new_string: "B" },
      ]),
      codexFileChange("c1", 5, "codex.ts", "@@ -0,0 +1,1 @@\n+hello\n"),
      acpEdit("p1", 6, "/work/repo/acp.ts", "old\nline\n", "new\nline\n"),
      { id: "r1", seq: 7, type: "tool", title: "Read a.ts", kind: "read", status: "completed" },
    ]),
  ];
  const rows = rowsFromTurns(turns);
  assert.equal(rows.length, 6);
  const [edit, writeCreate, writeUpdate, multi, codex, acp] = rows;
  assert.equal(edit!.turnId, "turn-1");
  assert.equal(edit!.toolName, "Edit");
  assert.equal(edit!.settled, true);
  assert.equal(edit!.changes.length, 1);
  assert.equal(edit!.changes[0]!.action, "update");
  assert.equal(edit!.changes[0]!.rawWrite, false);
  // The snippet pseudo-diff marks every old snippet line removed and every new one added.
  assert.deepEqual(diffCounts(edit!.changes[0]!.patch), [2, 2]);
  assert.match(edit!.changes[0]!.patch, /^--- \/work\/repo\/a\.ts\n\+\+\+ \/work\/repo\/a\.ts\n@@\n-one\n-two\n\+one\n\+TWO$/u);

  assert.equal(writeCreate!.writeKind, "create");
  assert.equal(writeCreate!.changes[0]!.rawWrite, true);
  assert.equal(writeCreate!.changes[0]!.patch, "hello\nworld\n");
  assert.equal(writeUpdate!.writeKind, "update");

  assert.equal(multi!.changes.length, 2);
  assert.equal(multi!.changes[0]!.patch.includes("+++ /work/repo/m.ts"), true);
  assert.equal(multi!.changes[1]!.patch.startsWith("@@"), true);

  assert.equal(codex!.toolName, null);
  assert.equal(codex!.changes[0]!.patch, "@@ -0,0 +1,1 @@\n+hello\n");
  assert.equal(codex!.changes[0]!.action, "add", "a @@ -0,0 + hunk creates the file");
  assert.deepEqual(diffCounts(codex!.changes[0]!.patch), [1, 0]);

  assert.equal(acp!.changes[0]!.contentOld, "old\nline\n");
  assert.equal(acp!.changes[0]!.contentNew, "new\nline\n");
  assert.deepEqual(diffCounts(acp!.changes[0]!.patch), [1, 1]);
  assert.match(acp!.changes[0]!.patch, /^--- a\/\/work\/repo\/acp\.ts\n\+\+\+ b\/\/work\/repo\/acp\.ts\n@@/u);
});

test("failed and live tool calls are rows but never evidence", () => {
  const turns = [
    turnOf("turn-1", 1, [
      claudeEdit("e1", 1, "/work/a.ts", "a", "b", { status: "failed" }),
      claudeEdit("e2", 2, "/work/a.ts", "a", "b", { status: "in_progress" }),
      claudeEdit("e3", 3, "/work/a.ts", "a", "b"),
    ]),
  ];
  const rows = rowsFromTurns(turns);
  assert.equal(rows.length, 3);
  assert.deepEqual(
    rows.map((row) => row.settled),
    [false, false, true],
  );
  const page = turnChanges(rows, "/work");
  assert.equal(page?.files.length, 1);
  assert.equal(page?.files[0]?.added, 1);
  assert.equal(page?.files[0]?.removed, 1);
});

// ── pure turn-changes helpers ─────────────────────────────────────────────────────────────────────────────────

test("turnChanges concatenates a file's edits, renders Write creates and skips Write updates", () => {
  const rows = rowsFromTurns([
    turnOf("turn-1", 1, [
      claudeEdit("e1", 1, "/work/a.ts", "one", "ONE"),
      claudeEdit("e2", 2, "/work/a.ts", "two", "TWO"),
      claudeEdit("e3", 3, "b.ts", "x", "y"),
      claudeWrite("w1", 4, "/work/new.md", "hello\nworld\n", "create"),
      claudeWrite("w2", 5, "/work/over.md", "fully replaced\n", "update"),
    ]),
  ]);
  const page = turnChanges(rows, "/work");
  assert.ok(page);
  assert.equal(page.source, "turn");
  assert.equal(page.base, "turn");
  assert.equal(page.is_git, true);
  const byPath = new Map(page.files.map((f) => [f.path, f]));
  const a = byPath.get("/work/a.ts");
  assert.ok(a);
  assert.equal(a.added, 2);
  assert.equal(a.removed, 2);
  assert.equal(a.status, "modified");
  assert.equal(a.patch.split("diff --git a//work/a.ts b//work/a.ts").length - 1, 2);
  const created = byPath.get("/work/new.md");
  assert.ok(created);
  assert.equal(created.status, "added");
  assert.equal(created.added, 2);
  assert.equal(created.removed, 0);
  assert.match(created.patch, /^diff --git a\/\/work\/new\.md b\/\/work\/new\.md\nnew file mode 100644\n/);
  assert.equal(byPath.has("/work/over.md"), false, "a Write update is never shown as a whole-file addition");
  assert.equal(page.file_count, 3);
});

test("addedFilePatch keeps the no-newline marker", () => {
  const [patch, count] = addedFilePatch("a.txt", "x\ny");
  assert.equal(count, 2);
  assert.match(patch, /\n\+x\n\+y\n\\ No newline at end of file\n$/u);
});

test("editChains: create short-circuits, Write updates and deletes drop the chain, ACP pairs become edits", () => {
  const createThenEdit = rowsFromTurns([
    turnOf("turn-1", 1, [
      claudeWrite("w1", 1, "/work/new.md", "a\n", "create"),
      claudeEdit("e1", 2, "/work/new.md", "a", "b"),
    ]),
  ]);
  assert.deepEqual(editChains(createThenEdit, "/work"), [
    { path: "/work/new.md", steps: [{ action: "create" }] },
  ]);

  const writeUpdate = rowsFromTurns([
    turnOf("turn-1", 1, [claudeWrite("w1", 1, "/work/over.md", "a\n", "update")]),
  ]);
  assert.deepEqual(editChains(writeUpdate, "/work"), []);

  const edited = rowsFromTurns([
    turnOf("turn-1", 1, [
      claudeEdit("e1", 1, "/work/a.ts", "one", "ONE"),
      claudeEdit("e2", 2, "/work/a.ts", "two", "TWO", { replaceAll: true }),
    ]),
  ]);
  assert.deepEqual(editChains(edited, "/work"), [
    {
      path: "/work/a.ts",
      steps: [
        { action: "edit", old: "one", new: "ONE", replaceAll: false },
        { action: "edit", old: "two", new: "TWO", replaceAll: true },
      ],
    },
  ]);

  const multi = rowsFromTurns([
    turnOf("turn-1", 1, [
      claudeMultiEdit("m1", 1, "/work/m.ts", [
        { old_string: "a", new_string: "A" },
        { old_string: "b", new_string: "B" },
      ]),
    ]),
  ]);
  assert.deepEqual(editChains(multi, "/work"), [
    {
      path: "/work/m.ts",
      steps: [
        { action: "edit", old: "a", new: "A", replaceAll: false },
        { action: "edit", old: "b", new: "B", replaceAll: false },
      ],
    },
  ]);

  const acp = rowsFromTurns([turnOf("turn-1", 1, [acpEdit("p1", 1, "/work/acp.ts", "old\n", "new\n")])]);
  assert.deepEqual(editChains(acp, "/work"), [
    { path: "/work/acp.ts", steps: [{ action: "edit", old: "old\n", new: "new\n", replaceAll: false }] },
  ]);

  const codex = rowsFromTurns([turnOf("turn-1", 1, [codexFileChange("c1", 1, "/work/c.ts", "@@ -1,1 +1,1 @@\n-x\n+y\n")])]);
  assert.deepEqual(editChains(codex, "/work"), []);

  // A content pair with a pre-image is a modification, never a creation —
  // even when the tool kind calls itself "write".
  const acpWrite = rowsFromTurns([turnOf("turn-1", 1, [acpFileChange("w1", 1, "/work/w.ts", [{ old_text: "old\n", new_text: "new\n" }], "write")])]);
  assert.equal(acpWrite[0]!.changes[0]!.action, "update");
  const acpWritePage = turnChanges(acpWrite, "/work");
  assert.equal(acpWritePage?.files[0]?.status, "modified");
  assert.equal(acpWritePage?.files[0]?.added, 1);
  assert.equal(acpWritePage?.files[0]?.removed, 1);
});

test("generic diffs without an old side are creations only when they carry a body", () => {
  // A new Markdown file whose body is a bullet list must stay a body, not a
  // patch fragment with two removed lines.
  const bullets = rowsFromTurns([turnOf("turn-1", 1, [acpFileChange("a1", 1, "/work/notes.md", [{ new_text: "- item 1\n- item 2\n" }])])]);
  const bulletPage = turnChanges(bullets, "/work");
  assert.equal(bulletPage?.files[0]?.status, "added");
  assert.equal(bulletPage?.files[0]?.added, 2);
  assert.equal(bulletPage?.files[0]?.removed, 0);

  // A diff block that names a path without a patch is not a creation.
  const empty = rowsFromTurns([turnOf("turn-1", 1, [acpFileChange("a2", 1, "/work/a.ts", [{ new_text: "" }])])]);
  assert.equal(empty[0]!.changes[0]!.action, "update");
  assert.equal(turnChanges(empty, "/work")?.files[0]?.status, "modified");
  assert.equal(turnChanges(empty, "/work")?.files[0]?.added, 0);
  assert.deepEqual(editChains(empty, "/work"), []);

  // A path-only row (an adapter transcript without diffs) proves nothing.
  const pathOnly = rowsFromTurns([
    turnOf("turn-1", 1, [
      { id: "p1", seq: 1, type: "tool", title: "Write a.ts", kind: "write", status: "completed", locations: [{ path: "/work/a.ts" }] },
      { id: "p2", seq: 2, type: "tool", title: "Edit b.ts", kind: "edit", status: "completed", locations: [{ path: "/work/b.ts" }] },
    ]),
  ]);
  assert.deepEqual(pathOnly.map((row) => row.changes[0]!.action), ["unknown", "unknown"]);
  assert.deepEqual(editChains(pathOnly, "/work"), []);
  const pathPage = turnChanges(pathOnly, "/work");
  assert.deepEqual(pathPage?.files.map((file) => [file.path, file.status, file.added]), [
    ["/work/a.ts", "modified", 0],
    ["/work/b.ts", "modified", 0],
  ]);
});

test("Codex fragments infer add and delete from their hunk headers", () => {
  const rows = rowsFromTurns([
    turnOf("turn-1", 1, [
      codexFileChange("c1", 1, "/work/new.ts", "@@ -0,0 +1,2 @@\n+hello\n+world\n"),
      codexFileChange("c2", 2, "/work/gone.ts", "@@ -1,2 +0,0 @@\n-bye\n-gone\n"),
      codexFileChange("c3", 3, "/work/keep.ts", "@@ -1,1 +1,1 @@\n-old\n+new\n"),
      codexFileChange("c4", 4, "/work/hdr.ts", "--- /dev/null\n+++ b/hdr.ts\n@@ -0,0 +1,1 @@\n+hi\n"),
    ]),
  ]);
  const page = turnChanges(rows, "/work");
  assert.ok(page);
  const byPath = new Map(page.files.map((file) => [file.path, file]));
  assert.equal(byPath.get("/work/new.ts")?.status, "added");
  assert.equal(byPath.get("/work/new.ts")?.added, 2);
  assert.equal(byPath.get("/work/gone.ts")?.status, "deleted");
  assert.equal(byPath.get("/work/gone.ts")?.removed, 2);
  assert.equal(byPath.get("/work/keep.ts")?.status, "modified");
  assert.equal(byPath.get("/work/keep.ts")?.added, 1);
  assert.equal(byPath.get("/work/keep.ts")?.removed, 1);
  assert.equal(byPath.get("/work/hdr.ts")?.status, "added");
});

test("a Claude Write without the structured kind falls back to its output text", () => {
  const writeCreate = {
    id: "w1",
    seq: 1,
    type: "tool",
    title: "Write /work/new.md",
    kind: "write",
    status: "completed",
    input: { file_path: "/work/new.md", content: "hello\n" },
    output: "File created successfully at: /work/new.md",
    diffs: [{ path: "/work/new.md", new_text: "hello\n" }],
    ext: { "claude/tool": "Write", "afield/line_stat": { kind: "uncounted", reason: "unknown_write_kind" } },
  };
  const writeUpdate = {
    ...writeCreate,
    id: "w2",
    seq: 2,
    output: "The file /work/old.md has been updated. Here's the result of running `cat -n`:",
    input: { file_path: "/work/old.md", content: "body\n" },
    diffs: [{ path: "/work/old.md", new_text: "body\n" }],
  };
  const rows = rowsFromTurns([turnOf("turn-1", 1, [writeCreate, writeUpdate])]);
  assert.deepEqual(rows.map((row) => row.writeKind), ["create", "update"]);
  const page = turnChanges(rows, "/work");
  assert.deepEqual(page?.files.map((file) => [file.path, file.status]), [["/work/new.md", "added"]]);
  assert.deepEqual(editChains(rows, "/work"), [{ path: "/work/new.md", steps: [{ action: "create" }] }]);
});

test("turnSummaries orders by the latest main row and child rows never lift an older turn", () => {
  const turns = [
    turnOf("turn-1", 1, [claudeEdit("e1", 1, "/work/old.ts", "a", "b")], {
      started_at: "2026-12-17T09:00:00.000Z",
      ended_at: "2026-12-17T09:01:00.000Z",
    }),
    turnOf("turn-2", 2, [claudeEdit("e2", 1, "/work/new.ts", "c", "d")], {
      started_at: "2026-12-17T10:00:00.000Z",
      ended_at: "2026-12-17T10:01:00.000Z",
    }),
  ];
  const mainRows = rowsFromTurns(turns);
  // A background subagent slot dispatched by turn-1 settles after turn-2 ran.
  const childRow: ChangeRow = {
    ...mainRows[0]!,
    isChild: true,
    turnId: "turn-1",
    itemId: "child-1",
    changes: [{ path: "/work/child.ts", action: "update", patch: "@@\n+x", rawWrite: false }],
  };
  const rows = [...mainRows, childRow];
  const summary = turnSummaries(rows, "/work", false);
  assert.deepEqual(
    summary.turns.map((turn) => [turn.id, turn.fileCount, turn.partial]),
    [
      ["turn-2", 1, false],
      ["turn-1", 2, false],
    ],
  );
  assert.equal(summary.turns[1]!.startedAt, "2026-12-17T09:00:00.000Z");
  assert.equal(summary.turns[1]!.endedAt, "2026-12-17T09:01:00.000Z");
  assert.equal(summary.cut, false);

  // A turn with only child rows sorts after every turn with a main row.
  const childOnly: ChangeRow = { ...childRow, turnId: "turn-3" };
  const withChildOnly = turnSummaries([...rows, childOnly], "/work", false);
  assert.deepEqual(
    withChildOnly.turns.map((turn) => turn.id),
    ["turn-2", "turn-1", "turn-3"],
  );
});

test("a cut window marks only unproven turns partial and turnsWholeInWindow proves later turns", () => {
  const rows = rowsFromTurns([
    turnOf("turn-1", 1, [claudeEdit("e1", 1, "/work/a.ts", "a", "b")]),
    turnOf("turn-2", 2, [claudeEdit("e2", 1, "/work/a.ts", "c", "d")]),
    turnOf("turn-3", 3, [claudeEdit("e3", 1, "/work/a.ts", "e", "f")]),
  ]);
  assert.deepEqual([...turnsWholeInWindow(rows)].sort(), ["turn-2", "turn-3"]);
  const summary = turnSummaries(rows, "/work", true);
  assert.equal(summary.cut, true);
  assert.deepEqual(
    summary.turns.map((turn) => [turn.id, turn.partial]),
    [
      ["turn-3", false],
      ["turn-2", false],
      ["turn-1", true],
    ],
  );
});

test("turnSummaries lists at most 20 turns and flags the cut", () => {
  const turns = Array.from({ length: 22 }, (_, index) =>
    turnOf(`turn-${index + 1}`, index + 1, [`e${index}`].map((id) => claudeEdit(id, 1, `/work/f${index}.ts`, "a", "b"))),
  );
  const summary = turnSummaries(rowsFromTurns(turns), "/work", false);
  assert.equal(summary.turns.length, 20);
  assert.equal(summary.turns[0]!.id, "turn-22");
  assert.equal(summary.turns[19]!.id, "turn-3");
  assert.equal(summary.cut, true);
});

test("turnScopePage shows only the chosen turn, relative to the session cwd", () => {
  const rows = rowsFromTurns([
    turnOf("turn-1", 1, [claudeEdit("e1", 1, "/work/a.md", "one", "ONE")]),
    turnOf("turn-2", 2, [
      claudeEdit("e2", 1, "/work/sub/b.md", "x", "y"),
      claudeEdit("e3", 2, "/other/c.md", "p", "q"),
    ]),
  ]);
  const page = turnScopePage(rows, "/work", "turn-2", { rowsTruncated: false });
  assert.equal(page.scope, "turn");
  assert.equal(page.turn, "turn-2");
  assert.equal(page.base, "turn");
  assert.equal(page.head, null);
  assert.equal(page.source, undefined);
  assert.equal(page.is_git, true);
  assert.deepEqual(
    page.files.map((file) => [file.path, file.source]),
    [
      ["sub/b.md", "turn"],
      ["/other/c.md", "turn"],
    ],
  );
  const first = turnScopePage(rows, "/work", "turn-1", { rowsTruncated: false });
  assert.deepEqual(first.files.map((file) => file.path), ["a.md"]);

  const empty = turnScopePage(rows, "/work", null, { rowsTruncated: false });
  assert.equal(empty.turn, null);
  assert.deepEqual(empty.files, []);
  assert.equal(empty.truncated, false);
});

test("changePaths and editedPaths bound and canonicalize the session's files", () => {
  const rows = rowsFromTurns([
    turnOf("turn-1", 1, [
      claudeEdit("e1", 1, "src/a.ts", "a", "b"),
      claudeEdit("e2", 2, "/work/src/a.ts", "a", "b"),
      claudeEdit("e3", 3, "/work/.git/config", "a", "b"),
    ]),
  ]);
  assert.deepEqual(changePaths(rows), ["src/a.ts", "/work/src/a.ts", "/work/.git/config"]);
  const edited = editedPaths(rows, "/work");
  assert.equal(edited.cut, false);
  assert.deepEqual(
    [...edited.paths].sort(),
    ["/work/src/a.ts"],
    "the same file written two ways is one candidate; .git internals never are",
  );
});

// ── timeline paging / slot rows ───────────────────────────────────────────────────────────────────────────────

function snapshotOf(turns: Turn[], slots: unknown[], hasMore: boolean): Snapshot {
  return {
    session: {} as Snapshot["session"],
    load: { state: "ready" },
    epoch: "e1",
    turns,
    has_more: hasMore,
    queued: [],
    interactions: [],
    slots: slots as Snapshot["slots"],
  };
}

test("collectSessionChangeRows pages back until maxRows and flags a cut window", async () => {
  const page1 = [turnOf("turn-2", 2, [claudeEdit("e2", 1, "b.ts", "a", "b")])];
  const page2 = [turnOf("turn-1", 1, [claudeEdit("e1", 1, "a.ts", "a", "b")])];
  const page3 = [turnOf("turn-0", 0, [claudeEdit("e0", 1, "z.ts", "a", "b")])];
  const calls: Array<number | undefined> = [];
  const source: ChangesTimelineSource = {
    getSnapshot: async () => snapshotOf(page1, [], true),
    getTimeline: async (params): Promise<TimelineSlice> => {
      calls.push(params.before_turn_seq);
      if (params.before_turn_seq === 2) return { epoch: "e1", turns: page2, has_more: true };
      return { epoch: "e1", turns: page3, has_more: false };
    },
    getSlot: async () => {
      throw new Error("no slots");
    },
  };
  const collected = await collectSessionChangeRows(source, "child-1", { maxRows: 501, deadlineAt: Date.now() + 5000 });
  assert.deepEqual(calls, [2, 1]);
  assert.equal(collected.truncated, false);
  assert.deepEqual(
    collected.rows.map((row) => [row.turnId, row.changes[0]!.path]),
    [
      ["turn-0", "z.ts"],
      ["turn-1", "a.ts"],
      ["turn-2", "b.ts"],
    ],
  );

  // Stopping because maxRows is reached while older turns exist cuts the window.
  calls.length = 0;
  const cut = await collectSessionChangeRows(source, "child-1", { maxRows: 2, deadlineAt: Date.now() + 5000 });
  assert.deepEqual(calls, [2]);
  assert.equal(cut.truncated, true);
  assert.equal(cut.rows.length, 2);
});

test("collectSessionChangeRows folds a subagent slot's rows into its dispatching turn", async () => {
  const main = [turnOf("turn-2", 2, [claudeEdit("e2", 1, "b.ts", "a", "b")])];
  const slots = [
    { id: "slot-1", kind: "timeline", role: "subagent", title: "Sub", status: "completed", parent_turn_id: "turn-2", updated_at: "2026-12-17T10:00:00Z" },
    { id: "slot-nested", kind: "timeline", role: "subagent", title: "Nested", status: "completed", updated_at: "2026-12-17T10:00:00Z", ext: { "claude/parent_slot_id": "slot-1" } },
    { id: "slot-old", kind: "timeline", role: "subagent", title: "Old", status: "completed", parent_turn_id: "turn-1", updated_at: "2026-12-17T09:00:00Z" },
    { id: "slot-doc", kind: "document", role: "plan", title: "Plan", status: "ready", updated_at: "2026-12-17T10:00:00Z" },
  ];
  const slotSnap = (turns: Turn[]): SlotSnapshot =>
    ({ kind: "timeline", slot: slots[0], epoch: "e1", turns, has_more: false }) as unknown as SlotSnapshot;
  const source: ChangesTimelineSource = {
    getSnapshot: async () => snapshotOf(main, slots, false),
    getTimeline: async () => ({ epoch: "e1", turns: [], has_more: false }),
    getSlot: async (params) => {
      if (params.slot_id === "slot-1") return slotSnap([turnOf("main", 1, [claudeEdit("s1", 1, "child.ts", "a", "b")])]);
      if (params.slot_id === "slot-nested") return slotSnap([turnOf("main", 1, [claudeEdit("s2", 1, "nested.ts", "a", "b")])]);
      throw new Error(`unexpected slot ${params.slot_id}`);
    },
  };
  const collected = await collectSessionChangeRows(source, "child-1", { maxRows: 501, deadlineAt: Date.now() + 5000 });
  assert.equal(collected.truncated, false);
  const childRows = collected.rows.filter((row) => row.isChild);
  assert.deepEqual(
    childRows.map((row) => [row.turnId, row.isChild, row.changes[0]!.path]),
    [
      ["turn-2", true, "child.ts"],
      ["turn-2", true, "nested.ts"],
    ],
  );
  assert.equal(collected.rows.filter((row) => !row.isChild).length, 1);
  const summary = turnSummaries(collected.rows, "/work", false);
  assert.deepEqual(summary.turns.map((turn) => [turn.id, turn.fileCount]), [["turn-2", 3]]);
});

test("collectSessionChangeRows interleaves slot rows after their turn and counts them in the window", async () => {
  const turns = [
    turnOf("turn-1", 1, [claudeEdit("e1", 1, "a.ts", "a", "b")]),
    turnOf("turn-2", 2, [claudeEdit("e2", 1, "b.ts", "a", "b")]),
  ];
  const slots = [
    { id: "slot-1", kind: "timeline", role: "subagent", title: "Sub", status: "completed", parent_turn_id: "turn-1", updated_at: "2026-12-17T10:00:00Z" },
  ];
  const slotSnap = {
    kind: "timeline",
    slot: slots[0],
    epoch: "e1",
    turns: [turnOf("main", 1, [claudeEdit("s1", 1, "child.ts", "a", "b")])],
    has_more: false,
  } as unknown as SlotSnapshot;
  const source: ChangesTimelineSource = {
    getSnapshot: async () => snapshotOf(turns, slots, false),
    getTimeline: async () => ({ epoch: "e1", turns: [], has_more: false }),
    getSlot: async () => slotSnap,
  };
  const collected = await collectSessionChangeRows(source, "child-1", { maxRows: 501, deadlineAt: Date.now() + 5000 });
  assert.deepEqual(
    collected.rows.map((row) => [row.turnId, row.isChild, row.changes[0]!.path]),
    [
      ["turn-1", false, "a.ts"],
      ["turn-1", true, "child.ts"],
      ["turn-2", false, "b.ts"],
    ],
  );
  const windowed = await collectSessionChangeRows(source, "child-1", { maxRows: 2, deadlineAt: Date.now() + 5000 });
  assert.equal(windowed.truncated, true);
  assert.deepEqual(windowed.rows.map((row) => row.changes[0]!.path), ["child.ts", "b.ts"]);
});

// ── cumulative diff ───────────────────────────────────────────────────────────────────────────────────────────

test("cumulativeChanges reconstructs the pre-session text by undoing the edit chain", async (t) => {
  const dir = tempDir(t, "afield-cumulative-");
  writeFileSync(path.join(dir, "note.md"), "one\nTWO\nthree\nfour\n");
  const result = await cumulativeChanges(dir, [
    {
      path: path.join(dir, "note.md"),
      steps: [
        { action: "edit", old: "two", new: "TWO", replaceAll: false },
        { action: "edit", old: "three\n", new: "three\nfour\n", replaceAll: false },
      ],
    },
  ]);
  assert.equal(result.files.length, 1);
  const file = result.files[0]!;
  assert.equal(file.status, "modified");
  assert.equal(file.added, 2);
  assert.equal(file.removed, 1);
  assert.match(file.patch, /^diff --git a\/.*note\.md b\/.*note\.md\n--- a\//u);
  assert.match(file.patch, /\n-two\n\+TWO\n/u);
  assert.match(file.patch, /\n\+four/u);

  writeFileSync(path.join(dir, "fresh.md"), "hello\nworld\n");
  const created = await cumulativeChanges(dir, [
    { path: path.join(dir, "fresh.md"), steps: [{ action: "create" }] },
  ]);
  assert.equal(created.files.length, 1);
  assert.equal(created.files[0]!.status, "added");
  assert.equal(created.files[0]!.added, 2);
  assert.match(created.files[0]!.patch, /new file mode 100644\n--- \/dev\/null\n\+\+\+ b\//u);
});

test("cumulativeChanges refuses chains it cannot replay exactly", async (t) => {
  const dir = tempDir(t, "afield-cumulative-skip-");
  writeFileSync(path.join(dir, "a.md"), "same same\n");
  writeFileSync(path.join(dir, "b.md"), "changed outside\n");
  writeFileSync(path.join(dir, "c.bin"), Buffer.from([0x00, 0x01, 0x02]));
  const outside = tempDir(t, "afield-cumulative-out-");
  writeFileSync(path.join(outside, "escape.md"), "x\n");
  const result = await cumulativeChanges(dir, [
    // replace_all cannot know which occurrences existed before.
    { path: path.join(dir, "a.md"), steps: [{ action: "edit", old: "same", new: "same same", replaceAll: true }] },
    // The current file no longer contains the edit's new text.
    { path: path.join(dir, "b.md"), steps: [{ action: "edit", old: "x", new: "never there", replaceAll: false }] },
    // A duplicate new snippet is ambiguous.
    { path: path.join(dir, "a.md"), steps: [{ action: "edit", old: "x", new: "same", replaceAll: false }] },
    // Binary.
    { path: path.join(dir, "c.bin"), steps: [{ action: "create" }] },
    // Outside the session root.
    { path: path.join(outside, "escape.md"), steps: [{ action: "create" }] },
    // Missing file.
    { path: path.join(dir, "missing.md"), steps: [{ action: "create" }] },
  ]);
  assert.deepEqual(result.files, []);
});

// ── outside-repo classification and merge through getChanges ──────────────────────────────────────────────────

function makeRepo(t: test.TestContext, prefix: string): { base: string; repo: string; initial: string } {
  const base = tempDir(t, prefix);
  const repo = path.join(base, "repo");
  mkdirSync(repo);
  git(repo, ["init", "-b", "main"]);
  writeFileSync(path.join(repo, ".gitignore"), "secret.env\n");
  writeFileSync(path.join(repo, "keep.txt"), "a\nb\nc\n");
  git(repo, ["add", "."]);
  git(repo, ["commit", "-m", "initial"]);
  const initial = git(repo, ["rev-parse", "HEAD"]);
  git(repo, ["update-ref", "refs/remotes/origin/main", initial]);
  return { base, repo, initial };
}

test("a repository page merges outside files, ignored files and reconstructs them cumulatively", async (t) => {
  const { base, repo } = makeRepo(t, "afield-changes-outside-");
  const notes = path.join(base, "notes");
  mkdirSync(notes);
  const notePath = path.join(notes, "todo.md");
  const secretPath = path.join(repo, "secret.env");
  const keepPath = path.join(repo, "keep.txt");
  // Final on-disk state = the original text with the session's edits applied.
  writeFileSync(notePath, "one\nTWO\nthree\n");
  writeFileSync(secretPath, "KEY=1\n");
  writeFileSync(keepPath, "a\nB\nc\n");
  const rows = rowsFromTurns([
    turnOf("turn-1", 1, [
      claudeEdit("e1", 1, keepPath, "b", "B"),
      claudeEdit("e2", 2, notePath, "two", "TWO"),
      claudeEdit("e3", 3, secretPath, "KEY=0", "KEY=1"),
    ]),
  ]);
  const host = changesHost(repo, rows);
  const page = await getChanges({ session_id: "claude:child-1", scope: "branch" }, host);
  assert.equal(page.is_git, true);
  assert.equal(page.root, repo);
  const paths = page.files.map((file) => file.path);
  assert.equal(paths[0], "keep.txt", "git files stay first");
  const note = page.files.find((file) => file.path === notePath);
  assert.ok(note, `outside note missing from ${JSON.stringify(paths)}`);
  assert.equal(note.outside_repo, true);
  // A file literally outside the session cwd is not replayed (the
  // reconstruction reads only inside the cwd): it keeps the per-edit patches.
  assert.equal(note.source, "turn");
  assert.equal(note.ignored, undefined);
  assert.equal(note.added, 1);
  assert.equal(note.removed, 1);
  const secret = page.files.find((file) => file.path === secretPath);
  assert.ok(secret, `ignored file missing from ${JSON.stringify(paths)}`);
  assert.equal(secret.outside_repo, true);
  assert.equal(secret.ignored, true);
  assert.equal(secret.source, "cumulative");
  assert.equal(secret.added, 1);
  assert.equal(secret.removed, 1);
  assert.equal(page.file_count, page.files.length);
  assert.equal(page.outside_incomplete, undefined);
});

test("a commit view never carries outside files", async (t) => {
  const { repo, initial } = makeRepo(t, "afield-changes-commit-");
  const notes = path.join(path.dirname(repo), "notes");
  mkdirSync(notes, { recursive: true });
  const notePath = path.join(notes, "todo.md");
  writeFileSync(notePath, "one\nTWO\n");
  const rows = rowsFromTurns([turnOf("turn-1", 1, [claudeEdit("e2", 1, notePath, "two", "TWO")])]);
  const host = changesHost(repo, rows);
  writeFileSync(path.join(repo, "keep.txt"), "a\nb\nc\nd\n");
  git(repo, ["add", "keep.txt"]);
  git(repo, ["commit", "-m", "second"]);
  const second = git(repo, ["rev-parse", "HEAD"]);
  const page = await getChanges({ session_id: "claude:child-1", scope: "commit", commit: second }, host);
  assert.equal(page.scope, "commit");
  assert.equal(page.commit, second);
  assert.deepEqual(page.files.map((file) => file.path), ["keep.txt"]);
  assert.equal(page.files.some((file) => file.outside_repo === true), false);
  void initial;
});

test("a non-git workspace reconstructs the page from the session's own edits", async (t) => {
  const dir = tempDir(t, "afield-changes-nogit-");
  const notePath = path.join(dir, "note.md");
  writeFileSync(notePath, "one\nTWO\nthree\n");
  const rows = rowsFromTurns([turnOf("turn-1", 1, [claudeEdit("e1", 1, notePath, "two", "TWO")])]);
  const host = changesHost(dir, rows);
  const page = await getChanges({ session_id: "claude:child-1", scope: "branch" }, host);
  assert.equal(page.is_git, true);
  assert.equal(page.source, "cumulative");
  assert.equal(page.base, "turn");
  assert.equal(page.root, dir);
  assert.equal(page.files.length, 1);
  assert.equal(page.files[0]!.added, 1);
  assert.equal(page.files[0]!.removed, 1);
  assert.equal(page.files[0]!.source, undefined, "the page's source is payload-level on the non-git merge");
});

test("a git page whose timeline read fails is still returned", async (t) => {
  const { repo } = makeRepo(t, "afield-changes-timeline-fail-");
  writeFileSync(path.join(repo, "keep.txt"), "a\nb\nc\nd\n");
  const host = changesHost(repo, new Error("timeline unavailable"));
  const page = await getChanges({ session_id: "claude:child-1", scope: "branch" }, host);
  assert.equal(page.is_git, true);
  assert.deepEqual(page.files.map((file) => file.path), ["keep.txt"]);
});

test("classifyOutsidePaths separates repository, ignored and outside files", async (t) => {
  const { base, repo } = makeRepo(t, "afield-classify-");
  const notes = path.join(base, "notes");
  mkdirSync(notes);
  const notePath = path.join(notes, "todo.md");
  const secretPath = path.join(repo, "secret.env");
  const untrackedPath = path.join(repo, "fresh.txt");
  writeFileSync(notePath, "x\n");
  writeFileSync(secretPath, "KEY=1\n");
  writeFileSync(untrackedPath, "new\n");
  writeFileSync(path.join(repo, "keep.txt"), "changed\n");
  const reply = await classifyOutsidePaths(repo, repo, [
    notePath,
    secretPath,
    untrackedPath,
    path.join(repo, "keep.txt"),
  ]);
  assert.ok(reply);
  assert.deepEqual(reply.outside, [notePath, secretPath]);
  assert.deepEqual(reply.ignored, [secretPath]);
  assert.deepEqual(reply.aliases, {});
  assert.equal(reply.incomplete, false);
});

test("withOutsideRepoFiles flags incompleteness instead of touching the git page's truncated flag", async (t) => {
  const base = tempDir(t, "afield-merge-flags-");
  const cwd = path.join(base, "cwd");
  mkdirSync(cwd);
  const note = path.join(cwd, "note.md");
  writeFileSync(note, "one\nTWO\n");
  const rows = rowsFromTurns([turnOf("turn-1", 1, [claudeEdit("e1", 1, note, "two", "TWO")])]);
  const result = {
    is_git: true,
    root: cwd,
    base: "abc",
    head: null,
    files: [],
    file_count: 0,
    truncated: true,
    outside_incomplete: undefined as boolean | undefined,
    outside_windowed: undefined as boolean | undefined,
  };
  const merged = await withOutsideRepoFiles({
    cwd,
    result,
    reply: { outside: [note], aliases: {}, ignored: [], incomplete: false },
    candidates: [note],
    candidatesIncomplete: true,
    rows,
    rowsTruncated: true,
  });
  assert.equal(merged.truncated, true);
  assert.equal(merged.files.length, 0, "a truncated git page never gets appended files");
  assert.equal(merged.outside_incomplete, true);
});

// ── scope=turn / scopes through the service ───────────────────────────────────────────────────────────────────

test("getChanges scope=turn serves the newest turn by default and the named turn by id", async (t) => {
  const dir = tempDir(t, "afield-changes-turn-");
  const rows = rowsFromTurns([
    turnOf("turn-1", 1, [claudeEdit("e1", 1, "first.md", "one", "ONE")]),
    turnOf("turn-2", 2, [
      claudeEdit("e2", 1, "a.md", "x", "y"),
      claudeEdit("e3", 2, "sub/b.md", "p", "q"),
    ]),
  ]);
  const host = changesHost(dir, rows);
  const latest = await getChanges({ session_id: "claude:child-1", scope: "turn" }, host);
  assert.equal(latest.scope, "turn");
  assert.equal(latest.turn, "turn-2");
  assert.equal(latest.base, "turn");
  assert.equal(latest.is_git, true);
  assert.deepEqual(latest.files.map((file) => file.path), ["a.md", "sub/b.md"]);
  assert.deepEqual(latest.files.map((file) => file.source), ["turn", "turn"]);

  const older = await getChanges({ session_id: "claude:child-1", scope: "turn", turn: "turn-1" }, host);
  assert.equal(older.turn, "turn-1");
  assert.deepEqual(older.files.map((file) => file.path), ["first.md"]);

  await expectCode(() => getChanges({ session_id: "claude:child-1", scope: "turn", turn: "nope" }, host), "not_found");
  await expectCode(() => getChanges({ root: dir, scope: "turn" }, host), "invalid_argument");
  await expectCode(
    () => getChanges({ session_id: "claude:child-1", scope: "turn", base: "HEAD" }, host),
    "invalid_argument",
  );
  await expectCode(() => getChanges({ session_id: "claude:child-1", scope: "branch", turn: "turn-1" }, host), "invalid_argument");
});

test("getChanges scope=turn reports an unreadable timeline instead of an empty turn", async () => {
  const host = changesHost("/work", new Error("boom"));
  await expectCode(() => getChanges({ session_id: "claude:child-1", scope: "turn" }, host), "git_unavailable");
});

test("getChanges scope=turn on a session with no file changes is an empty page", async (t) => {
  const dir = tempDir(t, "afield-changes-empty-");
  const host = changesHost(dir, []);
  const page = await getChanges({ session_id: "claude:child-1", scope: "turn" }, host);
  assert.equal(page.turn, null);
  assert.deepEqual(page.files, []);
  assert.equal(page.file_count, 0);
  assert.equal(page.truncated, false);
});

test("getChangeScopes carries the turn scope turns for every answer", async (t) => {
  const { repo } = makeRepo(t, "afield-scopes-turn-");
  const rows = rowsFromTurns([
    turnOf("turn-1", 1, [claudeEdit("e1", 1, "a.ts", "a", "b")]),
    turnOf("turn-2", 2, [
      claudeEdit("e2", 1, "a.ts", "c", "d"),
      claudeEdit("e3", 2, "b.ts", "e", "f"),
    ]),
  ]);
  const host = changesHost(repo, rows);
  const scopes = await getChangeScopes({ session_id: "claude:child-1" }, host);
  assert.equal(scopes.supported, true);
  assert.equal(scopes.is_git, true);
  assert.equal(scopes.turn_scope, true);
  assert.equal(scopes.turns_truncated, false);
  assert.deepEqual(
    scopes.turns.map((turn) => [turn.id, turn.file_count, turn.partial]),
    [
      ["turn-2", 2, false],
      ["turn-1", 1, false],
    ],
  );
  assert.equal(scopes.turns[0]!.started_at, "2026-12-17T10:00:00.000Z");
  assert.equal(scopes.turns[0]!.ended_at, "2026-12-17T10:01:00.000Z");
});

test("getChangeScopes still answers when the timeline read fails", async (t) => {
  const { repo } = makeRepo(t, "afield-scopes-fail-");
  const host = changesHost(repo, new Error("timeline unavailable"));
  const scopes = await getChangeScopes({ session_id: "claude:child-1" }, host);
  assert.equal(scopes.is_git, true);
  assert.equal(scopes.turn_scope, true);
  assert.deepEqual(scopes.turns, []);
  assert.equal(scopes.turns_truncated, false);
});
