import { DeviceOpsError } from "../device/device-ops.js";
import { cumulativeChanges } from "./cumulative-diff.js";
import { changeScopes, diffChanges, validateRevision, type ChangesFile } from "./git-ops.js";
import { classifyOutsidePaths, withOutsideRepoFiles } from "./outside-repo.js";
import type { ChangeRow } from "./session-rows.js";
import {
  changePaths,
  editedPaths,
  editChains,
  MAX_FILE_CHANGE_ROWS,
  MAX_TURN_ID_CHARS,
  mergeChanges,
  turnChanges,
  turnScopePage,
  turnSummaries,
  type ChangesFilePayload,
  type ChangesPayload,
} from "./turn-changes.js";

/**
 * The `afield.v1.Device/get_changes` and `get_change_scopes` RPCs' payload
 * assembly (M2 #10 Changes data plane). The connector is the single source of
 * truth for a session's changes: it owns the transcript, the workspace and
 * git. The control plane stores no conversation content and never computes
 * these numbers.
 */

/** Host callbacks for the session's workspace and timeline. */
export interface ChangesHost {
  resolveSessionCwd?: (sessionId: string) => string | null;
  /**
   * The session's file-change rows from its AAP timeline (turn scope, the
   * non-git reconstruction and the outside-repo merge). Wakes the agent
   * process like `getSnapshot` does; throws when the timeline cannot be read.
   */
  readSessionChangeRows?: (
    sessionId: string,
    options: { maxRows: number; deadlineAt: number; signal?: AbortSignal },
  ) => Promise<{ rows: ChangeRow[]; truncated: boolean }>;
}

