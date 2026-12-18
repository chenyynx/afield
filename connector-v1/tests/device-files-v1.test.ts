import assert from "node:assert/strict";
import {
  existsSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  symlinkSync,
  truncateSync,
  writeFileSync,
} from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import {
  DeviceOpsError,
  extractWikiLinkTargets,
  fsDelete,
  fsMkdir,
  fsMove,
  fsTrash,
  fsUpload,
  fsWalk,
  fsWrite,
  MAX_FS_UPLOAD_BYTES,
  MAX_FS_UPLOAD_CHUNK_BYTES,
  MAX_WIKI_LINK_BYTES,
  toDeviceMeshCallError,
  TRASH_MANIFEST_NAME,
  UPLOAD_SIDECAR_PREFIX,
} from "../src/runtime/device/device-ops.js";

function tempDir(t: test.TestContext): string {
  const dir = mkdtempSync(path.join(os.tmpdir(), "afield-files-v1-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

test("fsWrite ifMatch enforces create-only and sha256 concurrency", async (t) => {
  const dir = tempDir(t);
  const file = path.join(dir, "note.md");

  const created = await fsWrite(file, "v1\n", "utf8", { ifMatch: "" });
  assert.equal(created.size_bytes, 3);
  await assert.rejects(
    () => fsWrite(file, "v2\n", "utf8", { ifMatch: "" }),
    (err: unknown) => err instanceof DeviceOpsError && err.code === "stale",
  );

  const updated = await fsWrite(file, "v2\n", "utf8", { ifMatch: created.sha256 });
  assert.notEqual(updated.sha256, created.sha256);
  await assert.rejects(
    () => fsWrite(file, "v3\n", "utf8", { ifMatch: created.sha256 }),
    (err: unknown) =>
      err instanceof DeviceOpsError &&
      err.code === "stale" &&
      err.message.includes("file changed on disk"),
  );
  await assert.rejects(
    () => fsWrite(path.join(dir, "missing.md"), "x", "utf8", { ifMatch: created.sha256 }),
    (err: unknown) =>
      err instanceof DeviceOpsError &&
      err.code === "stale" &&
      err.message.includes("file disappeared"),
  );
  await assert.rejects(
    () => fsWrite(file, "x", "utf8", { ifMatch: "not-a-sha" }),
    (err: unknown) => err instanceof DeviceOpsError && err.code === "invalid_argument",
  );
  assert.equal(readFileSync(file, "utf8"), "v2\n");
});

test("fsMkdir is recursive and rejects an existing file path", async (t) => {
  const dir = tempDir(t);
  const nested = path.join(dir, "a", "b", "c");
  const first = await fsMkdir(nested);
  assert.equal(first.path, nested);
  assert.equal((await fsMkdir(nested)).path, nested);

  const file = path.join(dir, "occupied");
  await fsWrite(file, "x");
  await assert.rejects(
    () => fsMkdir(file),
    (err: unknown) => err instanceof DeviceOpsError && err.code === "already_exists",
  );
});

test("fsMove renames and refuses an existing destination or moving into itself", async (t) => {
  const dir = tempDir(t);
  const source = path.join(dir, "from.txt");
  const destination = path.join(dir, "to.txt");
  await fsWrite(source, "hello");

  const moved = await fsMove(source, destination);
  assert.equal(moved.path, destination);
  assert.equal(moved.previous_path, source);
  assert.equal(existsSync(source), false);
  assert.equal(readFileSync(destination, "utf8"), "hello");

  const other = path.join(dir, "other.txt");
  await fsWrite(other, "other");
  await assert.rejects(
    () => fsMove(other, destination),
    (err: unknown) =>
      err instanceof DeviceOpsError &&
      err.code === "already_exists" &&
      err.message.includes("already exists"),
  );

  const folder = path.join(dir, "folder");
  await fsMkdir(folder);
  await assert.rejects(
    () => fsMove(folder, path.join(folder, "inner")),
    (err: unknown) => err instanceof DeviceOpsError && err.code === "invalid_argument",
  );
});

test("fsUpload appends sequential base64 chunks to sidecars only and enforces the 100 MiB cap", async (t) => {
  const dir = tempDir(t);
  const sidecar = path.join(dir, `${UPLOAD_SIDECAR_PREFIX}upload.bin`);
  const first = Buffer.from("Hello ");
  const second = Buffer.from("world!");
  const third = Buffer.from([0x00, 0xff, 0x10]);

  const chunk1 = await fsUpload(sidecar, 0, first.toString("base64"), false);
  assert.equal(chunk1.size_bytes, first.length);
  assert.equal(chunk1.done, false);

  await assert.rejects(
    () => fsUpload(sidecar, first.length + 1, second.toString("base64"), true),
    (err: unknown) => err instanceof DeviceOpsError && err.code === "invalid_argument",
  );

  const chunk2 = await fsUpload(sidecar, first.length, second.toString("base64"), false);
  assert.equal(chunk2.size_bytes, first.length + second.length);
  const chunk3 = await fsUpload(
    sidecar,
    first.length + second.length,
    third.toString("base64"),
    true,
  );
  assert.equal(chunk3.done, true);
  assert.deepEqual(readFileSync(sidecar), Buffer.concat([first, second, third]));

  await assert.rejects(
    () => fsUpload(sidecar, 0, first.toString("base64"), false),
    (err: unknown) => err instanceof DeviceOpsError && err.code === "already_exists",
  );
  const restarted = await fsUpload(sidecar, 0, first.toString("base64"), true, true);
  assert.equal(restarted.size_bytes, first.length);
  assert.equal(readFileSync(sidecar, "utf8"), "Hello ");

  // offset > 0 is refused on a regular file: only hidden upload sidecars may grow.
  const note = path.join(dir, "note.md");
  await fsWrite(note, "hello");
  await assert.rejects(
    () => fsUpload(note, 5, "IQ==", true),
    (err: unknown) =>
      err instanceof DeviceOpsError &&
      err.code === "invalid_argument" &&
      err.message.includes("upload sidecars"),
  );
  assert.equal(readFileSync(note, "utf8"), "hello");
  await assert.rejects(
    () => fsUpload(path.join(dir, `${UPLOAD_SIDECAR_PREFIX}missing.bin`), 2, "IQ==", true),
    (err: unknown) =>
      err instanceof DeviceOpsError &&
      err.code === "invalid_argument" &&
      err.message.includes("does not match an existing upload"),
  );
  await assert.rejects(
    () => fsUpload(path.join(dir, "missing", "a.bin"), 0, "IQ==", true),
    (err: unknown) => err instanceof DeviceOpsError && err.code === "not_found",
  );

  await assert.rejects(
    () =>
      fsUpload(
        path.join(dir, `${UPLOAD_SIDECAR_PREFIX}too-big.bin`),
        0,
        Buffer.alloc(MAX_FS_UPLOAD_CHUNK_BYTES + 1).toString("base64"),
        true,
      ),
    (err: unknown) => err instanceof DeviceOpsError && err.code === "file_too_large",
  );

  // Growing a sidecar past 100 MiB removes the partial upload so it never lingers.
  const growing = path.join(dir, `${UPLOAD_SIDECAR_PREFIX}grow.bin`);
  writeFileSync(growing, "");
  truncateSync(growing, MAX_FS_UPLOAD_BYTES);
  await assert.rejects(
    () => fsUpload(growing, MAX_FS_UPLOAD_BYTES, "IQ==", true),
    (err: unknown) =>
      err instanceof DeviceOpsError &&
      err.code === "file_too_large" &&
      err.message.includes("100"),
  );
  assert.equal(existsSync(growing), false);
});

test("fsTrash moves into a timestamped batch with a manifest and fsDelete stays inside .trash", async (t) => {
  const root = tempDir(t);
  const note = path.join(root, "folder", "note.md");
  const sidecar = path.join(root, "folder", "upload.tmp");
  await fsMkdir(path.join(root, "folder"));
  await fsWrite(note, "# Note\n");
  await fsWrite(sidecar, "partial");

  const trashed = await fsTrash(root, note);
  assert.equal(trashed.previous_path, note);
  assert.equal(trashed.relative_path, "folder/note.md");
  assert.match(trashed.batch, /^\d{8}-\d{6}(-\d+)?$/);
  assert.equal(trashed.path, path.join(root, ".trash", trashed.batch, "folder", "note.md"));
  assert.equal(existsSync(note), false);
  assert.equal(readFileSync(trashed.path, "utf8"), "# Note\n");

  const manifestPath = path.join(root, ".trash", trashed.batch, TRASH_MANIFEST_NAME);
  const manifest = JSON.parse(readFileSync(manifestPath, "utf8")) as {
    version: number;
    roots: string[];
  };
  assert.deepEqual(manifest, { version: 1, roots: ["folder/note.md"] });

  const second = await fsTrash(root, sidecar);
  assert.notEqual(second.batch, trashed.batch);
  assert.equal(second.relative_path, "folder/upload.tmp");

  await assert.rejects(
    () => fsTrash(root, path.join(os.tmpdir(), "outside-afield.txt")),
    (err: unknown) => err instanceof DeviceOpsError && err.code === "invalid_argument",
  );
  await assert.rejects(
    () => fsTrash(root, path.join(root, ".trash")),
    (err: unknown) => err instanceof DeviceOpsError && err.code === "invalid_argument",
  );

  await assert.rejects(
    () => fsDelete(path.join(root, "folder", "note.md")),
    (err: unknown) => err instanceof DeviceOpsError && err.code === "invalid_argument",
  );
  await assert.rejects(
    () => fsDelete(path.join(root, ".trash")),
    (err: unknown) => err instanceof DeviceOpsError && err.code === "invalid_argument",
  );

  const deleted = await fsDelete(trashed.path);
  assert.equal(deleted.deleted, true);
  assert.equal(existsSync(trashed.path), false);
});

test("fsWalk filters, bounds, lists directories and extracts wiki links", async (t) => {
  const root = tempDir(t);
  await fsMkdir(path.join(root, "notes"));
  await fsWrite(path.join(root, "notes", "a.md"), "# A\n[[B]] [[c.md|alias]] [[other|dup]] [[B]]\n`[[ignored]]`\n```\n[[fenced]]\n```\n");
  await fsWrite(path.join(root, "notes", "b.md"), "no links");
  await fsWrite(path.join(root, "notes", "image.png"), "binary-ish");
  await fsWrite(path.join(root, ".hidden.md"), "hidden");
  await fsMkdir(path.join(root, "empty"));

  const defaultWalk = await fsWalk(root, { extensions: ["md"], includeLinks: true });
  assert.equal(defaultWalk.path, root);
  assert.deepEqual(defaultWalk.files.map((file) => file.relative_path), ["notes/a.md", "notes/b.md"]);
  assert.equal(defaultWalk.dirs, undefined);
  const noteA = defaultWalk.files[0]!;
  assert.equal(noteA.name, "a.md");
  assert.equal(noteA.size_bytes, readFileSync(path.join(root, "notes", "a.md")).length);
  assert.ok(noteA.modified_ms > 0);
  assert.deepEqual(noteA.links, ["B", "c.md", "other"]);
  assert.equal(defaultWalk.truncated, false);

  const withDirs = await fsWalk(root, { includeDirs: true });
  assert.deepEqual(
    withDirs.dirs?.map((dir) => dir.relative_path).sort(),
    ["empty", "notes"],
  );
  assert.equal(withDirs.files.some((file) => file.name === ".hidden.md"), false);

  const hidden = await fsWalk(root, { skipHidden: false, extensions: ["md"] });
  assert.equal(hidden.files.some((file) => file.name === ".hidden.md"), true);

  const capped = await fsWalk(root, { maxFiles: 1 });
  assert.equal(capped.files.length, 1);
  assert.equal(capped.truncated, true);
});

test("device-ops maps stale and already_exists to MeshCall errors with reasons", () => {
  const stale = toDeviceMeshCallError(new DeviceOpsError("stale", "file changed on disk"));
  assert.equal(stale.code, "failed_precondition");
  assert.equal(stale.reason, "stale");
  assert.equal(stale.retryable, false);

  const exists = toDeviceMeshCallError(new DeviceOpsError("already_exists", "already exists: x"));
  assert.equal(exists.code, "already_exists");
  assert.equal(exists.reason, "already_exists");
  assert.equal(exists.retryable, false);
});

test("extractWikiLinkTargets ignores code spans and fences and dedupes normalized targets", () => {
  const text = [
    "[[A]] [[./a.md#h|alias]] [[b]]",
    "`[[inline]]`",
    "``[[double `tick`]]``",
    "```",
    "[[fence]]",
    "```",
    "![[embed.png]]",
    "[[  C  ]]",
  ].join("\n");
  assert.deepEqual(extractWikiLinkTargets(text), ["A", "b", "embed.png", "C"]);
});

test("fsWrite refuses a missing parent and never writes through a symlink", async (t) => {
  const dir = tempDir(t);
  await assert.rejects(
    () => fsWrite(path.join(dir, "missing", "note.md"), "x"),
    (err: unknown) =>
      err instanceof DeviceOpsError &&
      err.code === "not_found" &&
      err.message.includes("no such file or directory"),
  );
  const target = path.join(dir, "real.md");
  await fsWrite(target, "keep");
  const link = path.join(dir, "link.md");
  symlinkSync(target, link);
  await assert.rejects(
    () => fsWrite(link, "overwrite", "utf8", { ifMatch: "" }),
    (err: unknown) => err instanceof DeviceOpsError && err.code === "not_a_regular_file",
  );
  assert.equal(readFileSync(target, "utf8"), "keep");
});

test("fsMove refuses the .trash directory and destinations inside .trash, but allows restore", async (t) => {
  const root = tempDir(t);
  const note = path.join(root, "note.md");
  await fsWrite(note, "x");
  await assert.rejects(
    () => fsMove(note, path.join(root, ".trash", "note.md")),
    (err: unknown) =>
      err instanceof DeviceOpsError &&
      err.code === "invalid_argument" &&
      err.message.includes(".trash"),
  );
  const trashed = await fsTrash(root, note);
  const restoreTarget = path.join(root, "restored.md");
  const restored = await fsMove(trashed.path, restoreTarget);
  assert.equal(restored.path, restoreTarget);
  assert.equal(readFileSync(restoreTarget, "utf8"), "x");

  const trashRoot = path.join(root, ".trash");
  await fsMkdir(trashRoot);
  await assert.rejects(
    () => fsMove(trashRoot, path.join(root, "moved-trash")),
    (err: unknown) =>
      err instanceof DeviceOpsError &&
      err.code === "invalid_argument" &&
      err.message.includes(".trash directory"),
  );
});

test("fsTrash rejects the reserved manifest name and fsDelete refuses symlinks escaping .trash", async (t) => {
  const root = tempDir(t);
  const manifest = path.join(root, TRASH_MANIFEST_NAME);
  await fsWrite(manifest, "{}");
  await assert.rejects(
    () => fsTrash(root, manifest),
    (err: unknown) =>
      err instanceof DeviceOpsError &&
      err.code === "invalid_argument" &&
      err.message.includes("reserved"),
  );

  const outside = path.join(root, "outside");
  await fsMkdir(outside);
  await fsWrite(path.join(outside, "keep.txt"), "keep");
  const batch = path.join(root, ".trash", "20260101-000000");
  await fsMkdir(batch);
  const escape = path.join(batch, "escape");
  symlinkSync(outside, escape);
  await assert.rejects(
    () => fsDelete(escape),
    (err: unknown) =>
      err instanceof DeviceOpsError &&
      err.code === "invalid_argument" &&
      err.message.includes(".trash"),
  );
  assert.equal(readFileSync(path.join(outside, "keep.txt"), "utf8"), "keep");

  // Purging a trashed directory removes a symlink child without following it.
  const notes = path.join(root, "notes");
  await fsMkdir(notes);
  await fsWrite(path.join(notes, "a.md"), "a");
  symlinkSync(outside, path.join(notes, "link"));
  const trashed = await fsTrash(root, notes);
  await fsDelete(trashed.path);
  assert.equal(existsSync(trashed.path), false);
  assert.equal(readFileSync(path.join(outside, "keep.txt"), "utf8"), "keep");
});

test("fsWalk skips node_modules and symlinks, reads links in DFS order and caps legacy notes", async (t) => {
  const root = tempDir(t);
  await fsMkdir(path.join(root, "notes", "deep"));
  await fsMkdir(path.join(root, "node_modules"));
  await fsMkdir(path.join(root, ".obsidian"));
  await fsMkdir(path.join(root, "empty"));
  await fsWrite(path.join(root, "notes", "A.md"), "[[B]]\n");
  await fsWrite(path.join(root, "node_modules", "dep.md"), "x");
  await fsWrite(path.join(root, ".obsidian", "config.md"), "x");
  writeFileSync(path.join(root, "notes", "Giant.md"), Buffer.alloc(MAX_WIKI_LINK_BYTES + 1, 0x61));
  const outside = tempDir(t);
  await fsWrite(path.join(outside, "O.md"), "[[Out]]");
  symlinkSync(path.join(outside, "O.md"), path.join(root, "linked.md"));
  symlinkSync(outside, path.join(root, "linked-dir"));

  const walked = await fsWalk(root, { includeLinks: true, includeDirs: true });
  const names = walked.files.map((file) => file.relative_path);
  assert.deepEqual(names, ["notes/A.md", "notes/Giant.md"]);
  assert.deepEqual(walked.files[0]?.links, ["B"]);
  assert.equal("links" in walked.files[1]!, false);
  assert.deepEqual(
    walked.dirs?.map((dir) => dir.relative_path),
    ["empty", "notes", "notes/deep"],
  );
  assert.equal(names.includes("linked.md"), false);
  assert.equal(walked.dirs?.some((dir) => dir.relative_path === "linked-dir"), false);

  const cappedRoot = tempDir(t);
  await fsMkdir(path.join(cappedRoot, "a"));
  await fsMkdir(path.join(cappedRoot, "b"));
  await fsWrite(path.join(cappedRoot, "a", "one.md"), "x");
  await fsWrite(path.join(cappedRoot, "b", "two.md"), "x");
  const capped = await fsWalk(cappedRoot, { includeDirs: true, maxFiles: 1 });
  assert.equal(capped.truncated, true);
  assert.deepEqual(capped.files.map((file) => file.relative_path), ["a/one.md"]);
  assert.deepEqual(capped.dirs?.map((dir) => dir.relative_path), ["a"]);
});

test("extractWikiLinkTargets matches iOS grapheme and Swift-whitespace semantics", () => {
  assert.deepEqual(extractWikiLinkTargets("\x0c```\n[[A]]\n```\n[[B]]\n"), ["A"]);
  assert.deepEqual(extractWikiLinkTargets("[[́X]]"), []);
  assert.deepEqual(extractWikiLinkTargets("`́x` [[A]]"), []);
  assert.deepEqual(
    extractWikiLinkTargets(
      [
        "[[Beta|shown alias]]",
        "[[Gamma#Heading]]",
        "[[alpha.md]]",
        "[[./Alpha.md]]",
        "[[Base\\Path\\Note.md]]",
        "[[#only-heading]]",
        "[[]]",
        "[[ |alias-only]]",
        "inline `[[CodeSpan]]` text",
        "``x `[[InnerTick]]` y`` [[AfterSpan]]",
      ].join("\n"),
    ),
    ["Beta", "Gamma", "alpha.md", "Base\\Path\\Note.md", "AfterSpan"],
  );
});
