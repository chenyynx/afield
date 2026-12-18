import os from "node:os";

import { MeshCallError, mutates, query, service, stream, z, type DuplexChannel, type RpcContext } from "meshcall";

import {
  collaboratorForbiddenError,
  defaultResolveCaller,
  mcpForbiddenError,
  type CallerIdentity,
} from "../common/caller.js";
import { resolveOnlineDeviceName } from "../common/device-name.js";
import {
  ConnectorToPhoneFrameSchema,
  PhoneToConnectorFrameSchema,
  type ConnectorToPhoneFrame,
  type PhoneToConnectorFrame,
} from "../phone/phone-frames.js";
import type { PhoneAttachHandler } from "../phone/bridge-manager.js";

import {
  DEFAULT_PROXY_CONFIG,
  proxyConfigToWire,
  validateProxyConfigInput,
  type ProxyConfig,
} from "../common/network-proxy.js";
import { TerminalProxySettingsInputSchema, TerminalProxySettingsSchema } from "../common/proxy-schemas.js";
import {
  createUnsupportedRemoteUpdateState,
  DeviceInstallUpdateResponseSchema,
  DeviceRemoteUpdateStateSchema,
  DeviceRemoteUpdateStatusSchema,
  type DeviceRemoteUpdateState,
  type LocalAdminHostUpdateAction,
} from "../common/remote-update-schemas.js";
export {
  DeviceInstallUpdateResponseSchema,
  DeviceRemoteUpdateStateSchema,
  DeviceRemoteUpdateStatusSchema,
};
export type { DeviceRemoteUpdateState };
import { canonicalizePath, resolveScratchWorkspacesDir } from "../common/paths.js";
import { CONNECTOR_VERSION } from "../common/version.js";
import {
  applyCloseSessionTabs,
  applyOpenSessionTab,
  applyReorderSessionTabs,
  applyUpdateSessionTab,
  DeviceModeSchema,
  ProjectRecordSchema,
  sanitizeSessionLayout,
  SessionLayoutSchema,
  SessionLayoutTabPatchSchema,
  SessionLayoutTabSchema,
  SortModeSchema,
  WorkbenchSessionMetaSchema,
  type SessionLayout,
  type SessionLayoutTab,
  type SessionLayoutTabPatch,
  type SortMode,
} from "../contracts/timeline-types.js";
import {
  devicePlatform,
  fetchDriveFile,
  fsDelete,
  fsList,
  fsMkdir,
  fsMove,
  fsRead,
  fsSearch,
  fsStat,
  fsTrash,
  fsUpload,
  fsWalk,
  fsWrite,
  gitDiff,
  gitStatus,
  MAX_ATTACHMENT_BYTES,
  pushDriveFile,
  resolveUserPath,
  saveAttachment,
  toDeviceMeshCallError,
} from "../runtime/device/device-ops.js";
import {
  WikiWatchSession,
  type WikiWatchEvent,
} from "../runtime/device/wiki-watch.js";
import {
  searchWikiNotes,
  type WikiSearchMode,
} from "../runtime/device/wiki-search.js";
import {
  getChangeScopes,
  getChanges,
  type ChangesCallContext,
  type ChangesHost,
} from "../runtime/changes/changes-service.js";
import type { ChangeRow } from "../runtime/changes/session-rows.js";
import type { StateDb } from "../storage/state-db.js";

export const DeviceSettingsSchema = z
  .object({
    idle_sleep_seconds: z.number().int().nonnegative().nullable(),
    sort_mode: SortModeSchema,
    default_cwd: z.string().nullable(),
    device_name: z.string().nullable(),
    device_color: z.string().nullable(),
    /** Outbound proxy policy for newly opened terminals and terminal commands (optional on wire for <=3.0.0-beta.5 Connectors). */
    terminal_proxy: TerminalProxySettingsSchema.optional(),
  })
  .meta({ id: "DeviceSettings" });

export const DeviceInfoSchema = z
  .object({
    device_id: z.string(),
    device_name: z.string(),
    device_color: z.string().nullable(),
    platform: z.enum(["macos", "linux", "windows"]),
    arch: z.string(),
    hostname: z.string(),
    os_release: z.string(),
    node_version: z.string(),
    uptime_seconds: z.number().int().nonnegative(),
    max_rpc_file_bytes: z.number().int().positive(),
    connector_version: z.string(),
    mode: DeviceModeSchema.nullable(),
    allow_mcp: z.boolean(),
    /** Whether loopback (`127.0.0.1`) Local MCP is enabled on this device (optional on wire for <=3.0.0-beta.5 Connectors). */
    allow_local_mcp: z.boolean().optional(),
    /** Whether Cloud (`/mcp`) access to this device is enabled (`false` offline or in `encrypted` mode; optional on wire for <=3.0.0-beta.5 Connectors). */
    allow_cloud_mcp: z.boolean().optional(),
    /** Root directory under Afield's user directory where no-project temporary conversations get their cwd. */
    scratch_root: z.string(),
    settings: DeviceSettingsSchema,
  })
  .meta({ id: "DeviceInfo" });

export const ProjectsListResponseSchema = z
  .object({
    projects: z.array(ProjectRecordSchema),
  })
  .meta({ id: "ProjectsListResponse" });

export const DeleteProjectResponseSchema = z
  .object({
    id: z.string(),
    deleted: z.boolean(),
  })
  .meta({ id: "DeleteProjectResponse" });

export const FsEntrySchema = z
  .object({
    name: z.string(),
    path: z.string(),
    kind: z.enum(["dir", "file", "symlink", "other"]),
    is_dir: z.boolean(),
    is_symlink: z.boolean(),
    size_bytes: z.number().int().nonnegative(),
    mtime: z.string().nullable(),
  })
  .meta({ id: "FsEntry" });

export const FsListResponseSchema = z
  .object({
    path: z.string(),
    parent: z.string().nullable(),
    entries: z.array(FsEntrySchema),
    truncated: z.boolean(),
  })
  .meta({ id: "FsListResponse" });

export const FsSearchResponseSchema = z
  .object({
    root: z.string(),
    entries: z.array(FsEntrySchema),
    truncated: z.boolean(),
  })
  .meta({ id: "FsSearchResponse" });

export const FsStatResponseSchema = z
  .object({
    path: z.string(),
    name: z.string(),
    kind: z.enum(["dir", "file", "symlink", "other"]),
    is_dir: z.boolean(),
    is_file: z.boolean(),
    size_bytes: z.number().int().nonnegative(),
    mtime: z.string(),
    sha256: z.string().nullable(),
  })
  .meta({ id: "FsStatResponse" });

export const FsReadResponseSchema = z
  .object({
    path: z.string(),
    encoding: z.enum(["utf8", "base64"]),
    content: z.string(),
    size_bytes: z.number().int().nonnegative(),
    offset_bytes: z.number().int().nonnegative(),
    bytes_read: z.number().int().nonnegative(),
    truncated: z.boolean(),
    eof: z.boolean(),
    mtime: z.string(),
  })
  .meta({ id: "FsReadResponse" });

export const FsWriteResponseSchema = z
  .object({
    path: z.string(),
    size_bytes: z.number().int().nonnegative(),
    mtime: z.string(),
    sha256: z.string(),
  })
  .meta({ id: "FsWriteResponse" });

export const FsMkdirResponseSchema = z
  .object({
    path: z.string(),
  })
  .meta({ id: "FsMkdirResponse" });

export const FsMoveResponseSchema = z
  .object({
    path: z.string(),
    previous_path: z.string(),
  })
  .meta({ id: "FsMoveResponse" });

export const FsTrashResponseSchema = z
  .object({
    path: z.string(),
    previous_path: z.string(),
    relative_path: z.string(),
    batch: z.string(),
  })
  .meta({ id: "FsTrashResponse" });

export const FsDeleteResponseSchema = z
  .object({
    path: z.string(),
    deleted: z.boolean(),
  })
  .meta({ id: "FsDeleteResponse" });

export const FsUploadResponseSchema = z
  .object({
    path: z.string(),
    size_bytes: z.number().int().nonnegative(),
    done: z.boolean(),
  })
  .meta({ id: "FsUploadResponse" });

export const FsWalkFileSchema = z
  .object({
    path: z.string(),
    relative_path: z.string(),
    name: z.string(),
    size_bytes: z.number().int().nonnegative(),
    modified_ms: z.number().int().nonnegative(),
    links: z.array(z.string()).optional(),
  })
  .meta({ id: "FsWalkFile" });

export const FsWalkDirSchema = z
  .object({
    path: z.string(),
    relative_path: z.string(),
  })
  .meta({ id: "FsWalkDir" });

export const FsWalkResponseSchema = z
  .object({
    path: z.string(),
    files: z.array(FsWalkFileSchema),
    truncated: z.boolean(),
    dirs: z.array(FsWalkDirSchema).optional(),
  })
  .meta({ id: "FsWalkResponse" });

