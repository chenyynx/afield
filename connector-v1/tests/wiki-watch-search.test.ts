import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, rmSync, statSync, utimesSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import { LocalRouter, Mesh, MeshCallError, type RpcContext } from "meshcall";

import type { CallerIdentity } from "../src/common/caller.js";
import { DeviceOpsError } from "../src/runtime/device/device-ops.js";
import { WikiWatchSession, type WikiWatchEvent } from "../src/runtime/device/wiki-watch.js";
import {
  resetWikiSearchIndexes,
  searchWikiNotes,
  wikiIndexPath,
  type WikiSearchResponse,
} from "../src/runtime/device/wiki-search.js";
import { DeviceService } from "../src/services/device-service.js";
import { StateDb } from "../src/storage/state-db.js";

function makeTempDir(t: test.TestContext, prefix = "afield-wiki-"): string {
  const dir = mkdtempSync(path.join(os.tmpdir(), prefix));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function delay(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function waitFor(predicate: () => boolean, label: string, timeoutMs = 3_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (predicate()) return;
    await delay(15);
  }
  assert.fail(`timed out waiting for ${label}`);
}

function writeNote(filePath: string, content: string): void {
  mkdirSync(path.dirname(filePath), { recursive: true });
  writeFileSync(filePath, content);
}

test("searchWikiNotes indexes only visible markdown notes inside the data dir", (t) => {
  const root = makeTempDir(t, "afield-wiki-root-");
  const dataDir = makeTempDir(t, "afield-wiki-data-");
  t.after(() => resetWikiSearchIndexes());
  writeNote(path.join(root, "notes", "Alpha.md"), "# Alpha\nhello world 知识管理 foo\n");
  writeNote(path.join(root, "notes", "Beta.md"), "# Beta\nworld hello 知识管理 bar\n");
  writeNote(path.join(root, "notes", "deep", "Gamma.md"), "# Gamma\n知识管理深入\n");
  writeNote(path.join(root, ".hidden", "Hidden.md"), "# Hidden\n知识管理\n");
  writeNote(path.join(root, ".trash", "20260101-000000", "Trashed.md"), "# Trashed\n知识管理\n");
  writeNote(path.join(root, "node_modules", "dep", "Dep.md"), "# Dep\n知识管理\n");
  writeNote(path.join(root, "notes", "image.png"), "知识管理");

  const result = searchWikiNotes({
    root,
    dataDir,
    query: "知识管理",
    refreshCacheMs: 0,
  });
  assert.equal(result.path, root);
  assert.equal(result.query, "知识管理");
  assert.equal(result.mode, "all");
  assert.equal(result.folder, "");
  assert.equal(result.total, 3);
  assert.equal(result.truncated, false);
  assert.equal(result.indexed_files, 3);
  assert.deepEqual(
    result.results.map((item) => item.path).sort(),
    ["notes/Alpha.md", "notes/Beta.md", "notes/deep/Gamma.md"],
  );
  for (const item of result.results) {
    assert.ok(item.snippet.includes("<mark>知识管理</mark>"), item.snippet);
    assert.equal(item.size_bytes, statSync(path.join(root, item.path)).size);
    assert.match(item.sha256, /^[0-9a-f]{64}$/);
    assert.ok(item.modified_ms > 0);
    assert.equal(typeof item.score, "number");
  }
  assert.equal(result.results.find((item) => item.path === "notes/Alpha.md")?.title, "Alpha");

  // The derived index lives under <dataDir>/wiki-index, never inside the vault.
  const indexFile = wikiIndexPath(dataDir, root);
  assert.ok(indexFile.startsWith(path.join(dataDir, "wiki-index")));
  assert.equal(existsSync(indexFile), true);
  assert.equal(existsSync(path.join(root, "wiki-index")), false);

  const deep = searchWikiNotes({
    root,
    dataDir,
    query: "知识管理",
    folder: "notes/deep",
    refreshCacheMs: 0,
  });
  assert.equal(deep.folder, "notes/deep");
  assert.equal(deep.total, 1);
  assert.deepEqual(deep.results.map((item) => item.path), ["notes/deep/Gamma.md"]);

  // Queries shorter than 3 characters use the LIKE fallback and keep snippet marks.
  const short = searchWikiNotes({
    root,
    dataDir,
    query: "知识",
    refreshCacheMs: 0,
  });
  assert.equal(short.total, 3);
  assert.ok(short.results.every((item) => item.score === 0));
  assert.ok(short.results.some((item) => item.snippet.includes("<mark>知识</mark>")));

  const all = searchWikiNotes({
    root,
    dataDir,
    query: "hello world",
    mode: "all",
    refreshCacheMs: 0,
  });
  assert.deepEqual(
    all.results.map((item) => item.path).sort(),
    ["notes/Alpha.md", "notes/Beta.md"],
  );
  const phrase = searchWikiNotes({
    root,
    dataDir,
    query: "hello world",
    mode: "phrase",
    refreshCacheMs: 0,
  });
  assert.deepEqual(phrase.results.map((item) => item.path), ["notes/Alpha.md"]);
  const any = searchWikiNotes({
    root,
    dataDir,
    query: "hello Gamma",
    mode: "any",
    refreshCacheMs: 0,
  });
  assert.deepEqual(
    any.results.map((item) => item.path).sort(),
    ["notes/Alpha.md", "notes/Beta.md", "notes/deep/Gamma.md"],
  );

  const firstPage = searchWikiNotes({
    root,
    dataDir,
    query: "知识管理",
    limit: 1,
    offset: 0,
    refreshCacheMs: 0,
  });
  assert.equal(firstPage.results.length, 1);
  assert.equal(firstPage.total, 3);
  assert.equal(firstPage.truncated, true);
  const lastPage = searchWikiNotes({
    root,
    dataDir,
    query: "知识管理",
    limit: 1,
    offset: 2,
    refreshCacheMs: 0,
  });
  assert.equal(lastPage.results.length, 1);
  assert.equal(lastPage.truncated, false);

  assert.throws(
    () =>
      searchWikiNotes({
        root,
        dataDir,
        query: "知识管理",
        folder: "../outside",
        refreshCacheMs: 0,
      }),
    (err: unknown) => err instanceof DeviceOpsError && err.code === "invalid_argument",
  );
  assert.throws(
    () =>
      searchWikiNotes({
        root,
        dataDir,
        query: "知识管理",
        folder: "/etc",
        refreshCacheMs: 0,
      }),
    (err: unknown) => err instanceof DeviceOpsError && err.code === "invalid_argument",
  );
  assert.throws(
    () =>
      searchWikiNotes({
        root,
        dataDir,
        query: "   ",
        refreshCacheMs: 0,
      }),
    (err: unknown) => err instanceof DeviceOpsError && err.code === "invalid_argument",
  );
});

test("searchWikiNotes reconciles edits, additions and deletions on the next search", (t) => {
  const root = makeTempDir(t, "afield-wiki-live-");
  const dataDir = makeTempDir(t, "afield-wiki-index-");
  t.after(() => resetWikiSearchIndexes());
  const first = path.join(root, "A.md");
  const second = path.join(root, "sub", "B.md");
  writeNote(first, "# A\nalpha 知识管理\n");
  assert.equal(
    searchWikiNotes({ root, dataDir, query: "知识管理", refreshCacheMs: 0 }).total,
    1,
  );

  writeFileSync(first, "# A\nbeta 新词\n");
  const bumped = new Date(Date.now() + 2_000);
  utimesSync(first, bumped, bumped);
  assert.equal(
    searchWikiNotes({ root, dataDir, query: "知识管理", refreshCacheMs: 0 }).total,
    0,
  );
  const fresh = searchWikiNotes({ root, dataDir, query: "新词", refreshCacheMs: 0 });
  assert.equal(fresh.total, 1);
  assert.equal(fresh.results[0]?.title, "A");

  writeNote(second, "# B\n新词 here\n");
  assert.equal(
    searchWikiNotes({ root, dataDir, query: "新词", refreshCacheMs: 0 }).total,
    2,
  );

  rmSync(first);
  const afterDelete = searchWikiNotes({
    root,
    dataDir,
    query: "新词",
    refreshCacheMs: 0,
  });
  assert.equal(afterDelete.total, 1);
  assert.equal(afterDelete.indexed_files, 1);
  assert.equal(afterDelete.results[0]?.path, "sub/B.md");
});

test("WikiWatchSession debounces relative paths and ignores hidden, .trash and node_modules", async (t) => {
  const root = makeTempDir(t, "afield-wiki-watch-");
  mkdirSync(path.join(root, "notes"), { recursive: true });
  mkdirSync(path.join(root, ".trash"), { recursive: true });
  mkdirSync(path.join(root, "node_modules"), { recursive: true });
  const fixedNow = new Date("2026-12-18T07:00:00.000Z");
  const events: WikiWatchEvent[] = [];
  const session = new WikiWatchSession(root, (event) => events.push(event), {
    debounceMs: 150,
    now: () => fixedNow,
  });
  await session.start();
  t.after(() => session.stop());
  await delay(80);

  writeFileSync(path.join(root, "alpha.md"), "a");
  writeFileSync(path.join(root, "notes", "beta.md"), "b");
  writeFileSync(path.join(root, ".hidden.md"), "h");
  writeFileSync(path.join(root, ".trash", "old.md"), "t");
  writeFileSync(path.join(root, "node_modules", "dep.md"), "d");

  await waitFor(() => events.length >= 1, "watch batch");
  const event = events[0]!;
  assert.equal(event.kind, "changes");
  assert.equal(event.at, fixedNow.toISOString());
  assert.ok(event.count >= 2);
  assert.ok(event.paths.includes("alpha.md"));
  assert.ok(event.paths.includes("notes/beta.md"));
  for (const watchedPath of event.paths) {
    assert.equal(watchedPath.startsWith("."), false, watchedPath);
    assert.equal(watchedPath.includes("node_modules"), false, watchedPath);
    assert.equal(watchedPath.startsWith(".trash"), false, watchedPath);
  }
});

test("WikiWatchSession asks for a resync past the path cap and stops cleanly", async (t) => {
  const root = makeTempDir(t, "afield-wiki-watch-resync-");
  const events: WikiWatchEvent[] = [];
  const session = new WikiWatchSession(root, (event) => events.push(event), {
    debounceMs: 300,
    maxPaths: 2,
  });
  await session.start();
  t.after(() => session.stop());
  await delay(80);
  writeFileSync(path.join(root, "a.md"), "a");
  writeFileSync(path.join(root, "b.md"), "b");
  writeFileSync(path.join(root, "c.md"), "c");
  await waitFor(() => events.length >= 1, "resync batch");
  const event = events[0]!;
  assert.equal(event.kind, "resync");
  assert.deepEqual(event.paths, []);
  assert.ok(event.count > 2);

  session.stop();
  const before = events.length;
  writeFileSync(path.join(root, "after-stop.md"), "x");
  await delay(450);
  assert.equal(events.length, before);

  const missing = new WikiWatchSession(path.join(root, "missing"), () => undefined);
  await assert.rejects(
    () => missing.start(),
    (err: unknown) => err instanceof DeviceOpsError && err.code === "not_found",
  );
  const file = path.join(root, "file.txt");
  writeFileSync(file, "x");
  const notDir = new WikiWatchSession(file, () => undefined);
  await assert.rejects(
    () => notDir.start(),
    (err: unknown) => err instanceof DeviceOpsError && err.code === "not_a_directory",
  );
});

test("DeviceService fs_search_content and fs_watch work through MeshCall contracts and ACL", async (t) => {
  const dir = makeTempDir(t, "afield-wiki-mesh-");
  const root = path.join(dir, "vault");
  mkdirSync(root, { recursive: true });
  writeNote(path.join(root, "A.md"), "# Alpha\nhello world 知识管理\n");
  writeNote(path.join(root, "B.md"), "# Beta\nworld hello 知识管理\n");
  writeNote(path.join(root, "C.md"), "# Gamma\n知识管理深入\n");
  writeNote(path.join(root, ".hidden", "Hidden.md"), "# Hidden\n知识管理\n");
  writeNote(path.join(root, ".trash", "old.md"), "# Old\n知识管理\n");
  const stateDb = new StateDb(dir);
  t.after(() => stateDb.close());
  t.after(() => resetWikiSearchIndexes());

  const resolveCaller = (ctx: RpcContext): CallerIdentity => {
    const kind = ctx.metadata["x-caller-kind"];
    if (kind === "mcp") return { surface: "remote", kind: "mcp", clientId: "principal:mcp-bot" };
    if (kind === "control_plane") {
      return { surface: "remote", kind: "control_plane", clientId: "principal:cp" };
    }
    return { surface: "local", kind: "local_client", clientId: "local:test" };
  };

  await using router = await LocalRouter.start({ port: 0 });
  const deviceService = new DeviceService({
    stateDb,
    dataDir: dir,
    connectorVersion: "3.0.0-test",
    resolveCaller,
  });
  const server = new Mesh(router);
  server.mount(deviceService, { instanceId: "dev-wiki-1", accessLog: false, strict: true });
  await using _serving = await server.startServing({
    instanceId: "dev-wiki-1",
    accessLog: false,
    strict: true,
  });
  await using client = await Mesh.connect(router);

  const search = await client.unary<{ path: string; query: string; limit?: number }, WikiSearchResponse>(
    "afield.v1.Device",
    "fs_search_content",
    { path: root, query: "知识管理", limit: 10 },
    { instance: "dev-wiki-1" },
  );
  assert.equal(search.total, 3);
  assert.equal(search.indexed_files, 3);
  assert.deepEqual(
    search.results.map((item) => item.path).sort(),
    ["A.md", "B.md", "C.md"],
  );
  assert.ok(search.results[0]?.snippet.includes("<mark>知识管理</mark>"));

  // Read-only method: MCP callers may search, control-plane direct calls may not.
  const asMcp = await client.unary<{ path: string; query: string }, WikiSearchResponse>(
    "afield.v1.Device",
    "fs_search_content",
    { path: root, query: "知识管理" },
    { instance: "dev-wiki-1", metadata: { "x-caller-kind": "mcp" } },
  );
  assert.equal(asMcp.total, 3);
  await assert.rejects(
    () =>
      client.unary(
        "afield.v1.Device",
        "fs_search_content",
        { path: root, query: "知识管理" },
        { instance: "dev-wiki-1", metadata: { "x-caller-kind": "control_plane" } },
      ),
    (err: unknown) => err instanceof MeshCallError && err.code === "permission_denied",
  );
  await assert.rejects(
    () =>
      client.unary(
        "afield.v1.Device",
        "fs_search_content",
        { path: root, query: "知识管理", folder: "../escape" },
        { instance: "dev-wiki-1" },
      ),
    (err: unknown) => err instanceof MeshCallError && err.code === "invalid_argument",
  );

  // fs_watch is a server stream: writes after subscribing arrive as paths.
  const ac = new AbortController();
  t.after(() => ac.abort());
  const events: WikiWatchEvent[] = [];
  const streamTask = (async () => {
    try {
      for await (const event of client.serverStream<{ path: string }, WikiWatchEvent>(
        "afield.v1.Device",
        "fs_watch",
        { path: root },
        { instance: "dev-wiki-1", signal: ac.signal },
      )) {
        events.push(event);
      }
    } catch {
      // aborted by the test
    }
  })();
  await delay(200);
  writeFileSync(path.join(root, "live.md"), "# Live\n");
  await waitFor(
    () => events.some((event) => event.paths.includes("live.md")),
    "fs_watch live.md event",
  );
  const live = events.find((event) => event.paths.includes("live.md"))!;
  assert.equal(live.kind, "changes");
  assert.ok(live.count >= 1);
  assert.ok(!Number.isNaN(Date.parse(live.at)));
  ac.abort();
  await streamTask;

  await assert.rejects(async () => {
    for await (const _event of client.serverStream<{ path: string }, WikiWatchEvent>(
      "afield.v1.Device",
      "fs_watch",
      { path: path.join(root, "missing") },
      { instance: "dev-wiki-1" },
    )) {
      // no events expected
    }
  }, (err: unknown) => err instanceof MeshCallError && err.code === "not_found");
});
