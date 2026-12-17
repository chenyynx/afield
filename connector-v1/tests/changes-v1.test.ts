import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import { DeviceOpsError } from "../src/runtime/device/device-ops.js";
import {
  changeScopes,
  diffChanges,
  parsePatch,
  validateRevision,
} from "../src/runtime/changes/git-ops.js";
import { getChangeScopes, getChanges } from "../src/runtime/changes/changes-service.js";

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

/** A repository on `main` with one initial commit; returns the repo dir and the initial sha. */
function makeRepo(t: test.TestContext, prefix = "afield-changes-"): { dir: string; initial: string } {
  const dir = tempDir(t, prefix);
  git(dir, ["init", "-b", "main"]);
  writeFileSync(path.join(dir, "keep.txt"), "one\ntwo\nthree\n");
  writeFileSync(path.join(dir, "gone.txt"), "bye\n");
  git(dir, ["add", "."]);
  git(dir, ["commit", "-m", "initial"]);
  return { dir, initial: git(dir, ["rev-parse", "HEAD"]) };
}

async function expectCode(fn: () => Promise<unknown>, code: string): Promise<void> {
  await assert.rejects(fn, (err: unknown) => {
    assert.ok(err instanceof DeviceOpsError, `expected DeviceOpsError, got ${String(err)}`);
    assert.equal(err.code, code);
    return true;
  });
}

test("branch diff lists modified, added, deleted, renamed and untracked files with exact counts", async (t) => {
  const { dir, initial } = makeRepo(t);
  // A large file to rename in the worktree (staged, so `git diff HEAD` sees it).
  const big = Array.from({ length: 40 }, (_, i) => `line ${i + 1}`).join("\n") + "\n";
  writeFileSync(path.join(dir, "big-old.txt"), big);
  git(dir, ["add", "big-old.txt"]);
  git(dir, ["commit", "-m", "add big"]);
  // Pending worktree changes against HEAD:
  // modified lines (one replaced, one added).
  writeFileSync(path.join(dir, "keep.txt"), "one\nTWO\nthree\nfour\n");
  // deleted tracked file.
  rmSync(path.join(dir, "gone.txt"));
  // renamed file with an edit (high similarity so --find-renames sees it).
  renameSync(path.join(dir, "big-old.txt"), path.join(dir, "big-new.txt"));
  writeFileSync(path.join(dir, "big-new.txt"), big + "tail\n");
  git(dir, ["add", "-A"]);
  // Untracked text + binary files.
  writeFileSync(path.join(dir, "untracked.txt"), "hello\nworld\n");
  writeFileSync(path.join(dir, "blob.bin"), Buffer.from([0x00, 0x01, 0x02, 0x00]));

  const result = await diffChanges({ root: dir });
  assert.equal(result.isGit, true);
  assert.equal(result.root, dir);
  assert.equal(result.base, "HEAD");

  const byPath = new Map(result.files.map((f) => [f.path, f]));
  const keep = byPath.get("keep.txt");
  assert.ok(keep);
  assert.equal(keep.status, "modified");
  assert.equal(keep.added, 2);
  assert.equal(keep.removed, 1);
  assert.equal(keep.truncated, false);
  assert.match(keep.patch, /^diff --git a\/keep\.txt b\/keep\.txt/);

  const gone = byPath.get("gone.txt");
  assert.ok(gone);
  assert.equal(gone.status, "deleted");
  assert.equal(gone.removed, 1);
  assert.equal(gone.added, 0);

  const renamed = byPath.get("big-new.txt");
  assert.ok(renamed);
  assert.equal(renamed.status, "renamed");
  assert.equal(renamed.oldPath, "big-old.txt");
  assert.equal(renamed.added, 1);
  assert.equal(renamed.removed, 0);

  const untracked = byPath.get("untracked.txt");
  assert.ok(untracked);
  assert.equal(untracked.status, "added");
  assert.equal(untracked.added, 2);
  assert.equal(untracked.removed, 0);
  assert.equal(untracked.binary, false);
  assert.match(untracked.patch, /\+hello\n\+world\n/);

  const binary = byPath.get("blob.bin");
  assert.ok(binary);
  assert.equal(binary.status, "added");
  assert.equal(binary.binary, true);
  assert.equal(binary.patch, "");

  assert.equal(result.fileCount, result.files.length);
  assert.equal(byPath.size, result.files.length, "no duplicate paths");
  assert.ok(result.fileCount >= 5);

  // An explicit base (the initial commit) diffs the same worktree against it.
  const againstInitial = await diffChanges({ root: dir, base: initial });
  assert.equal(againstInitial.base, initial);
  assert.ok(againstInitial.files.some((f) => f.path === "big-new.txt"));
});