export const FsWatchEventSchema = z
  .object({
    kind: z.enum(["changes", "resync"]),
    paths: z.array(z.string()),
    count: z.number().int().nonnegative(),
    at: z.string(),
  })
  .meta({ id: "FsWatchEvent" });

export const FsSearchContentResultSchema = z
  .object({
    path: z.string(),
    title: z.string(),
    snippet: z.string(),
    score: z.number(),
    modified_ms: z.number().int().nonnegative(),
    size_bytes: z.number().int().nonnegative(),
    sha256: z.string(),
  })
  .meta({ id: "FsSearchContentResult" });

export const FsSearchContentResponseSchema = z
  .object({
    path: z.string(),
    query: z.string(),
    mode: z.enum(["all", "any", "phrase"]),
    folder: z.string(),
    results: z.array(FsSearchContentResultSchema),
    total: z.number().int().nonnegative(),
    truncated: z.boolean(),
    indexed_files: z.number().int().nonnegative(),
  })
  .meta({ id: "FsSearchContentResponse" });

export const GitStatusEntrySchema = z
  .object({
    path: z.string(),
    orig_path: z.string().optional(),
    index: z.string(),
    worktree: z.string(),
    staged: z.boolean(),
    unstaged: z.boolean(),
    untracked: z.boolean(),
    conflicted: z.boolean(),
  })
  .meta({ id: "GitStatusEntry" });

export const GitStatusResponseSchema = z
  .object({
    is_repo: z.boolean(),
    branch: z.string().nullable(),
    upstream: z.string().nullable(),
    ahead: z.number().int().nonnegative(),
    behind: z.number().int().nonnegative(),
    detached: z.boolean(),
    clean: z.boolean(),
    entries: z.array(GitStatusEntrySchema),
    staged: z.array(z.string()),
    modified: z.array(z.string()),
    untracked: z.array(z.string()),
    conflicted: z.array(z.string()),
  })
  .meta({ id: "GitStatusResponse" });

export const GitDiffResponseSchema = z
  .object({
    is_repo: z.boolean(),
    diff: z.string(),
    truncated: z.boolean(),
    bytes: z.number().int().nonnegative(),
  })
  .meta({ id: "GitDiffResponse" });

export const ChangesFileSchema = z
  .object({
    path: z.string(),
    old_path: z.string().nullable(),
    status: z.string(),
    added: z.number().int().nonnegative(),
    removed: z.number().int().nonnegative(),
    binary: z.boolean(),
    patch: z.string(),
    truncated: z.boolean(),
    /** `turn` / `cumulative` for a file rebuilt from the session's edits instead of git. */
    source: z.string().optional(),
    /** The entry does not come from the repository's `git diff`. */
    outside_repo: z.boolean().optional(),
    /** Inside the repository's tree but hidden by `.gitignore` (also carries `outside_repo`). */
    ignored: z.boolean().optional(),
  })
  .meta({ id: "ChangesFile" });

export const ChangesResponseSchema = z
  .object({
    is_git: z.boolean(),
    root: z.string(),
    base: z.string().nullable(),
    head: z.string().nullable(),
    files: z.array(ChangesFileSchema),
    file_count: z.number().int().nonnegative(),
    truncated: z.boolean(),
    scope: z.string().optional(),
    commit: z.string().optional(),
    turn: z.string().nullable().optional(),
    source: z.string().optional(),
    outside_incomplete: z.boolean().optional(),
    outside_windowed: z.boolean().optional(),
  })
  .meta({ id: "ChangesResponse" });

export const ChangeScopesOptionSchema = z
  .object({
    id: z.string(),
    source: z.string(),
    base: z.string().nullable(),
    head: z.string().nullable(),
  })
  .meta({ id: "ChangeScopesOption" });

export const ChangeScopesCommitSchema = z
  .object({
    sha: z.string(),
    short_sha: z.string(),
    subject: z.string(),
    author_time: z.string(),
    parents: z.array(z.string()),
  })
  .meta({ id: "ChangeScopesCommit" });

export const ChangeScopesTurnSchema = z
  .object({
    id: z.string(),
    file_count: z.number().int().nonnegative(),
    started_at: z.string().nullable(),
    ended_at: z.string().nullable(),
    partial: z.boolean(),
  })
  .meta({ id: "ChangeScopesTurn" });

export const ChangeScopesResponseSchema = z
  .object({
    supported: z.boolean(),
    is_git: z.boolean(),
    root: z.string(),
    branch: z.string().nullable(),
    upstream: z.string().nullable(),
    base_ref: z.string().nullable(),
    options: z.array(ChangeScopesOptionSchema),
    commits: z.array(ChangeScopesCommitSchema),
    commits_truncated: z.boolean(),
    /** The connector understands `scope=turn` (additive: older connectors omit it). */
    turn_scope: z.boolean().optional(),
    /** Turns with file changes, newest first (at most 20). */
    turns: z.array(ChangeScopesTurnSchema).optional(),
    turns_truncated: z.boolean().optional(),
  })
  .meta({ id: "ChangeScopesResponse" });

export const SavedFileResponseSchema = z
  .object({
    path: z.string(),
    uri: z.string(),
    size_bytes: z.number().int().nonnegative(),
    sha256: z.string(),
  })
  .meta({ id: "SavedFileResponse" });

export const PushedDriveFileResponseSchema = z
  .object({
    path: z.string(),
    size_bytes: z.number().int().nonnegative(),
    sha256: z.string(),
    etag: z.string().nullable(),
  })
  .meta({ id: "PushedDriveFileResponse" });

export const PairedClientInfoSchema = z
  .object({
    client_pub_key: z.string(),
    client_label: z.string(),
    platform: z.string().nullable(),
    paired_at: z.string(),
    last_seen_at: z.string().nullable(),
    role: z.enum(["owner", "collaborator"]).optional(),
    share_id: z.string().nullable().optional(),
    user_id: z.string().nullable().optional(),
    user_display_name: z.string().nullable().optional(),
  })
  .meta({ id: "PairedClientInfo" });

export const PairedClientsListResponseSchema = z
  .object({
    profile_id: z.string().nullable(),
    clients: z.array(PairedClientInfoSchema),
  })
  .meta({ id: "PairedClientsListResponse" });

export const RevokePairedClientResponseSchema = z
  .object({
    client_pub_key: z.string(),
    revoked: z.boolean(),
  })
  .meta({ id: "RevokePairedClientResponse" });

export const DeviceWatchEventSchema = z
  .object({
    type: z.enum([
      "snapshot",
      "settings_updated",
      "projects_updated",
      "paired_clients_updated",
      "update_updated",
    ]),
    /** Present on `snapshot` and `settings_updated`. */
    info: DeviceInfoSchema.optional(),
    /** Present on `snapshot` and `projects_updated` (includes hidden/archived projects). */
    projects: z.array(ProjectRecordSchema).optional(),
    /** Present on `paired_clients_updated`. */
    paired_clients: z.array(PairedClientInfoSchema).optional(),
    /** Present on `snapshot` (for owners) and `update_updated`. Optional on wire for older clients. */
    update: DeviceRemoteUpdateStateSchema.optional(),
  })
  .meta({ id: "DeviceWatchEvent" });

export interface DeviceSettingsChangeHints {
  deviceNameChanged?: boolean;
  deviceColorChanged?: boolean;
}

export interface DeviceServiceOptions {
  stateDb: StateDb;
  dataDir: string;
  connectorVersion?: string;
  deviceName?: string;
  resolveCaller?: (ctx: RpcContext) => CallerIdentity;
  onRevokeClient?: (clientPubKey: string, profileId: string) => void | Promise<void>;
  onSessionMetaChanged?: (sessionId: string) => void | Promise<void>;
  /** Archive or restore a session in Afield; `alsoAgent` runs the agent's own archive action too. */
  onSessionArchive?: (sessionId: string, archived: boolean, alsoAgent: boolean) => void | Promise<void>;
  /** Rename a session in Afield; `alsoAgent` also renames it in the agent. */
  onSessionRename?: (sessionId: string, title: string, alsoAgent: boolean) => void | Promise<void>;
  onSettingsChanged?: (changed?: DeviceSettingsChangeHints) => void | Promise<void>;
  onProjectsChanged?: () => void | Promise<void>;
  /** The workspace directory of a known session (composite id), without waking its agent — the Changes RPCs' root. */
  resolveSessionCwd?: (sessionId: string) => string | null;
  /** The session's file-change rows from its timeline for the Changes RPCs (turn scope, outside-repo merge). */
  readSessionChangeRows?: (
    sessionId: string,
    options: { maxRows: number; deadlineAt: number; signal?: AbortSignal },
  ) => Promise<{ rows: ChangeRow[]; truncated: boolean }>;
  getRemoteUpdateState?: () => DeviceRemoteUpdateState;
  onRemoteUpdateCommand?: (
    action: LocalAdminHostUpdateAction,
  ) => DeviceRemoteUpdateState | Promise<DeviceRemoteUpdateState>;
  onDriveUploadProgress?: (event: {
    fileId: string;
    transferredBytes: number;
    totalBytes: number;
    bytesPerSecond: number | null;
  }) => void;
  /** Phone Bridge attach handler (absent when the feature is disabled). */
  phoneBridge?: PhoneAttachHandler;
  fetchImpl?: typeof fetch;
}