/** What the RPC layer knows about the call's budget. */
export interface ChangesCallContext {
  signal?: AbortSignal;
  /** Absolute `Date.now()` instant the call must finish by, when known. */
  deadlineAt?: number;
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

export interface ChangeScopesTurnPayload {
  id: string;
  file_count: number;
  started_at: string | null;
  ended_at: string | null;
  partial: boolean;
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
  turn_scope: boolean;
  turns: ChangeScopesTurnPayload[];
  turns_truncated: boolean;
}

const COMMIT_RE = /^(?:[0-9a-f]{40}|[0-9a-f]{64})$/u;

/** Wall-clock budget for one Changes read (the v2 server's 25 s request budget). */
const CHANGES_BUDGET_MS = 25_000;
/** What `scope=turn` may spend reading its timeline. */
const TURN_READ_BUDGET_MS = 10_000;
/** Git pages read the timeline best-effort (repository paths + outside merge). */
const ROWS_READ_BUDGET_MS = 8_000;
const SCOPES_ROWS_BUDGET_MS = 8_000;
/** Leave room for the merge after classification. */
const CLASSIFY_RESERVE_MS = 1_000;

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

function callDeadline(call: ChangesCallContext, budgetMs: number): number {
  return Math.min(call.deadlineAt ?? Number.POSITIVE_INFINITY, Date.now() + budgetMs);
}

async function readRows(
  host: ChangesHost,
  sessionId: string,
  opts: { budgetMs: number; deadlineAt: number; signal?: AbortSignal },
): Promise<{ rows: ChangeRow[]; truncated: boolean }> {
  if (!host.readSessionChangeRows) {
    throw new DeviceOpsError("git_unavailable", "session timeline is unavailable");
  }
  const deadlineAt = Math.min(opts.deadlineAt, Date.now() + opts.budgetMs);
  return host.readSessionChangeRows(sessionId, {
    maxRows: MAX_FILE_CHANGE_ROWS,
    deadlineAt,
    ...(opts.signal ? { signal: opts.signal } : {}),
  });
}

/**
 * The session workspace's read-only changes.
 *
 * - `scope=branch` (the default): the repository is resolved from the session
 *   cwd (or `root`), and the worktree (or `head`, when given) is diffed against
 *   `base`. With no `base`, the fork point from the integration line
 *   (`origin/core|main|master`), else the upstream's, else `HEAD`. A worktree
 *   view (no `head`) also merges the session's edits outside the repository
 *   and, when the workspace is not a git repository, reconstructs the page
 *   from the session's own edit rows (`source: "cumulative" | "turn"`).
 * - `scope=commit`: one commit's own diff, `<commit>^..<commit>` (first parent).
 * - `scope=turn`: one turn's own edits (default: the newest turn with file
 *   changes), the concatenation of the rows whose turn id is `turn`. Never
 *   calls git; later turns and the user's own edits never show through.
 */
export async function getChanges(
  input: GetChangesInput,
  host: ChangesHost,
  call: ChangesCallContext = {},
): Promise<ChangesPayload> {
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
  const deadlineAt = callDeadline(call, CHANGES_BUDGET_MS);

  if (scope === "turn") {
    if (base !== null || head !== null) {
      throw new DeviceOpsError("invalid_argument", "scope=turn does not take base or head");
    }
    if (typeof input.turn === "string" && input.turn.length > MAX_TURN_ID_CHARS) {
      throw new DeviceOpsError("invalid_argument", "turn id is too long");
    }
    if (!input.session_id) {
      throw new DeviceOpsError("invalid_argument", "scope=turn needs a session_id");
    }
    const cwd = resolveRoot(input, host);
    let data: { rows: ChangeRow[]; truncated: boolean };
    try {
      data = await readRows(host, input.session_id, {
        budgetMs: TURN_READ_BUDGET_MS,
        deadlineAt,
        ...(call.signal ? { signal: call.signal } : {}),
      });
    } catch (err) {
      if (err instanceof DeviceOpsError) throw err;
      throw new DeviceOpsError("git_unavailable", "session timeline is unavailable", { cause: err });
    }
    const requested = typeof input.turn === "string" && input.turn.length > 0 ? input.turn : null;
    let turnId = requested;
    if (turnId === null) {
      turnId = turnSummaries(data.rows, cwd, data.truncated).turns[0]?.id ?? null;
    } else if (!data.rows.some((row) => row.turnId === turnId)) {
      throw new DeviceOpsError("not_found", "turn not found");
    }
    return turnScopePage(data.rows, cwd, turnId, { rowsTruncated: data.truncated });
  }
  if (input.turn !== undefined && input.turn !== "") {
    throw new DeviceOpsError("invalid_argument", "turn is only valid with scope=turn");
  }

  const root = resolveRoot(input, host);
  // Git pages use the timeline only as an extra: repository fallback paths
  // and the outside-repo merge. A timeline failure leaves the git page as-is.
  let rowsData: { rows: ChangeRow[]; truncated: boolean } | null = null;
  if (input.session_id && host.readSessionChangeRows) {
    try {
      rowsData = await readRows(host, input.session_id, {
        budgetMs: ROWS_READ_BUDGET_MS,
        deadlineAt,
        ...(call.signal ? { signal: call.signal } : {}),
      });
    } catch {
      rowsData = null;
    }
  }
  const rows = rowsData?.rows ?? [];
  const rowsTruncated = rowsData?.truncated ?? false;
  const paths = changePaths(rows);

  const diff = await diffChanges({
    root,
    paths,
    ...(base !== null ? { base } : {}),
    ...(head !== null ? { head } : {}),
    ...(input.max_bytes !== undefined ? { maxBytes: input.max_bytes } : {}),
    ...(input.max_files !== undefined ? { maxFiles: input.max_files } : {}),
  });
  let result: ChangesPayload = {
    is_git: diff.isGit,
    root: diff.root,
    base: diff.base,
    head: diff.head,
    files: diff.files.map(toFilePayload),
    file_count: diff.fileCount,
    truncated: diff.truncated,
  };

  if (!result.is_git && scope === "branch") {
    // A file outside every repository has no branch diff; its own rows carry
    // the patches. A cut window can start a chain mid-file, so it only keeps
    // the per-edit fallback.
    const chains = rowsTruncated ? [] : editChains(rows, root);
    let cumulative = null;
    if (chains.length > 0) {
      try {
        cumulative = await cumulativeChanges(root, chains, { deadlineAt });
      } catch {
        cumulative = null;
      }
    }
    const fallback = turnChanges(rows, root, { truncatedRows: rowsTruncated });
    const merged = mergeChanges(cumulative, fallback, root, { truncatedRows: rowsTruncated });
    if (merged) result = merged;
  } else if (result.is_git && scope === "branch" && head === null && rows.length > 0) {
    // A worktree comparison (all / own edits) also shows the session's edits
    // outside the repository; a commit view never carries them.
    const { paths: candidates, cut } = editedPaths(rows, root);
    if (candidates.length > 0) {
      try {
        const budgetSeconds = Math.max(0, (deadlineAt - Date.now() - CLASSIFY_RESERVE_MS) / 1000);
        const reply = await classifyOutsidePaths(root, result.root, candidates, budgetSeconds);
        if (reply) {
          result = await withOutsideRepoFiles({
            cwd: root,
            result,
            reply,
            candidates,
            candidatesIncomplete: cut,
            rows,
            rowsTruncated,
            deadlineAt,
          });
        }
      } catch {
        // The merge is an extra on a page that worked without it: any
        // failure keeps the repository-only page.
      }
    }
  }
  if (scope === "commit" && typeof input.commit === "string") {
    result = { ...result, scope: "commit", commit: input.commit };
  }
  return result;
}

/** What the Changes sheet's scope menu can offer: git scopes plus the turn scope's turns. */
export async function getChangeScopes(
  input: GetChangeScopesInput,
  host: ChangesHost,
  call: ChangesCallContext = {},
): Promise<ChangeScopesResponsePayload> {
  const root = resolveRoot(input, host);
  let rows: ChangeRow[] = [];
  let rowsTruncated = false;
  if (input.session_id && host.readSessionChangeRows) {
    try {
      const data = await readRows(host, input.session_id, {
        budgetMs: SCOPES_ROWS_BUDGET_MS,
        deadlineAt: callDeadline(call, SCOPES_ROWS_BUDGET_MS + 12_000),
        ...(call.signal ? { signal: call.signal } : {}),
      });
      rows = data.rows;
      rowsTruncated = data.truncated;
    } catch {
      // The timeline read failing only empties the turn items; the git
      // menu still answers.
    }
  }
  const result = await changeScopes(root, changePaths(rows));
  const summary = turnSummaries(rows, root, rowsTruncated);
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
    turn_scope: true,
    turns: summary.turns.map((turn) => ({
      id: turn.id,
      file_count: turn.fileCount,
      started_at: turn.startedAt,
      ended_at: turn.endedAt,
      partial: turn.partial,
    })),
    turns_truncated: summary.cut,
  };
}