test("diffChanges honours max_files/max_bytes caps and rejects bad revisions", async (t) => {
  const { dir } = makeRepo(t);
  writeFileSync(path.join(dir, "keep.txt"), "changed\n");
  writeFileSync(path.join(dir, "b.txt"), "b\n");
  writeFileSync(path.join(dir, "c.txt"), "c\n");
  const capped = await diffChanges({ root: dir, maxFiles: 1 });
  assert.equal(capped.fileCount, 1);
  assert.equal(capped.truncated, true);

  await expectCode(() => diffChanges({ root: dir, base: "HEAD; rm -rf /" }), "invalid_argument");
  await expectCode(() => diffChanges({ root: path.join(dir, "missing") }), "not_found");
  assert.equal(validateRevision(undefined, "base"), null);
  assert.equal(validateRevision("abcdef1234567890", "base"), "abcdef1234567890");
  assert.throws(() => validateRevision("bad\nrev", "base"), DeviceOpsError);
});

test("diffChanges lists untracked files only for the worktree diff (no head)", async (t) => {
  const { dir, initial } = makeRepo(t);
  writeFileSync(path.join(dir, "untracked.txt"), "new\n");
  const worktree = await diffChanges({ root: dir, base: initial });
  assert.ok(worktree.files.some((f) => f.path === "untracked.txt"));
  // A commit range (head given) is about commits only: no untracked files.
  writeFileSync(path.join(dir, "keep.txt"), "committed\n");
  git(dir, ["add", "keep.txt"]);
  git(dir, ["commit", "-m", "second"]);
  const second = git(dir, ["rev-parse", "HEAD"]);
  writeFileSync(path.join(dir, "after-commit.txt"), "not committed\n");
  const range = await diffChanges({ root: dir, base: initial, head: second });
  assert.equal(range.head, second);
  assert.ok(range.files.some((f) => f.path === "keep.txt"));
  assert.equal(range.files.some((f) => f.path === "untracked.txt"), false);
  assert.equal(range.files.some((f) => f.path === "after-commit.txt"), false);
});

test("diffChanges reports non-git directories without failing", async (t) => {
  const dir = tempDir(t, "afield-nogit-");
  writeFileSync(path.join(dir, "a.txt"), "x\n");
  const result = await diffChanges({ root: dir });
  assert.equal(result.isGit, false);
  assert.equal(result.files.length, 0);
  assert.equal(result.fileCount, 0);
  assert.equal(result.truncated, false);
});

test("changeScopes offers all / own edits / pushed commits and the branch commits", async (t) => {
  const { dir, initial } = makeRepo(t);
  // Simulate an integration line at origin/main pointing at the initial commit.
  git(dir, ["update-ref", "refs/remotes/origin/main", initial]);
  git(dir, ["checkout", "-b", "feat/chat"]);
  writeFileSync(path.join(dir, "keep.txt"), "one\nTWO\nthree\n");
  git(dir, ["add", "keep.txt"]);
  git(dir, ["commit", "-m", "Change the keep file"]);
  writeFileSync(path.join(dir, "untracked.txt"), "wip\n");

  const scopes = await changeScopes(dir);
  assert.equal(scopes.isGit, true);
  assert.equal(scopes.branch, "feat/chat");
  assert.equal(scopes.baseRef, "origin/main");
  assert.equal(scopes.base, initial);
  assert.deepEqual(
    scopes.options.map((o) => [o.id, o.source, o.base, o.head]),
    [
      ["all", "pushedCommitsAndOwnEdits", initial, null],
      ["ownEdits", "ownEdits", "HEAD", null],
    ],
  );
  assert.equal(scopes.commits.length, 1);
  assert.equal(scopes.commits[0]?.subject, "Change the keep file");
  assert.equal(scopes.commits[0]?.shortSha.length >= 4, true);
  assert.ok(scopes.commits[0]?.parents.includes(initial));
  assert.equal(scopes.commitsTruncated, false);

  // On the integration branch itself "all" already is HEAD..worktree.
  git(dir, ["checkout", "main"]);
  git(dir, ["branch", "-D", "feat/chat"]);
  const onMain = await changeScopes(dir);
  assert.equal(onMain.branch, "main");
  assert.deepEqual(
    onMain.options.map((o) => [o.id, o.base]),
    [["all", "HEAD"]],
  );
  assert.deepEqual(onMain.commits, []);
  assert.equal(onMain.baseRef, null);
});