interface DeviceWatcher {
  settingsDirty: boolean;
  projectsDirty: boolean;
  pairedClientsDirty: boolean;
  updateDirty: boolean;
  wake: (() => void) | null;
}

@service("afield.v1.Device", {
  targeted: true,
  description:
    "Device info, global settings, live state watch stream, persistent projects, symmetrical filesystem & Git access, attachments/drive transfers, and paired client management.",
})
export class DeviceService {
  private readonly stateDb: StateDb;
  private readonly dataDir: string;
  private readonly connectorVersion: string;
  private readonly deviceName?: string;
  private readonly resolveCaller: (ctx: RpcContext) => CallerIdentity;
  private readonly onRevokeClient?: (
    clientPubKey: string,
    profileId: string,
  ) => void | Promise<void>;
  private readonly onSessionMetaChanged?: (sessionId: string) => void | Promise<void>;
  private readonly onSessionArchive?: (
    sessionId: string,
    archived: boolean,
    alsoAgent: boolean,
  ) => void | Promise<void>;
  private readonly onSessionRename?: (
    sessionId: string,
    title: string,
    alsoAgent: boolean,
  ) => void | Promise<void>;
  private readonly onSettingsChanged?: (changed?: DeviceSettingsChangeHints) => void | Promise<void>;
  private readonly onProjectsChanged?: () => void | Promise<void>;
  private readonly resolveSessionCwdFn?: (sessionId: string) => string | null;
  private readonly readSessionChangeRowsFn?: (
    sessionId: string,
    options: { maxRows: number; deadlineAt: number; signal?: AbortSignal },
  ) => Promise<{ rows: ChangeRow[]; truncated: boolean }>;
  private readonly getRemoteUpdateStateFn?: () => DeviceRemoteUpdateState;
  private readonly onRemoteUpdateCommandFn?: (
    action: LocalAdminHostUpdateAction,
  ) => DeviceRemoteUpdateState | Promise<DeviceRemoteUpdateState>;
  private readonly onDriveUploadProgressFn?: (event: {
    fileId: string;
    transferredBytes: number;
    totalBytes: number;
    bytesPerSecond: number | null;
  }) => void;
  private readonly fetchImpl?: typeof fetch;
  private readonly phoneBridge?: PhoneAttachHandler;
  private readonly watchers = new Set<DeviceWatcher>();

  constructor(options: DeviceServiceOptions) {
    this.stateDb = options.stateDb;
    this.dataDir = options.dataDir;
    this.connectorVersion = options.connectorVersion ?? CONNECTOR_VERSION;
    this.deviceName = options.deviceName;
    this.resolveCaller = options.resolveCaller ?? defaultResolveCaller;
    this.onRevokeClient = options.onRevokeClient;
    this.onSessionMetaChanged = options.onSessionMetaChanged;
    this.onSessionArchive = options.onSessionArchive;
    this.onSessionRename = options.onSessionRename;
    this.onSettingsChanged = options.onSettingsChanged;
    this.onProjectsChanged = options.onProjectsChanged;
    this.resolveSessionCwdFn = options.resolveSessionCwd;
    this.readSessionChangeRowsFn = options.readSessionChangeRows;
    this.getRemoteUpdateStateFn = options.getRemoteUpdateState;
    this.onRemoteUpdateCommandFn = options.onRemoteUpdateCommand;
    this.onDriveUploadProgressFn = options.onDriveUploadProgress;
    this.fetchImpl = options.fetchImpl;
    this.phoneBridge = options.phoneBridge;
  }

  /** Push the latest device info & settings to all active `afield.v1.Device/watch` subscribers. */
  notifySettingsChanged(): void {
    for (const watcher of this.watchers) {
      watcher.settingsDirty = true;
      const wake = watcher.wake;
      watcher.wake = null;
      wake?.();
    }
  }

  /** Push the latest project list (including hidden/archived) to all active `afield.v1.Device/watch` subscribers. */
  notifyProjectsChanged(): void {
    for (const watcher of this.watchers) {
      watcher.projectsDirty = true;
      const wake = watcher.wake;
      watcher.wake = null;
      wake?.();
    }
  }

  /** Push the latest paired E2EE clients list to all active `afield.v1.Device/watch` subscribers. */
  notifyPairedClientsChanged(): void {
    for (const watcher of this.watchers) {
      watcher.pairedClientsDirty = true;
      const wake = watcher.wake;
      watcher.wake = null;
      wake?.();
    }
  }

  /** Push the latest host Desktop remote update state to all owner `afield.v1.Device/watch` subscribers. */
  notifyUpdateChanged(): void {
    for (const watcher of this.watchers) {
      watcher.updateDirty = true;
      const wake = watcher.wake;
      watcher.wake = null;
      wake?.();
    }
  }

  private buildUpdateState(): DeviceRemoteUpdateState {
    return this.getRemoteUpdateStateFn
      ? this.getRemoteUpdateStateFn()
      : createUnsupportedRemoteUpdateState(this.connectorVersion);
  }

  private buildInfo() {
    const activeProfileId = this.stateDb.getActiveProfileId();
    const activeProfile = activeProfileId ? this.stateDb.getProfile(activeProfileId) : null;
    const binding = activeProfile?.binding ?? null;
    const settings = this.stateDb.getSettings();

    return {
      device_id: binding?.deviceId ?? this.stateDb.getMachineId(),
      device_name: resolveOnlineDeviceName({
        localDeviceName: settings.deviceName,
        bindingDeviceName: binding?.deviceName,
        optionDeviceName: this.deviceName,
      }),
      device_color: settings.deviceColor,
      platform: devicePlatform(),
      arch: process.arch,
      hostname: os.hostname(),
      os_release: os.release(),
      node_version: process.version,
      uptime_seconds: Math.max(0, Math.floor(process.uptime())),
      max_rpc_file_bytes: MAX_ATTACHMENT_BYTES,
      connector_version: this.connectorVersion,
      mode: binding?.mode ?? null,
      allow_mcp: this.stateDb.getEffectiveAllowMcp(binding),
      allow_local_mcp: this.stateDb.getEffectiveAllowLocalMcp(binding),
      allow_cloud_mcp: this.stateDb.getEffectiveAllowCloudMcp(binding),
      scratch_root: resolveScratchWorkspacesDir(this.dataDir),
      settings: {
        idle_sleep_seconds: settings.idleSleepSeconds,
        sort_mode: settings.sortMode,
        default_cwd: settings.defaultCwd,
        device_name: settings.deviceName,
        device_color: settings.deviceColor,
        terminal_proxy: proxyConfigToWire(settings.terminalProxy),
      },
    };
  }

  private buildPairedClients() {
    const profileId = this.stateDb.getActiveProfileId();
    if (!profileId) return [];
    return this.stateDb.listPairedClients(profileId).map((r) => ({
      client_pub_key: r.clientPubKey,
      client_label: r.clientLabel,
      platform: r.platform,
      paired_at: r.pairedAt,
      last_seen_at: r.lastSeenAt,
      role: r.role,
      share_id: r.shareId,
      user_id: r.userId,
      user_display_name: r.userDisplayName,
    }));
  }

  private assertWriteAllowed(ctx: RpcContext): CallerIdentity {
    const caller = this.resolveCaller(ctx);
    if (caller.kind === "mcp" || caller.kind === "control_plane") {
      throw mcpForbiddenError("afield.v1.Device");
    }
    return caller;
  }

  private assertOwnerWriteAllowed(ctx: RpcContext, methodName: string): CallerIdentity {
    const caller = this.assertWriteAllowed(ctx);
    if (caller.role === "collaborator") {
      throw collaboratorForbiddenError("afield.v1.Device", methodName);
    }
    return caller;
  }

  private assertClientOrMcpAllowed(ctx: RpcContext): CallerIdentity {
    const caller = this.resolveCaller(ctx);
    if (caller.kind === "control_plane") {
      throw mcpForbiddenError("afield.v1.Device");
    }
    return caller;
  }

  @query({
    description:
      "Return device identity, platform metadata, active mode, MCP policy, and global settings.",
    output: DeviceInfoSchema,
  })
  async info(_ctx: RpcContext) {
    return this.buildInfo();
  }

