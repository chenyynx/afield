import { DeviceOpsError } from "../device/device-ops.js";
import { changeScopes, diffChanges, validateRevision, type ChangesFile } from "./git-ops.js";

/**
 * The `afield.v1.Device/get_changes` and `get_change_scopes` RPCs' payload
 * assembly (M2 #10 Changes data plane). The connector is the single source of
 * truth for a session's changes: it owns the transcript, the workspace and
 * git. The control plane stores no conversation content and never computes
 * these numbers.
 */

/** Host callback resolving a known session's workspace without waking its agent. */
export interface ChangesHost {
  resolveSessionCwd?: (sessionId: string) => string | null;
}

export interface GetChangesInput {
  session_id?: string;
  root?: string;
  scope?: string;
  base?: string;
  head?: string;
  commit?: string;
  turn?: string;
  max_bytes?: number;
  max_files?: number;
}

export interface GetChangeScopesInput {
  session_id?: string;
  root?: string;
}

export interface ChangesFilePayload {
  path: string;
  old_path: string | null;
  status: string;
  added: number;
  removed: number;
  binary: boolean;
  patch: string;
  truncated: boolean;
}

export interface ChangesResponsePayload {
  is_git: boolean;
  root: string;
  base: string | null;
  head: string | null;
  files: ChangesFilePayload[];
  file_count: number;
  truncated: boolean;
  scope?: string;
  commit?: string;
  turn?: string;
  source?: string;
  outside_incomplete?: boolean;
  outside_windowed?: boolean;
}

export interface ChangeScopesOptionPayload {
  id: string;
  source: string;
  base: string | null;
  head: string | null;
}

export interface ChangeScopesCommitPayload {
  sha: string;
  short_sha: string;
  subject: string;
  author_time: string;
  parents: string[];
}

export interface ChangeScopesResponsePayload {
  supported: boolean;
  is_git: boolean;
  root: string;
  branch: string | null;
  upstream: string | null;
  base_ref: string | null;
  options: ChangeScopesOptionPayload[];
  commits: ChangeScopesCommitPayload[];
  commits_truncated: boolean;
}

const COMMIT_RE = /^(?:[0-9a-f]{40}|[0-9a-f]{64})$/u;

function resolveRoot(input: GetChangeScopesInput, host: ChangesHost): string {
  if (input.session_id) {
    const cwd = host.resolveSessionCwd?.(input.session_id) ?? null;
    if (!cwd) {
      throw new DeviceOpsError("not_found", `Session not found or has no workspace: ${input.session_id}`);
    }
    return cwd;
  }
  if (typeof input.root === "string" && input.root.trim().length > 0) return input.root;
  throw new DeviceOpsError("invalid_argument", "session_id or root is required");
}

function toFilePayload(file: ChangesFile): ChangesFilePayload {
  return {
    path: file.path,
    old_path: file.oldPath,
    status: file.status,
    added: file.added,
    removed: file.removed,
    binary: file.binary,
    patch: file.patch,
    truncated: file.truncated,
  };
}

/**
 * The session workspace's read-only git diff.
 *
 * - `scope=branch` (the default): the repository is resolved from the session
 *   cwd (or `root`), and the worktree (or `head`, when given) is diffed against
 *   `base`. With no `base`, the fork point from the integration line
 *   (`origin/core|main|master`), else the upstream's, else `HEAD`.
 * - `scope=commit`: one commit's own diff, `<commit>^..<commit>` (first
 *   parent). `commit` is a SHA from the scope menu; `base`/`head` must not be
 *   sent with it.
 * - `scope=turn`: reserved for the connector's turn-scope reconstruction (not
 *   implemented yet; the scopes reply advertises no `turnScope`).
 */
export async function getChanges(
  input: GetChangesInput,
  host: ChangesHost,
): Promise<ChangesResponsePayload> {
  const scope = input.scope ?? "branch";
  if (scope !== "branch" && scope !== "commit" && scope !== "turn") {
    throw new DeviceOpsError("invalid_argument", "unsupported changes scope");
  }
  let base = validateRevision(input.base, "base");
  let head = validateRevision(input.head, "head");
  if (scope === "commit") {
    if (base !== null || head !== null) {
      throw new DeviceOpsError("invalid_argument", "scope=commit does not take base or head");
    }
    if (typeof input.commit !== "string" || !COMMIT_RE.test(input.commit)) {
      throw new DeviceOpsError("invalid_argument", "scope=commit needs a commit sha");
    }
    base = `${input.commit}^`;
    head = input.commit;
  } else if (input.commit !== undefined && input.commit !== "") {
    throw new DeviceOpsError("invalid_argument", "commit is only valid with scope=commit");
  }
  if (scope === "turn") {
    if (base !== null || head !== null) {
      throw new DeviceOpsError("invalid_argument", "scope=turn does not take base or head");
    }
    throw new DeviceOpsError("invalid_argument", "scope=turn is not supported by this connector yet");
  }
  if (input.turn !== undefined && input.turn !== "") {
    throw new DeviceOpsError("invalid_argument", "turn is only valid with scope=turn");
  }

  const root = resolveRoot(input, host);
  const result = await diffChanges({
    root,
    base,
    head,
    ...(input.max_bytes !== undefined ? { maxBytes: input.max_bytes } : {}),
    ...(input.max_files !== undefined ? { maxFiles: input.max_files } : {}),
  });
  return {
    is_git: result.isGit,
    root: result.root,
    base: result.base,
    head: result.head,
    files: result.files.map(toFilePayload),
    file_count: result.fileCount,
    truncated: result.truncated,
    ...(scope === "commit" ? { scope: "commit", commit: input.commit } : {}),
  };
}

/** What the Changes sheet's scope menu can offer: branch/upstream options and the branch's commits. */
export async function getChangeScopes(
  input: GetChangeScopesInput,
  host: ChangesHost,
): Promise<ChangeScopesResponsePayload> {
  const root = resolveRoot(input, host);
  const result = await changeScopes(root);
  return {
    supported: result.supported,
    is_git: result.isGit,
    root: result.root,
    branch: result.branch,
    upstream: result.upstream,
    base_ref: result.baseRef,
    options: result.options.map((option) => ({
      id: option.id,
      source: option.source,
      base: option.base,
      head: option.head,
    })),
    commits: result.commits.map((commit) => ({
      sha: commit.sha,
      short_sha: commit.shortSha,
      subject: commit.subject,
      author_time: commit.authorTime,
      parents: commit.parents,
    })),
    commits_truncated: result.commitsTruncated,
  };
}