test("changeScopes handles an unborn repository and a non-git directory", async (t) => {
  const unborn = tempDir(t, "afield-unborn-");
  git(unborn, ["init", "-b", "main"]);
  writeFileSync(path.join(unborn, "a.txt"), "x\n");
  const scopes = await changeScopes(unborn);
  assert.equal(scopes.isGit, true);
  assert.equal(scopes.branch, "main");
  assert.deepEqual(scopes.options, [
    { id: "all", source: "pushedCommitsAndOwnEdits", base: null, head: null },
  ]);
  assert.deepEqual(scopes.commits, []);
  // The unborn worktree diff renders against the empty tree, untracked included.
  const diff = await diffChanges({ root: unborn });
  assert.equal(diff.isGit, true);
  assert.ok(diff.files.some((f) => f.path === "a.txt" && f.status === "added"));

  const plain = tempDir(t, "afield-plain-");
  const none = await changeScopes(plain);
  assert.equal(none.isGit, false);
  assert.equal(none.root, plain);
  assert.deepEqual(none.options, []);
});

test("getChanges resolves the workspace from the session id and supports scope=commit", async (t) => {
  const { dir, initial } = makeRepo(t);
  writeFileSync(path.join(dir, "keep.txt"), "one\nTWO\nthree\n");
  git(dir, ["add", "keep.txt"]);
  git(dir, ["commit", "-m", "second"]);
  const second = git(dir, ["rev-parse", "HEAD"]);
  // Diverge from HEAD so the branch worktree diff is empty while commit diff is not.
  writeFileSync(path.join(dir, "keep.txt"), "one\nTWO\nthree\n");

  const host = { resolveSessionCwd: (id: string) => (id === "claude:child-1" ? dir : null) };
  const branch = await getChanges({ session_id: "claude:child-1", scope: "branch" }, host);
  assert.equal(branch.is_git, true);
  assert.equal(branch.root, dir);
  assert.equal(branch.truncated, false);

  const committed = await getChanges({ session_id: "claude:child-1", scope: "commit", commit: second }, host);
  assert.equal(committed.scope, "commit");
  assert.equal(committed.commit, second);
  assert.equal(committed.base, `${second}^`);
  assert.equal(committed.head, second);
  const keep = committed.files.find((f) => f.path === "keep.txt");
  assert.ok(keep);
  assert.equal(keep.added, 1);
  assert.equal(keep.removed, 1);

  await expectCode(() => getChanges({ session_id: "claude:missing" }, host), "not_found");
  await expectCode(() => getChanges({}, host), "invalid_argument");
  await expectCode(() => getChanges({ root: dir, scope: "commit" }, host), "invalid_argument");
  await expectCode(() => getChanges({ root: dir, scope: "commit", commit: "nope" }, host), "invalid_argument");
  await expectCode(() => getChanges({ root: dir, scope: "branch", commit: initial }, host), "invalid_argument");
  await expectCode(() => getChanges({ root: dir, scope: "turn" }, host), "invalid_argument");
  await expectCode(() => getChanges({ root: dir, scope: "nope" }, host), "invalid_argument");
  // A branch read takes explicit base/head (the scope menu's option pair).
  const ranged = await getChanges({ root: dir, scope: "branch", base: initial, head: second }, host);
  assert.equal(ranged.base, initial);
  assert.equal(ranged.head, second);
  assert.ok(ranged.files.some((f) => f.path === "keep.txt"));

  const scopes = await getChangeScopes({ session_id: "claude:child-1" }, host);
  assert.equal(scopes.supported, true);
  assert.equal(scopes.is_git, true);
  assert.equal(scopes.root, dir);
  assert.ok(scopes.options.some((o) => o.id === "all"));
  await expectCode(() => getChangeScopes({ session_id: "claude:missing" }, host), "not_found");
  await expectCode(() => getChangeScopes({}, host), "invalid_argument");
});