  @mutates({
    description:
      "Update device global settings such as idle sleep duration, list sort mode, default working directory, local device name, indicator color, and terminal proxy policy.",
    idempotent: true,
    input: {
      idle_sleep_seconds: z.number().int().nonnegative().nullable().optional(),
      sort_mode: SortModeSchema.optional(),
      default_cwd: z.string().nullable().optional(),
      device_name: z.string().trim().min(1).max(120).nullable().optional(),
      device_color: z.string().trim().regex(/^[a-z0-9_-]{1,32}$/).nullable().optional(),
      terminal_proxy: TerminalProxySettingsInputSchema.nullable().optional(),
    },
    output: DeviceSettingsSchema,
  })
  async update_settings(
    idle_sleep_seconds: number | null | undefined,
    sort_mode: SortMode | undefined,
    default_cwd: string | null | undefined,
    device_name: string | null | undefined,
    device_color: string | null | undefined,
    terminal_proxy: z.infer<typeof TerminalProxySettingsInputSchema> | null | undefined,
    ctx: RpcContext,
  ) {
    this.assertWriteAllowed(ctx);
    try {
      const prev = this.stateDb.getSettings();
      const normalizedCwd =
        default_cwd === undefined
          ? undefined
          : default_cwd === null || default_cwd.trim() === ""
            ? null
            : resolveUserPath(default_cwd);
      let normalizedTerminalProxy: ProxyConfig | undefined = undefined;
      if (terminal_proxy !== undefined) {
        if (terminal_proxy === null) {
          normalizedTerminalProxy = { ...DEFAULT_PROXY_CONFIG };
        } else {
          try {
            normalizedTerminalProxy = validateProxyConfigInput(terminal_proxy);
          } catch (err) {
            throw new MeshCallError(
              "invalid_argument",
              err instanceof Error ? err.message : "Invalid terminal proxy settings",
              { retryable: false, details: { field: "terminal_proxy", reason: "invalid_proxy" } },
            );
          }
        }
      }
      const updated = this.stateDb.updateSettings({
        ...(idle_sleep_seconds !== undefined ? { idleSleepSeconds: idle_sleep_seconds } : {}),
        ...(sort_mode !== undefined ? { sortMode: sort_mode } : {}),
        ...(normalizedCwd !== undefined ? { defaultCwd: normalizedCwd } : {}),
        ...(device_name !== undefined ? { deviceName: device_name } : {}),
        ...(device_color !== undefined ? { deviceColor: device_color } : {}),
        ...(normalizedTerminalProxy !== undefined ? { terminalProxy: normalizedTerminalProxy } : {}),
      });
      this.notifySettingsChanged();
      if (this.onSettingsChanged) {
        await this.onSettingsChanged({
          deviceNameChanged: device_name !== undefined && updated.deviceName !== prev.deviceName,
          deviceColorChanged: device_color !== undefined && updated.deviceColor !== prev.deviceColor,
        });
      }
      return {
        idle_sleep_seconds: updated.idleSleepSeconds,
        sort_mode: updated.sortMode,
        default_cwd: updated.defaultCwd,
        device_name: updated.deviceName,
        device_color: updated.deviceColor,
        terminal_proxy: proxyConfigToWire(updated.terminalProxy),
      };
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @query({
    description:
      "List device projects ordered by pinned status and either recent activity or manual fractional sort keys.",
    input: {
      include_archived: z.boolean().optional(),
      sort_mode: SortModeSchema.optional(),
    },
    output: ProjectsListResponseSchema,
  })
  async list_projects(
    include_archived: boolean | undefined,
    sort_mode: SortMode | undefined,
    _ctx: RpcContext,
  ) {
    const projects = this.stateDb.listProjects({
      ...(include_archived !== undefined ? { includeArchived: include_archived } : {}),
      ...(sort_mode !== undefined ? { sortMode: sort_mode } : {}),
    });
    return { projects };
  }

  @mutates({
    description:
      "Register or retrieve the persistent project entity corresponding to a normalized absolute directory path.",
    idempotent: true,
    input: {
      cwd: z.string().min(1),
      name: z.string().optional(),
    },
    output: ProjectRecordSchema,
  })
  async ensure_project(cwd: string, name: string | undefined, ctx: RpcContext) {
    this.assertWriteAllowed(ctx);
    try {
      const resolved = canonicalizePath(resolveUserPath(cwd));
      const record = this.stateDb.ensureProjectForCwd(resolved, name, { unarchive: true, manual: true });
      this.notifyProjectsChanged();
      if (this.onProjectsChanged) {
        await this.onProjectsChanged();
      }
      return record;
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @mutates({
    description: "Update a project's display name, pinned status, or archived state.",
    idempotent: true,
    input: {
      id: z.string().min(1),
      name: z.string().optional(),
      pinned: z.boolean().optional(),
      archived: z.boolean().optional(),
    },
    output: ProjectRecordSchema,
  })
  async update_project(
    id: string,
    name: string | undefined,
    pinned: boolean | undefined,
    archived: boolean | undefined,
    ctx: RpcContext,
  ) {
    this.assertWriteAllowed(ctx);
    const updated = this.stateDb.updateProject(id, {
      ...(name !== undefined ? { name } : {}),
      ...(pinned !== undefined ? { pinned } : {}),
      ...(archived !== undefined ? { archived } : {}),
    });
    if (!updated) {
      throw new MeshCallError("not_found", `Project not found: ${id}`, {
        retryable: false,
        details: { reason: "project_not_found", id },
      });
    }
    this.notifyProjectsChanged();
    if (this.onProjectsChanged) {
      await this.onProjectsChanged();
    }
    return updated;
  }

  @mutates({
    description:
      "Reorder a project within its pinned or unpinned partition using fractional indexing between prev_id and next_id.",
    idempotent: true,
    input: {
      id: z.string().min(1),
      prev_id: z.string().min(1).nullable().optional(),
      next_id: z.string().min(1).nullable().optional(),
    },
    output: ProjectRecordSchema,
  })
  async reorder_project(
    id: string,
    prev_id: string | null | undefined,
    next_id: string | null | undefined,
    ctx: RpcContext,
  ) {
    this.assertWriteAllowed(ctx);
    try {
      const updated = this.stateDb.reorderProject(id, prev_id ?? null, next_id ?? null);
      if (!updated) {
        throw new MeshCallError("not_found", `Project not found: ${id}`, {
          retryable: false,
          details: { reason: "project_not_found", id },
        });
      }
      let sortFlipped = false;
      if (!updated.pinned && this.stateDb.getSettings().sortMode === "recent") {
        this.stateDb.updateSettings({ sortMode: "manual" }, { markCloudSync: false });
        sortFlipped = true;
      }
      this.notifyProjectsChanged();
      if (sortFlipped) {
        this.notifySettingsChanged();
        if (this.onSettingsChanged) {
          await this.onSettingsChanged({});
        }
      }
      if (this.onProjectsChanged) {
        await this.onProjectsChanged();
      }
      return updated;
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @mutates({
    description: "Permanently delete a project record from device state.",
    destructive: true,
    input: {
      id: z.string().min(1),
    },
    output: DeleteProjectResponseSchema,
  })
  async delete_project(id: string, ctx: RpcContext) {
    this.assertWriteAllowed(ctx);
    const deleted = this.stateDb.deleteProject(id);
    if (deleted) {
      this.notifyProjectsChanged();
      if (this.onProjectsChanged) {
        await this.onProjectsChanged();
      }
    }
    return { id, deleted };
  }

  @mutates({
    description: "Pin or unpin a workbench session in local device state.",
    idempotent: true,
    input: {
      session_id: z.string().min(1),
      pinned: z.boolean(),
    },
    output: WorkbenchSessionMetaSchema,
  })
  async set_session_pinned(session_id: string, pinned: boolean, ctx: RpcContext) {
    this.assertWriteAllowed(ctx);
    const updated = this.stateDb.updateSessionMeta(session_id, { pinned });
    if (!updated) {
      throw new MeshCallError("not_found", `Session not found: ${session_id}`, {
        retryable: false,
        details: { reason: "session_not_found", session_id },
      });
    }
    if (this.onSessionMetaChanged) {
      await this.onSessionMetaChanged(session_id);
    }
    return updated;
  }

  @mutates({
    description:
      "Reorder a workbench session within its pinned or unpinned partition using fractional indexing between prev_id and next_id.",
    idempotent: true,
    input: {
      session_id: z.string().min(1),
      prev_id: z.string().min(1).nullable().optional(),
      next_id: z.string().min(1).nullable().optional(),
    },
    output: WorkbenchSessionMetaSchema,
  })
  async reorder_session(
    session_id: string,
    prev_id: string | null | undefined,
    next_id: string | null | undefined,
    ctx: RpcContext,
  ) {
    this.assertWriteAllowed(ctx);
    try {
      const updated = this.stateDb.reorderSession(session_id, prev_id ?? null, next_id ?? null);
      if (!updated) {
        throw new MeshCallError("not_found", `Session not found: ${session_id}`, {
          retryable: false,
          details: { reason: "session_not_found", session_id },
        });
      }
      if (!updated.pinned && this.stateDb.getSettings().sortMode === "recent") {
        this.stateDb.updateSettings({ sortMode: "manual" }, { markCloudSync: false });
        this.notifySettingsChanged();
        if (this.onSettingsChanged) {
          await this.onSettingsChanged({});
        }
      }
      if (this.onSessionMetaChanged) {
        await this.onSessionMetaChanged(session_id);
      }
      return updated;
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @mutates({
    description:
      "Mark a workbench session as read (or explicitly toggle its unread badge) in local device state.",
    idempotent: true,
    input: {
      session_id: z.string().min(1),
      unread: z.boolean().optional(),
    },
    output: WorkbenchSessionMetaSchema,
  })
  async mark_session_read(session_id: string, unread: boolean | undefined, ctx: RpcContext) {
    this.assertWriteAllowed(ctx);
    const updated = this.stateDb.updateSessionMeta(session_id, { unread: unread ?? false });
    if (!updated) {
      throw new MeshCallError("not_found", `Session not found: ${session_id}`, {
        retryable: false,
        details: { reason: "session_not_found", session_id },
      });
    }
    if (this.onSessionMetaChanged) {
      await this.onSessionMetaChanged(session_id);
    }
    return updated;
  }

  @mutates({
    description:
      "Replace the conversation side panel's synced tab list in local device state (legacy whole-layout fallback; active focus stays client-local).",
    idempotent: true,
    input: {
      session_id: z.string().min(1),
      layout: SessionLayoutSchema,
    },
    output: WorkbenchSessionMetaSchema,
  })
  async set_session_layout(session_id: string, layout: SessionLayout, ctx: RpcContext) {
    this.assertWriteAllowed(ctx);
    const existing = this.stateDb.getSessionMeta(session_id);
    if (!existing) {
      throw new MeshCallError("not_found", `Session not found: ${session_id}`, {
        retryable: false,
        details: { reason: "session_not_found", session_id },
      });
    }
    const nextRevision = (existing.layout?.revision ?? 0) + 1;
    const updated = this.stateDb.updateSessionMeta(session_id, {
      layout: sanitizeSessionLayout(layout, nextRevision),
    });
    if (!updated) {
      throw new MeshCallError("not_found", `Session not found: ${session_id}`, {
        retryable: false,
        details: { reason: "session_not_found", session_id },
      });
    }
    if (this.onSessionMetaChanged) {
      await this.onSessionMetaChanged(session_id);
    }
    return updated;
  }

  @mutates({
    description:
      "Atomically open (or deduplicate / replace in place) a conversation side-panel tab on the device and broadcast the updated tab list to all watching clients.",
    idempotent: true,
    input: {
      session_id: z.string().min(1),
      tab: SessionLayoutTabSchema,
      insert_after_id: z.string().min(1).optional(),
      index: z.number().int().min(0).optional(),
      replace_tab_id: z.string().min(1).optional(),
    },
    output: WorkbenchSessionMetaSchema,
  })
  async open_session_tab(
    session_id: string,
    tab: SessionLayoutTab,
    insert_after_id: string | undefined,
    index: number | undefined,
    replace_tab_id: string | undefined,
    ctx: RpcContext,
  ) {
    this.assertWriteAllowed(ctx);
    const existing = this.stateDb.getSessionMeta(session_id);
    if (!existing) {
      throw new MeshCallError("not_found", `Session not found: ${session_id}`, {
        retryable: false,
        details: { reason: "session_not_found", session_id },
      });
    }
    const nextLayout = applyOpenSessionTab(existing.layout, {
      tab,
      ...(insert_after_id !== undefined ? { insertAfterId: insert_after_id } : {}),
      ...(index !== undefined ? { index } : {}),
      ...(replace_tab_id !== undefined ? { replaceTabId: replace_tab_id } : {}),
    });
    const updated = this.stateDb.updateSessionMeta(session_id, { layout: nextLayout });
    if (!updated) {
      throw new MeshCallError("not_found", `Session not found: ${session_id}`, {
        retryable: false,
        details: { reason: "session_not_found", session_id },
      });
    }
    if (this.onSessionMetaChanged) {
      await this.onSessionMetaChanged(session_id);
    }
    return updated;
  }

  @mutates({
    description:
      "Atomically update one side-panel tab's reconstruction metadata (kind, terminal_id, path, subagent_id, url, title) and broadcast to all watching clients.",
    idempotent: true,
    input: {
      session_id: z.string().min(1),
      tab_id: z.string().min(1),
      patch: SessionLayoutTabPatchSchema,
    },
    output: WorkbenchSessionMetaSchema,
  })
  async update_session_tab(session_id: string, tab_id: string, patch: SessionLayoutTabPatch, ctx: RpcContext) {
    this.assertWriteAllowed(ctx);
    const existing = this.stateDb.getSessionMeta(session_id);
    if (!existing) {
      throw new MeshCallError("not_found", `Session not found: ${session_id}`, {
        retryable: false,
        details: { reason: "session_not_found", session_id },
      });
    }
    const nextLayout = applyUpdateSessionTab(existing.layout, tab_id, patch);
    const updated = this.stateDb.updateSessionMeta(session_id, { layout: nextLayout });
    if (!updated) {
      throw new MeshCallError("not_found", `Session not found: ${session_id}`, {
        retryable: false,
        details: { reason: "session_not_found", session_id },
      });
    }
    if (this.onSessionMetaChanged) {
      await this.onSessionMetaChanged(session_id);
    }
    return updated;
  }

  @mutates({
    description:
      "Atomically close one or more conversation side-panel tabs on the device and broadcast the updated tab list to all watching clients.",
    idempotent: true,
    input: {
      session_id: z.string().min(1),
      tab_ids: z.array(z.string().min(1)).min(1),
    },
    output: WorkbenchSessionMetaSchema,
  })
  async close_session_tabs(session_id: string, tab_ids: string[], ctx: RpcContext) {
    this.assertWriteAllowed(ctx);
    const existing = this.stateDb.getSessionMeta(session_id);
    if (!existing) {
      throw new MeshCallError("not_found", `Session not found: ${session_id}`, {
        retryable: false,
        details: { reason: "session_not_found", session_id },
      });
    }
    const nextLayout = applyCloseSessionTabs(existing.layout, tab_ids);
    const updated = this.stateDb.updateSessionMeta(session_id, { layout: nextLayout });
    if (!updated) {
      throw new MeshCallError("not_found", `Session not found: ${session_id}`, {
        retryable: false,
        details: { reason: "session_not_found", session_id },
      });
    }
    if (this.onSessionMetaChanged) {
      await this.onSessionMetaChanged(session_id);
    }
    return updated;
  }

  @mutates({
    description:
      "Atomically reorder conversation side-panel tabs on the device while preserving any concurrently opened tabs, and broadcast to all watching clients.",
    idempotent: true,
    input: {
      session_id: z.string().min(1),
      ordered_tab_ids: z.array(z.string().min(1)),
    },
    output: WorkbenchSessionMetaSchema,
  })
  async reorder_session_tabs(session_id: string, ordered_tab_ids: string[], ctx: RpcContext) {
    this.assertWriteAllowed(ctx);
    const existing = this.stateDb.getSessionMeta(session_id);
    if (!existing) {
      throw new MeshCallError("not_found", `Session not found: ${session_id}`, {
        retryable: false,
        details: { reason: "session_not_found", session_id },
      });
    }
    const nextLayout = applyReorderSessionTabs(existing.layout, ordered_tab_ids);
    const updated = this.stateDb.updateSessionMeta(session_id, { layout: nextLayout });
    if (!updated) {
      throw new MeshCallError("not_found", `Session not found: ${session_id}`, {
        retryable: false,
        details: { reason: "session_not_found", session_id },
      });
    }
    if (this.onSessionMetaChanged) {
      await this.onSessionMetaChanged(session_id);
    }
    return updated;
  }

  @mutates({
    description:
      "Rename a workbench session. The new title is stored in Afield; `also_agent` (the default) additionally asks the agent to rename the conversation, falling back to Afield-only when it cannot.",
    idempotent: true,
    input: {
      session_id: z.string().min(1),
      title: z.string().min(1),
      also_agent: z.boolean().optional(),
    },
    output: WorkbenchSessionMetaSchema,
  })
  async rename_session(session_id: string, title: string, also_agent: boolean | undefined, ctx: RpcContext) {
    this.assertWriteAllowed(ctx);
    const trimmed = title.trim();
    if (!trimmed) {
      throw new MeshCallError("invalid_argument", "Session title cannot be empty", { retryable: false });
    }
    if (this.onSessionRename) {
      await this.onSessionRename(session_id, trimmed, also_agent ?? true);
    } else {
      this.stateDb.setSessionCustomTitle(session_id, trimmed);
    }
    const updated = this.stateDb.getSessionMeta(session_id);
    if (!updated) {
      throw new MeshCallError("not_found", `Session not found: ${session_id}`, {
        retryable: false,
        details: { reason: "session_not_found", session_id },
      });
    }
    if (this.onSessionMetaChanged) {
      await this.onSessionMetaChanged(session_id);
    }
    return updated;
  }

  @mutates({
    description:
      "Move a workbench session into or out of the archived group. Afield's archive is metadata only; `also_agent` additionally runs the agent's own archive action when the live session offers one.",
    idempotent: true,
    input: {
      session_id: z.string().min(1),
      archived: z.boolean(),
      also_agent: z.boolean().optional(),
    },
    output: WorkbenchSessionMetaSchema,
  })
  async set_session_archived(
    session_id: string,
    archived: boolean,
    also_agent: boolean | undefined,
    ctx: RpcContext,
  ) {
    this.assertWriteAllowed(ctx);
    if (this.onSessionArchive) {
      await this.onSessionArchive(session_id, archived, also_agent ?? false);
    } else {
      this.stateDb.updateSessionMeta(session_id, { archived });
    }
    const updated = this.stateDb.getSessionMeta(session_id);
    if (!updated) {
      throw new MeshCallError("not_found", `Session not found: ${session_id}`, {
        retryable: false,
        details: { reason: "session_not_found", session_id },
      });
    }
    if (this.onSessionMetaChanged) {
      await this.onSessionMetaChanged(session_id);
    }
    return updated;
  }

  @query({
    description: "List files and subdirectories in a directory on this device.",
    input: {
      dir_path: z.string().min(1),
      show_hidden: z.boolean().optional(),
    },
    output: FsListResponseSchema,
  })
  async fs_list(dir_path: string, show_hidden: boolean | undefined, _ctx: RpcContext) {
    try {
      return await fsList(dir_path, { showHidden: show_hidden ?? false });
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @query({
    description:
      "Search this device for files and directories whose name contains the query, under a directory (bounded depth and result count; heavy folders such as node_modules and .git are skipped).",
    input: {
      cwd: z.string().min(1),
      query: z.string().min(1),
      max_results: z.number().int().positive().optional(),
    },
    output: FsSearchResponseSchema,
  })
  async fs_search(
    cwd: string,
    query: string,
    max_results: number | undefined,
    _ctx: RpcContext,
  ) {
    try {
      return await fsSearch(cwd, query, { maxResults: max_results });
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @query({
    description:
      "Inspect basic metadata (type, size, mtime, and optional streaming SHA-256) for a path on this device without returning its contents.",
    input: {
      file_path: z.string().min(1),
      include_sha256: z.boolean().optional(),
    },
    output: FsStatResponseSchema,
  })
  async fs_stat(file_path: string, include_sha256: boolean | undefined, _ctx: RpcContext) {
    try {
      return await fsStat(file_path, { includeSha256: include_sha256 === true });
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @query({
    description:
      "Read a regular file on this device (capped at 5 MiB per chunk, supporting offset_bytes for chunked downloads), returning UTF-8 text or base64 for binary files.",
    input: {
      file_path: z.string().min(1),
      max_bytes: z.number().int().positive().optional(),
      offset_bytes: z.number().int().nonnegative().optional(),
    },
    output: FsReadResponseSchema,
  })
  async fs_read(
    file_path: string,
    max_bytes: number | undefined,
    offset_bytes: number | undefined,
    _ctx: RpcContext,
  ) {
    try {
      return await fsRead(file_path, max_bytes, offset_bytes);
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @mutates({
    description:
      "Atomically write UTF-8 or base64 content to a file path on this device. Optional if_match enforces create-only (\"\") or sha256 optimistic concurrency.",
    input: {
      file_path: z.string().min(1),
      content: z.string(),
      encoding: z.enum(["utf8", "base64"]).optional(),
      if_match: z.string().optional(),
    },
    output: FsWriteResponseSchema,
  })
  async fs_write(
    file_path: string,
    content: string,
    encoding: "utf8" | "base64" | undefined,
    if_match: string | undefined,
    ctx: RpcContext,
  ) {
    this.assertClientOrMcpAllowed(ctx);
    try {
      return await fsWrite(
        file_path,
        content,
        encoding ?? "utf8",
        if_match !== undefined ? { ifMatch: if_match } : {},
      );
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @mutates({
    description: "Create a directory (and any missing parents) on this device.",
    input: {
      path: z.string().min(1),
    },
    output: FsMkdirResponseSchema,
  })
  async fs_mkdir(path: string, ctx: RpcContext) {
    this.assertClientOrMcpAllowed(ctx);
    try {
      return await fsMkdir(path);
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @mutates({
    description:
      "Move or rename a file or directory on this device. The destination must not exist.",
    input: {
      path: z.string().min(1),
      destination: z.string().min(1),
    },
    output: FsMoveResponseSchema,
  })
  async fs_move(path: string, destination: string, ctx: RpcContext) {
    this.assertClientOrMcpAllowed(ctx);
    try {
      return await fsMove(path, destination);
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @mutates({
    description:
      "Move a path under a workspace root into that root's .trash batch folder (with a restorable manifest).",
    input: {
      root: z.string().min(1),
      path: z.string().min(1),
    },
    output: FsTrashResponseSchema,
  })
  async fs_trash(root: string, path: string, ctx: RpcContext) {
    this.assertClientOrMcpAllowed(ctx);
    try {
      return await fsTrash(root, path);
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @mutates({
    description: "Permanently delete a file or directory; only paths inside a .trash folder are allowed.",
    input: {
      path: z.string().min(1),
    },
    output: FsDeleteResponseSchema,
  })
  async fs_delete(path: string, ctx: RpcContext) {
    this.assertClientOrMcpAllowed(ctx);
    try {
      return await fsDelete(path);
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @mutates({
    description:
      "Append one sequential upload chunk (base64, up to 512 KiB decoded) to a file on this device; offset 0 creates or (with overwrite) restarts it.",
    input: {
      path: z.string().min(1),
      offset_bytes: z.number().int().nonnegative(),
      data_base64: z.string(),
      eof: z.boolean(),
      overwrite: z.boolean().optional(),
    },
    output: FsUploadResponseSchema,
  })
  async fs_upload(
    path: string,
    offset_bytes: number,
    data_base64: string,
    eof: boolean,
    overwrite: boolean | undefined,
    ctx: RpcContext,
  ) {
    this.assertClientOrMcpAllowed(ctx);
    try {
      return await fsUpload(path, offset_bytes, data_base64, eof, overwrite ?? false);
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @query({
    description:
      "Walk a directory tree on this device with optional extension filtering, file cap, hidden skipping, wiki-link extraction and directory rows.",
    input: {
      path: z.string().min(1),
      extensions: z.array(z.string()).optional(),
      max_files: z.number().int().positive().optional(),
      skip_hidden: z.boolean().optional(),
      include_links: z.boolean().optional(),
      include_dirs: z.boolean().optional(),
    },
    output: FsWalkResponseSchema,
  })
  async fs_walk(
    path: string,
    extensions: string[] | undefined,
    max_files: number | undefined,
    skip_hidden: boolean | undefined,
    include_links: boolean | undefined,
    include_dirs: boolean | undefined,
    ctx: RpcContext,
  ) {
    this.assertClientOrMcpAllowed(ctx);
    try {
      return await fsWalk(path, {
        ...(extensions !== undefined ? { extensions } : {}),
        ...(max_files !== undefined ? { maxFiles: max_files } : {}),
        ...(skip_hidden !== undefined ? { skipHidden: skip_hidden } : {}),
        ...(include_links !== undefined ? { includeLinks: include_links } : {}),
        ...(include_dirs !== undefined ? { includeDirs: include_dirs } : {}),
      });
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @stream({
    description:
      "Watch a directory tree for filesystem changes and emit debounced batches of relative paths (or a resync hint when the change set is too large); hidden names, .trash and node_modules are ignored.",
    input: {
      path: z.string().min(1),
    },
    output: FsWatchEventSchema,
  })
  async *fs_watch(path: string, ctx: RpcContext): AsyncIterable<WikiWatchEvent> {
    this.assertClientOrMcpAllowed(ctx);
    if (ctx.signal.aborted) return;
    const MAX_FS_WATCH_QUEUE = 256;
    const queue: WikiWatchEvent[] = [];
    let closed = false;
    let notify: (() => void) | null = null;
    const wake = () => {
      const fn = notify;
      notify = null;
      fn?.();
    };
    const onAbort = () => {
      closed = true;
      wake();
    };
    ctx.signal.addEventListener("abort", onAbort, { once: true });
    const session = new WikiWatchSession(path, (event) => {
      if (closed) return;
      if (queue.length >= MAX_FS_WATCH_QUEUE) {
        queue.length = 0;
        queue.push({
          kind: "resync",
          paths: [],
          count: 0,
          at: new Date().toISOString(),
        });
      } else {
        queue.push(event);
      }
      wake();
    });
    try {
      try {
        await session.start();
      } catch (err) {
        throw toDeviceMeshCallError(err);
      }
      while (true) {
        while (queue.length > 0) {
          if (ctx.signal.aborted) return;
          yield queue.shift()!;
        }
        if (closed || ctx.signal.aborted) return;
        await new Promise<void>((resolve) => {
          notify = resolve;
        });
      }
    } finally {
      closed = true;
      session.stop();
      ctx.signal.removeEventListener("abort", onAbort);
    }
  }

  @query({
    description:
      "Full-text search markdown notes under a directory using a connector-local index (FTS5 trigram + segmented Chinese + LIKE fallback for short queries); snippets wrap the first match in <mark>.",
    input: {
      path: z.string().min(1),
      query: z.string().min(1),
      folder: z.string().optional(),
      limit: z.number().int().positive().optional(),
      offset: z.number().int().nonnegative().optional(),
      snippet_chars: z.number().int().positive().optional(),
      mode: z.enum(["all", "any", "phrase"]).optional(),
    },
    output: FsSearchContentResponseSchema,
  })
  async fs_search_content(
    path: string,
    query: string,
    folder: string | undefined,
    limit: number | undefined,
    offset: number | undefined,
    snippet_chars: number | undefined,
    mode: WikiSearchMode | undefined,
    ctx: RpcContext,
  ) {
    this.assertClientOrMcpAllowed(ctx);
    try {
      return searchWikiNotes({
        root: path,
        dataDir: this.dataDir,
        query,
        ...(folder !== undefined ? { folder } : {}),
        ...(limit !== undefined ? { limit } : {}),
        ...(offset !== undefined ? { offset } : {}),
        ...(snippet_chars !== undefined ? { snippetChars: snippet_chars } : {}),
        ...(mode !== undefined ? { mode } : {}),
      });
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @query({
    description: "Inspect Git branch, tracking status, and working tree changes for a directory.",
    input: {
      cwd: z.string().min(1),
    },
    output: GitStatusResponseSchema,
  })
  async git_status(cwd: string, _ctx: RpcContext) {
    try {
      return await gitStatus(cwd);
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @query({
    description:
      "Return a bounded unified Git diff for a repository, optionally scoped to a single file path or staged changes.",
    input: {
      cwd: z.string().min(1),
      file_path: z.string().min(1).optional(),
      staged: z.boolean().optional(),
    },
    output: GitDiffResponseSchema,
  })
  async git_diff(
    cwd: string,
    file_path: string | undefined,
    staged: boolean | undefined,
    _ctx: RpcContext,
  ) {
    try {
      return await gitDiff(cwd, {
        ...(file_path !== undefined ? { filePath: file_path } : {}),
        ...(staged !== undefined ? { staged } : {}),
      });
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @query({
    description:
      "Read-only Changes data for a session workspace: the branch diff (scope=branch, the default; worktree or head vs base, with untracked files, plus the session's edits outside the repository and a timeline reconstruction for non-git workspaces), one commit's own diff (scope=commit) or one turn's own edits (scope=turn). The repository is resolved from the session cwd (session_id) or root.",
    input: {
      session_id: z.string().min(1).optional(),
      root: z.string().min(1).optional(),
      scope: z.enum(["branch", "commit", "turn"]).optional(),
      base: z.string().optional(),
      head: z.string().optional(),
      commit: z.string().optional(),
      turn: z.string().optional(),
      max_bytes: z.number().int().positive().optional(),
      max_files: z.number().int().positive().optional(),
    },
    output: ChangesResponseSchema,
  })
  async get_changes(
    session_id: string | undefined,
    root: string | undefined,
    scope: "branch" | "commit" | "turn" | undefined,
    base: string | undefined,
    head: string | undefined,
    commit: string | undefined,
    turn: string | undefined,
    max_bytes: number | undefined,
    max_files: number | undefined,
    _ctx: RpcContext,
  ) {
    try {
      return await getChanges(
        { session_id, root, scope, base, head, commit, turn, max_bytes, max_files },
        this.changesHost(),
        this.changesCall(_ctx),
      );
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @query({
    description:
      "What the Changes sheet's scope menu can offer for a session workspace: ready-made base/head pairs (all / own edits / pushed commits), the branch's commits for scope=commit, and the session's turns with file changes for scope=turn.",
    input: {
      session_id: z.string().min(1).optional(),
      root: z.string().min(1).optional(),
    },
    output: ChangeScopesResponseSchema,
  })
  async get_change_scopes(
    session_id: string | undefined,
    root: string | undefined,
    _ctx: RpcContext,
  ) {
    try {
      return await getChangeScopes({ session_id, root }, this.changesHost(), this.changesCall(_ctx));
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @mutates({
    description:
      "Attach a paired phone's Phone Bridge over a bidirectional stream. The phone sends hello/ready/data/error/close/ping/pong input frames and receives registered/open/data/close/error/ping/pong output frames; the connector relays them to its loopback iCTRL listener. Owner-only; only port 8200 is allowed; disabled by default.",
    reason:
      "Phone Bridge relays raw iCTRL TCP bytes between the connector and the paired phone; one owner-only duplex stream carries the logical frames of every local bridge instead of a server relay.",
    destructive: false,
    input: {
      port: z.literal(8200).optional(),
      purpose: z.string().max(64).optional(),
    },
    streamInput: PhoneToConnectorFrameSchema,
    streamOutput: ConnectorToPhoneFrameSchema,
  })
  async phone_attach(
    port: number | undefined,
    purpose: string | undefined,
    channel: DuplexChannel<PhoneToConnectorFrame, ConnectorToPhoneFrame>,
    ctx: RpcContext,
  ): Promise<void> {
    this.assertOwnerWriteAllowed(ctx, "phone_attach");
    if (!this.phoneBridge) {
      throw new MeshCallError("failed_precondition", "Phone Bridge is disabled on this connector", {
        retryable: false,
        details: { reason: "phone_bridge_disabled" },
      });
    }
    await this.phoneBridge.attach(
      {
        ...(port !== undefined ? { port } : {}),
        ...(purpose !== undefined ? { purpose } : {}),
      },
      channel,
      { ...(ctx.signal ? { signal: ctx.signal } : {}) },
    );
  }

  private changesHost(): ChangesHost {
    return {
      ...(this.resolveSessionCwdFn ? { resolveSessionCwd: this.resolveSessionCwdFn } : {}),
      ...(this.readSessionChangeRowsFn ? { readSessionChangeRows: this.readSessionChangeRowsFn } : {}),
    };
  }

  private changesCall(ctx: RpcContext): ChangesCallContext {
    const remaining = ctx.remainingMs();
    return { signal: ctx.signal, ...(remaining !== null ? { deadlineAt: Date.now() + remaining } : {}) };
  }

  @mutates({
    description:
      "Save a base64-encoded attachment (up to 10 MiB decoded) with 0600 permissions inside <cwd>/.afield/attachments when cwd is given, or under the Connector data directory.",
    input: {
      filename: z.string().min(1),
      data_base64: z.string(),
      session_id: z.string().min(1).optional(),
      cwd: z.string().min(1).optional(),
    },
    output: SavedFileResponseSchema,
  })
  async save_attachment(
    filename: string,
    data_base64: string,
    session_id: string | undefined,
    cwd: string | undefined,
    ctx: RpcContext,
  ) {
    this.assertWriteAllowed(ctx);
    try {
      return await saveAttachment(this.dataDir, {
        filename,
        dataBase64: data_base64,
        ...(session_id !== undefined ? { sessionId: session_id } : {}),
        ...(cwd !== undefined ? { cwd } : {}),
      });
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @mutates({
    description:
      "Download a file from a cloud drive URL, optionally decrypt AES-256-GCM and verify SHA-256, and save with 0600 permissions under transfers.",
    destructive: false,
    input: {
      download_url: z.string().min(1),
      filename: z.string().min(1),
      sha256_hex: z.string().optional(),
      aes_gcm_key_base64url: z.string().optional(),
      iv_base64url: z.string().optional(),
      aad: z.string().optional(),
    },
    output: SavedFileResponseSchema,
  })
  async fetch_drive_file(
    download_url: string,
    filename: string,
    sha256_hex: string | undefined,
    aes_gcm_key_base64url: string | undefined,
    iv_base64url: string | undefined,
    aad: string | undefined,
    ctx: RpcContext,
  ) {
    this.assertWriteAllowed(ctx);
    try {
      return await fetchDriveFile(this.dataDir, {
        downloadUrl: download_url,
        filename,
        ...(sha256_hex !== undefined ? { sha256Hex: sha256_hex } : {}),
        ...(aes_gcm_key_base64url !== undefined
          ? { aesGcmKeyBase64Url: aes_gcm_key_base64url }
          : {}),
        ...(iv_base64url !== undefined ? { ivBase64Url: iv_base64url } : {}),
        ...(aad !== undefined ? { aad } : {}),
        signal: ctx.signal,
        ...(this.fetchImpl !== undefined ? { fetchImpl: this.fetchImpl } : {}),
      });
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @mutates({
    description:
      "Upload a local regular file directly to a presigned cloud drive PUT URL and return its size, SHA-256, and ETag.",
    destructive: false,
    input: {
      file_path: z.string().min(1),
      upload_url: z.string().min(1),
      headers: z.record(z.string(), z.string()).optional(),
      file_id: z.string().min(1).max(128).optional(),
      expected_sha256: z.string().regex(/^[0-9a-f]{64}$/i).optional(),
    },
    output: PushedDriveFileResponseSchema,
  })
  async push_drive_file(
    file_path: string,
    upload_url: string,
    headers: Record<string, string> | undefined,
    file_id: string | undefined,
    expected_sha256: string | undefined,
    ctx: RpcContext,
  ) {
    this.assertClientOrMcpAllowed(ctx);
    const trimmedFileId = typeof file_id === "string" && file_id.trim() ? file_id.trim() : null;
    try {
      return await pushDriveFile({
        filePath: file_path,
        uploadUrl: upload_url,
        ...(headers !== undefined ? { headers } : {}),
        ...(expected_sha256 !== undefined ? { expectedSha256: expected_sha256 } : {}),
        ...(trimmedFileId && this.onDriveUploadProgressFn
          ? {
              onProgress: (progress) => {
                this.onDriveUploadProgressFn?.({
                  fileId: trimmedFileId,
                  transferredBytes: progress.transferredBytes,
                  totalBytes: progress.totalBytes,
                  bytesPerSecond: progress.bytesPerSecond,
                });
              },
            }
          : {}),
        signal: ctx.signal,
        ...(this.fetchImpl !== undefined ? { fetchImpl: this.fetchImpl } : {}),
      });
    } catch (err) {
      throw toDeviceMeshCallError(err);
    }
  }

  @query({
    description: "List paired E2E client public keys authorized for the active device profile.",
    output: PairedClientsListResponseSchema,
  })
  async list_paired_clients(_ctx: RpcContext) {
    const profileId = this.stateDb.getActiveProfileId();
    if (!profileId) {
      return { profile_id: null, clients: [] };
    }
    const records = this.stateDb.listPairedClients(profileId);
    return {
      profile_id: profileId,
      clients: records.map((r) => ({
        client_pub_key: r.clientPubKey,
        client_label: r.clientLabel,
        platform: r.platform,
        paired_at: r.pairedAt,
        last_seen_at: r.lastSeenAt,
        role: r.role,
        share_id: r.shareId,
        user_id: r.userId,
        user_display_name: r.userDisplayName,
      })),
    };
  }

  @mutates({
    description:
      "Revoke a paired E2E client public key from the active profile and notify runtime hooks to sever its live sessions.",
    destructive: true,
    input: {
      client_pub_key: z.string().min(1),
    },
    output: RevokePairedClientResponseSchema,
  })
  async revoke_paired_client(client_pub_key: string, ctx: RpcContext) {
    this.assertWriteAllowed(ctx);
    const profileId = this.stateDb.getActiveProfileId();
    const revoked = profileId
      ? this.stateDb.revokePairedClient(profileId, client_pub_key)
      : false;
    if (this.onRevokeClient) {
      await this.onRevokeClient(client_pub_key, profileId ?? "");
    }
    this.notifyPairedClientsChanged();
    return { client_pub_key, revoked };
  }

  // ── Remote host Desktop updates (owner-only) ───────────────────────────────────────────────────────────────────

  private async dispatchUpdateCommand(action: LocalAdminHostUpdateAction): Promise<DeviceRemoteUpdateState> {
    if (!this.onRemoteUpdateCommandFn) {
      throw new MeshCallError(
        "failed_precondition",
        "Remote updates require Afield Desktop on this device",
        { retryable: false, details: { reason: "remote_update_unsupported" } },
      );
    }
    return await this.onRemoteUpdateCommandFn(action);
  }

  @query({
    description:
      "Read the attached Desktop host's current update state and download progress (owner-only; returns supported=false on standalone CLI devices).",
    output: DeviceRemoteUpdateStateSchema,
  })
  async get_update_state(ctx: RpcContext) {
    this.assertOwnerWriteAllowed(ctx, "get_update_state");
    return this.buildUpdateState();
  }

  @mutates({
    description: "Ask the attached Desktop host to check for application updates (owner-only).",
    idempotent: true,
    output: DeviceRemoteUpdateStateSchema,
  })
  async check_update(ctx: RpcContext) {
    this.assertOwnerWriteAllowed(ctx, "check_update");
    return this.dispatchUpdateCommand("check");
  }

  @mutates({
    description:
      "Trigger a remote update on the attached Desktop host: checks if needed and starts downloading the installer (owner-only).",
    idempotent: true,
    output: DeviceRemoteUpdateStateSchema,
  })
  async start_update(ctx: RpcContext) {
    this.assertOwnerWriteAllowed(ctx, "start_update");
    return this.dispatchUpdateCommand("start");
  }

  @mutates({
    description: "Cancel an in-progress update download on the attached Desktop host (owner-only).",
    idempotent: true,
    output: DeviceRemoteUpdateStateSchema,
  })
  async cancel_update(ctx: RpcContext) {
    this.assertOwnerWriteAllowed(ctx, "cancel_update");
    return this.dispatchUpdateCommand("cancel");
  }

  @mutates({
    description:
      "Restart the attached Desktop host into the already-downloaded latest version (owner-only; responds before the host quits).",
    output: DeviceInstallUpdateResponseSchema,
  })
  async install_update(ctx: RpcContext) {
    this.assertOwnerWriteAllowed(ctx, "install_update");
    const state = await this.dispatchUpdateCommand("install");
    return { accepted: true as const, state };
  }

  @stream({
    description:
      "Stream live device state updates: an initial snapshot of device info, persistent projects, and (for owners) remote update state, followed by coalesced settings_updated, projects_updated, paired_clients_updated, and update_updated events.",
    output: DeviceWatchEventSchema,
  })
  async *watch(ctx: RpcContext) {
    const caller = this.assertWriteAllowed(ctx);
    const isCollaborator = caller.role === "collaborator";
    if (ctx.signal.aborted) return;
    const watcher: DeviceWatcher = {
      settingsDirty: false,
      projectsDirty: false,
      pairedClientsDirty: false,
      updateDirty: false,
      wake: null,
    };
    this.watchers.add(watcher);
    const onAbort = () => {
      const wake = watcher.wake;
      watcher.wake = null;
      wake?.();
    };
    ctx.signal.addEventListener("abort", onAbort, { once: true });
    try {
      yield {
        type: "snapshot" as const,
        info: this.buildInfo(),
        projects: this.stateDb.listProjects({ includeArchived: true }),
        ...(!isCollaborator ? { update: this.buildUpdateState() } : {}),
      };
      while (!ctx.signal.aborted) {
        if (watcher.settingsDirty) {
          watcher.settingsDirty = false;
          yield { type: "settings_updated" as const, info: this.buildInfo() };
          continue;
        }
        if (watcher.projectsDirty) {
          watcher.projectsDirty = false;
          yield {
            type: "projects_updated" as const,
            projects: this.stateDb.listProjects({ includeArchived: true }),
          };
          continue;
        }
        if (watcher.pairedClientsDirty) {
          watcher.pairedClientsDirty = false;
          if (!isCollaborator) {
            yield {
              type: "paired_clients_updated" as const,
              paired_clients: this.buildPairedClients(),
            };
          }
          continue;
        }
        if (watcher.updateDirty) {
          watcher.updateDirty = false;
          if (!isCollaborator) {
            yield {
              type: "update_updated" as const,
              update: this.buildUpdateState(),
            };
          }
          continue;
        }
        await new Promise<void>((resolve) => {
          watcher.wake = resolve;
        });
      }
    } finally {
      this.watchers.delete(watcher);
      ctx.signal.removeEventListener("abort", onAbort);
    }
  }
}