test("parsePatch keeps hunks, handles quoted paths and counts only hunks", () => {
  const patch = [
    'diff --git "a/caf\\303\\251.txt" "b/caf\\303\\251.txt"',
    "index 1111111..2222222 100644",
    "--- \"a/caf\\303\\251.txt\"",
    "+++ \"b/caf\\303\\251.txt\"",
    "@@ -1,2 +1,2 @@",
    " café",
    "-old",
    "+new",
    "\\ No newline at end of file",
    "diff --git a/gone b/gone",
    "deleted file mode 100644",
    "--- a/gone",
    "+++ /dev/null",
    "@@ -1 +0,0 @@",
    "-bye",
    "diff --git a/img.png b/img.png",
    "new file mode 100644",
    "Binary files /dev/null and b/img.png differ",
    "",
  ].join("\n");
  const files = parsePatch(patch);
  assert.equal(files.length, 3);
  const text = files[0];
  assert.ok(text);
  assert.equal(text.path, "café.txt");
  assert.equal(text.oldPath, null);
  assert.equal(text.added, 1);
  assert.equal(text.removed, 1);
  const gone = files[1];
  assert.ok(gone);
  assert.equal(gone.status, "deleted");
  assert.equal(gone.removed, 1);
  assert.equal(gone.added, 0);
  const image = files[2];
  assert.ok(image);
  assert.equal(image.status, "added");
  assert.equal(image.binary, true);
});

test("connector contract advertises the changes RPCs", () => {
  const contractPath = path.resolve(
    import.meta.dirname,
    "..",
    "..",
    "generated",
    "afield-v1-connector.meshcall.json",
  );
  const contract = JSON.parse(readFileSync(contractPath, "utf8")) as {
    services: Array<{ name: string; methods: Array<{ name: string }> }>;
  };
  const device = contract.services.find((s) => s.name === "afield.v1.Device");
  assert.ok(device);
  const names = new Set(device.methods.map((m) => m.name));
  assert.ok(names.has("get_changes"));
  assert.ok(names.has("get_change_scopes"));
});

test("the default base follows the integration line when HEAD is on top of it", async (t) => {
  const { dir, initial } = makeRepo(t);
  // A real remote-tracking ref: git resolves `@{upstream}` only when the
  // remote has a fetch refspec covering it.
  git(dir, ["remote", "add", "origin", "https://example.invalid/repo.git"]);
  git(dir, ["update-ref", "refs/remotes/origin/main", initial]);
  git(dir, ["checkout", "-b", "feature"]);
  writeFileSync(path.join(dir, "keep.txt"), "one\nTWO\nthree\n");
  git(dir, ["add", "keep.txt"]);
  git(dir, ["commit", "-m", "work"]);
  // The branch was pushed: its upstream is origin/feature at the work commit,
  // which must not hide its commits from the default view.
  const work = git(dir, ["rev-parse", "HEAD"]);
  git(dir, ["update-ref", "refs/remotes/origin/feature", work]);
  git(dir, ["config", "branch.feature.remote", "origin"]);
  git(dir, ["config", "branch.feature.merge", "refs/heads/feature"]);
  const diff = await diffChanges({ root: dir });
  assert.equal(diff.base, initial, "base is the fork point from origin/main, not HEAD");
  assert.ok(diff.files.some((f) => f.path === "keep.txt"));
  const scopes = await changeScopes(dir);
  assert.equal(scopes.upstream, "origin/feature");
  const pushed = scopes.options.find((o) => o.id === "pushedCommits");
  assert.ok(pushed, "pushed commits option is offered when the upstream is ahead of the fork point");
  assert.equal(pushed.base, initial);
  assert.equal(pushed.head, work);
});

test("a session cwd above the repository resolves the repository through the edited paths", async (t) => {
  const outer = tempDir(t, "afield-outer-");
  const repo = path.join(outer, "project");
  mkdirSync(repo);
  git(repo, ["init", "-b", "main"]);
  writeFileSync(path.join(repo, "a.txt"), "v1\n");
  git(repo, ["add", "."]);
  git(repo, ["commit", "-m", "init"]);
  writeFileSync(path.join(repo, "a.txt"), "v2\n");
  const result = await diffChanges({ root: outer, paths: [path.join(repo, "a.txt")] });
  assert.equal(result.isGit, true);
  assert.equal(result.root, repo);
  assert.ok(result.files.some((f) => f.path === "a.txt"));
});
