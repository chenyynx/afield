/**
 * Typed IPC contract between the Electron main process, sandboxed preload (`window.afieldDesktop`),
 * and the bundled `web-v3` workbench (`app://afield/`).
 *
 * Preload (`src/preload/preload.cts`) repeats the IPC channel names verbatim because a sandboxed
 * preload cannot require sibling files; `tests/core-stores-and-bridge.test.ts` enforces exact parity.
 */

import type {
  LocalAdminAccessToken,
  LocalAdminAuthStatus,
  LocalAdminLocalMcpConfig,
  LocalAdminLoginCancelResponse,
  LocalAdminLoginHandoffStart,
  LocalAdminLoginStart,
  LocalAdminLoginState,
  LocalAdminLogoutResponse,
  LocalAdminMcpResponse,
  LocalAdminPairing,
  LocalAdminPairingEvent,
  LocalAdminResolvePairingResponse,
  LocalAdminStatus,
  PairedClientsListResponse,
  RevokePairedClientResponse,
} from "../../generated/local-admin.js";

export type {
  LocalAdminAccessToken,
  LocalAdminAuthStatus,
  LocalAdminLocalMcpConfig,
  LocalAdminLoginCancelResponse,
  LocalAdminLoginHandoffStart,
  LocalAdminLoginStart,
  LocalAdminLoginState,
  LocalAdminLogoutResponse,
  LocalAdminMcpResponse,
  LocalAdminPairing,
  LocalAdminPairingEvent,
  LocalAdminResolvePairingResponse,
  LocalAdminStatus,
  PairedClientsListResponse,
  RevokePairedClientResponse,
};

export const IPC = {
  // OS keychain secrets (E2EE keys, Tokens Anywhere / BYOK secrets)
  secureAvailable: "afield:secure:available",
  secureGet: "afield:secure:get",
  secureSet: "afield:secure:set",
  secureDelete: "afield:secure:delete",
  secureKeychainNoticeState: "afield:secure:keychain-notice-state",
  secureKeychainNoticeAck: "afield:secure:keychain-notice-ack",
  secureKeychainNoticeEvent: "afield:secure:keychain-notice-event",

  // Connector host lifecycle (managed / attached / conflict) & local tunnel push
  connectorGetState: "afield:connector:get-state",
  connectorStart: "afield:connector:start",
  connectorRestart: "afield:connector:restart",
  connectorResolveConflict: "afield:connector:resolve-conflict",
  connectorRefreshLocalConnection: "afield:connector:refresh-local-connection",
  connectorStateEvent: "afield:connector:state-event",
  connectorLocalConnectionEvent: "afield:connector:local-connection-event",

  // SSO account custody & explicit enrollment (delegated to LocalAdmin)
  authStatus: "afield:auth:status",
  authLoginStart: "afield:auth:login-start",
  authLoginHandoffStart: "afield:auth:login-handoff-start",
  authLoginPoll: "afield:auth:login-poll",
  authLoginCancel: "afield:auth:login-cancel",
  authGetAccessToken: "afield:auth:get-access-token",
  authLogout: "afield:auth:logout",
  authEnrollOnline: "afield:auth:enroll-online",
  authGoOnline: "afield:auth:go-online",
  authGoOffline: "afield:auth:go-offline",
  authSwitchMode: "afield:auth:switch-mode",
  authSetMcp: "afield:auth:set-mcp",
  authSetMcpPolicy: "afield:auth:set-mcp-policy",
  authGetLocalMcp: "afield:auth:get-local-mcp",
  authRotateLocalMcpToken: "afield:auth:rotate-local-mcp-token",

  // Cross-device SAS pairing approvals & paired clients (delegated to LocalAdmin)
  pairingsList: "afield:pairings:list",
  pairingsResolve: "afield:pairings:resolve",
  pairingsClientsList: "afield:pairings:clients-list",
  pairingsClientRevoke: "afield:pairings:client-revoke",
  pairingsEvent: "afield:pairings:event",

  // Desktop settings, network allowlists, shell links & deep links
  settingsGet: "afield:settings:get",
  settingsSetControlUrl: "afield:settings:set-control-url",
  settingsUpdate: "afield:settings:update",
  netAllowRemoteOrigin: "afield:net:allow-remote-origin",
  netAllowWsEndpoint: "afield:net:allow-ws-endpoint",
  openExternal: "afield:open-external",
  deepLinkEvent: "afield:deep-link-event",
  deepLinkConsumePending: "afield:deep-link-consume-pending",
  openSettingsEvent: "afield:ui:open-settings",
  systemResumeEvent: "afield:system:resume",
  showContextMenu: "afield:ui:context-menu",

  // Desktop application updates (seamless Generic HTTPS Feed + v2 /healthz fallback)
  updatesGetState: "afield:updates:get-state",
  updatesCheck: "afield:updates:check",
  updatesSyncSession: "afield:updates:sync-session",
  updatesDownload: "afield:updates:download",
  updatesCancel: "afield:updates:cancel",
  updatesInstall: "afield:updates:install",
  updatesIgnore: "afield:updates:ignore",
  updatesOpenDialog: "afield:updates:open-dialog",
  updatesCloseDialog: "afield:updates:close-dialog",
  updatesSetPreferences: "afield:updates:set-preferences",
  updatesStateEvent: "afield:updates:state-event",

  // Native Desktop side browser (Electron WebContentsView pool)
  browserOpen: "afield:browser:open",
  browserGetState: "afield:browser:get-state",
  browserSyncLayout: "afield:browser:sync-layout",
  browserFreeze: "afield:browser:freeze",
  browserGoBack: "afield:browser:go-back",
  browserGoForward: "afield:browser:go-forward",
  browserReload: "afield:browser:reload",
  browserStop: "afield:browser:stop",
  browserToggleDevTools: "afield:browser:toggle-devtools",
  browserClose: "afield:browser:close",
  browserHideAll: "afield:browser:hide-all",
  browserEvent: "afield:browser:event",

  // Desktop factory reset (backup export + full local wipe to first-launch state)
  factoryResetExportBackup: "afield:factory-reset:export-backup",
  factoryResetExecute: "afield:factory-reset:execute",
  factoryResetProgressEvent: "afield:factory-reset:progress-event",

  // One-click CLI PATH installer (`orches` & `afield-connector`) & bundled Agent Skill installer
  cliGetStatus: "afield:cli:get-status",
  cliInstall: "afield:cli:install",
  cliUninstall: "afield:cli:uninstall",
  cliInstallSkill: "afield:cli:install-skill",

  // Local file path inspection & native OS open/reveal actions
  filesStatPath: "afield:files:stat-path",
  filesOpenPath: "afield:files:open-path",
  filesShowInFolder: "afield:files:show-in-folder",
  filesListOpenWithApps: "afield:files:list-open-with-apps",
  filesOpenWith: "afield:files:open-with",
  filesOpenTempPreview: "afield:files:open-temp-preview",

  // Native desktop notifications & Dock / taskbar unread badge
  notificationsShow: "afield:notifications:show",
  notificationsSetBadge: "afield:notifications:set-badge",
} as const;

export type DeviceMode = "normal" | "encrypted";

export type DesktopOwnershipMode =
  | "stopped"
  | "starting"
  | "managed"
  | "attached"
  | "conflict"
  | "error";

export type ConflictAction = "replace" | "retry" | "quit";

export interface DesktopConflictInfo {
  kind: "incompatible_version" | "unresponsive_lock";
  pid?: number;
  foundVersion?: string;
  expectedVersion: string;
  dataDir: string;
  message: string;
}

/** Plain local tunnel (`mtun_...`) to the 7 local business services on `LocalRouter` (no pairing). */
export interface DesktopLocalConnection {
  routerUrl: string;
  httpUrl: string | null;
  credential: string;
  deviceId: string;
  expiresAt: string;
}

export interface DesktopStateSnapshot {
  ownership: DesktopOwnershipMode;
  conflict: DesktopConflictInfo | null;
  status: LocalAdminStatus | null;
  localConnection: DesktopLocalConnection | null;
  pendingPairings: LocalAdminPairing[];
  lastError: string | null;
  dataDir: string;
}

export type DesktopThemeMode = "dark" | "light" | "system";
export type DesktopLocale = "zh-CN" | "en";
export type DesktopKeychainNoticeState = "idle" | "prompting" | "authorizing";

export interface DesktopWindowBounds {
  x?: number;
  y?: number;
  width: number;
  height: number;
  maximized?: boolean;
}

export type DesktopSidebarTranslucencyLevel = 10 | 20 | 30;
export type DesktopSidebarTranslucencyMaterial = "mica" | "acrylic";
export type DesktopProxyMode = "system" | "direct" | "custom";

export interface DesktopSettings {
  controlUrl: string;
  theme?: DesktopThemeMode;
  locale?: DesktopLocale;
  windowBounds?: DesktopWindowBounds;
  localOnlyProfiles?: string[];
  updateAutoDownload?: boolean;
  updateAllowPrerelease?: boolean;
  /** Launch Afield automatically when signing in to the OS. */
  openAtLogin?: boolean;
  /** Start silently in the system tray at OS login without popping up the window. */
  silentLaunch?: boolean;
  /** macOS only: persisted once the user acknowledges the pre-Keychain notice and access succeeds. */
  keychainNoticeAcknowledged?: boolean;
  /** Developer option: expose launching browser DevTools from the system tray and View menu. */
  allowDevTools?: boolean;
  /** Desktop appearance: native translucent sidebar (Windows 11 Mica/Acrylic / macOS under-window vibrancy). Default true. */
  sidebarTranslucency?: boolean;
  /** Sidebar transparency percentage (10 = Subtle, 20 = Balanced, 30 = Airy). Default 20. */
  sidebarTranslucencyLevel?: DesktopSidebarTranslucencyLevel;
  /** Windows 11 only: native DWM backdrop material (`mica` default; `acrylic` optional). */
  sidebarTranslucencyMaterial?: DesktopSidebarTranslucencyMaterial;
  /** Outbound proxy mode for Afield services (login, tunnel, drive, updates — never Agents). Default `system`. */
  serviceProxyMode?: DesktopProxyMode;
  /** Custom proxy URL when `serviceProxyMode === "custom"` (e.g. `http://127.0.0.1:7890` or `socks5://127.0.0.1:1080`). */
  serviceProxyUrl?: string | null;
  /** Comma-separated bypass hosts/suffixes (`NO_PROXY` syntax) for custom service proxy. */
  serviceProxyNoProxy?: string | null;
  /** Runtime-computed (not persisted): whether this OS supports native window translucency (macOS / Win 11 22H2+). */
  sidebarTranslucencySupported?: boolean;
  /** Runtime-computed (not persisted): whether this OS supports login-item auto-start. */
  loginItemSupported?: boolean;
  /** Runtime-computed (not persisted): macOS Login Items awaits user approval in System Settings. */
  loginItemRequiresApproval?: boolean;
}

export type DesktopUpdateStatus =
  | "idle"
  | "checking"
  | "available"
  | "downloading"
  | "ready"
  | "installing"
  | "upToDate"
  | "error";

export type DesktopUpdateMode = "auto" | "installer";
export type DesktopUpdateSource = "feed" | "server" | null;
export type DesktopUpdateErrorCode =
  | "checkFailed"
  | "downloadNotConfigured"
  | "downloadFailed"
  | "installFailed"
  | "openFailed"
  | "ignoreFailed";

export interface DesktopUpdatePreferences {
  autoDownload?: boolean;
  allowPrerelease?: boolean;
}

export interface DesktopUpdateState {
  revision: number;
  currentVersion: string;
  latestVersion: string | null;
  releaseNotes: string | null;
  releaseDate: string | null;
  status: DesktopUpdateStatus;
  mode: DesktopUpdateMode;
  source: DesktopUpdateSource;
  canAutoInstall: boolean;
  autoDownload: boolean;
  allowPrerelease: boolean;
  ignored: boolean;
  dialogOpen: boolean;
  progressPercent: number | null;
  downloadedBytes: number;
  totalBytes: number | null;
  bytesPerSecond: number | null;
  lastCheckedAt: string | null;
  error: DesktopUpdateErrorCode | null;
  errorDetail: string | null;
}

export interface SideBrowserBounds {
  x: number;
  y: number;
  width: number;
  height: number;
}

export type SideBrowserViewportPreset = "responsive" | "mobile" | "tablet";

export interface SideBrowserTabState {
  tabId: string;
  url: string;
  title: string;
  faviconUrl: string | null;
  loading: boolean;
  canGoBack: boolean;
  canGoForward: boolean;
  devToolsOpen: boolean;
  lastError: string | null;
}

export interface SideBrowserLayoutSync {
  activeTabId: string | null;
  bounds: SideBrowserBounds | null;
  visible: boolean;
  viewportPreset?: SideBrowserViewportPreset;
}

export type SideBrowserEvent =
  | { type: "state"; state: SideBrowserTabState }
  | { type: "open-tab"; sourceTabId: string; url: string };

import type { NativeContextMenuIcon } from "../main/menu-icons-data.js";

export type { NativeContextMenuIcon };

export type NativeContextMenuRole =
  | "undo"
  | "redo"
  | "cut"
  | "copy"
  | "paste"
  | "pasteAndMatchStyle"
  | "selectAll";

export type NativeContextMenuItem =
  | { type: "separator" }
  | {
      type?: "normal" | "checkbox" | "radio";
      id: string;
      label: string;
      icon?: NativeContextMenuIcon;
      destructive?: boolean;
      enabled?: boolean;
      checked?: boolean;
      accelerator?: string;
      role?: NativeContextMenuRole;
      submenu?: NativeContextMenuItem[];
    };

export interface NativeContextMenuPosition {
  x?: number;
  y?: number;
  usePosition?: boolean;
}

export type FactoryResetStepId =
  | "stopping_services"
  | "clearing_secrets"
  | "clearing_browser_data"
  | "clearing_connector_data"
  | "restarting";

export interface FactoryResetProgressEvent {
  step: FactoryResetStepId;
  percent: number;
  status: "running" | "done" | "error";
  error?: string;
}

export interface FactoryResetBackupPayload {
  exportedAt: string;
  preferences?: Record<string, unknown> | null;
  projects?: Array<{
    deviceId: string;
    cwd: string;
    name: string;
    pinned?: boolean;
  }>;
  assistantConversations?: Array<{
    id: string;
    title: string;
    updatedAt: number;
    messages: Record<string, unknown>[];
  }>;
}

export interface FactoryResetExportResult {
  canceled: boolean;
  filePath?: string;
  bytes?: number;
}

export interface FactoryResetResult {
  ok: boolean;
  error?: string;
  clearedPaths: string[];
}

export interface DesktopCliCommandStatus {
  command: "orches" | "afield-connector";
  path: string;
  installed: boolean;
  managed: boolean;
  upToDate: boolean;
  conflict: boolean;
}

export interface DesktopCliSkillTargetStatus {
  id: string;
  label: string;
  dir: string;
  detected: boolean;
  installed: boolean;
  up_to_date: boolean;
}

export interface DesktopCliStatus {
  platform: NodeJS.Platform;
  binDir: string;
  inPath: boolean;
  installed: boolean;
  upToDate: boolean;
  needsShellRestart: boolean;
  pathExportLine: string;
  commands: {
    orches: DesktopCliCommandStatus;
    aaConnector: DesktopCliCommandStatus;
  };
  skillTargets: DesktopCliSkillTargetStatus[];
}

export interface DesktopCliInstallResult {
  ok: boolean;
  error?: string;
  updatedShellProfile?: string | null;
  status: DesktopCliStatus;
}

export interface DesktopCliSkillInstallResult {
  ok: boolean;
  error?: string;
  entries: Array<{ id: string; label: string; dir: string; status: string }>;
  status: DesktopCliStatus;
}

export interface DesktopFileStat {
  exists: boolean;
  isDirectory: boolean;
  isFile: boolean;
  size: number;
}

export interface DesktopOpenWithApp {
  name: string;
  path: string;
  isDefault: boolean;
}

export interface DesktopFileActionResult {
  ok: boolean;
  canceled?: boolean;
  error?: string;
}

export interface DesktopNotificationPayload {
  title: string;
  body?: string;
  route?: string;
  silent?: boolean;
  urgent?: boolean;
  /** Optional PNG data URL (`data:image/png;base64,...`) rendering the sidebar-matching Agent + device color icon. */
  iconDataUrl?: string;
}

export interface DesktopBridge {
  readonly version: string;
  readonly platform: NodeJS.Platform;
  readonly secureStore: {
    available(): Promise<boolean>;
    get(key: string): Promise<string | null>;
    set(key: string, value: string): Promise<void>;
    delete(key: string): Promise<void>;
    getKeychainNoticeState(): Promise<DesktopKeychainNoticeState>;
    acknowledgeKeychainNotice(): Promise<void>;
    onKeychainNotice(listener: (state: DesktopKeychainNoticeState) => void): () => void;
  };
  readonly connector: {
    getState(): Promise<DesktopStateSnapshot>;
    start(): Promise<DesktopStateSnapshot>;
    restart(): Promise<DesktopStateSnapshot>;
    resolveConflict(action: ConflictAction): Promise<DesktopStateSnapshot>;
    refreshLocalConnection(): Promise<DesktopLocalConnection>;
    onState(listener: (state: DesktopStateSnapshot) => void): () => void;
    onLocalConnection(listener: (conn: DesktopLocalConnection | null) => void): () => void;
  };
  readonly auth: {
    status(): Promise<LocalAdminAuthStatus>;
    loginStart(input?: {
      serverUrl?: string;
      openBrowser?: boolean;
      watch?: boolean;
    }): Promise<LocalAdminLoginStart>;
    loginHandoffStart(input: {
      serverUrl: string;
      userId: string;
      loginToken: string;
      watch?: boolean;
    }): Promise<LocalAdminLoginHandoffStart>;
    loginPoll(): Promise<LocalAdminLoginState>;
    loginCancel(): Promise<LocalAdminLoginCancelResponse>;
    getAccessToken(minValiditySeconds?: number): Promise<LocalAdminAccessToken>;
    logout(options?: { unbind?: boolean }): Promise<LocalAdminLogoutResponse>;
    enrollOnline(mode: DeviceMode): Promise<LocalAdminStatus>;
    goOnline(): Promise<LocalAdminStatus>;
    goOffline(): Promise<LocalAdminStatus>;
    switchMode(mode: DeviceMode): Promise<LocalAdminStatus>;
    setMcp(allow: boolean): Promise<LocalAdminMcpResponse>;
    setMcpPolicy(policy: {
      allowLocalMcp?: boolean;
      allowCloudMcp?: boolean;
    }): Promise<LocalAdminMcpResponse>;
    getLocalMcp(): Promise<LocalAdminLocalMcpConfig>;
    rotateLocalMcpToken(): Promise<LocalAdminLocalMcpConfig>;
  };
  readonly pairings: {
    list(includeTerminal?: boolean): Promise<LocalAdminPairing[]>;
    resolve(input: {
      pairingId: string;
      decision: "allow" | "approve" | "reject";
      sasCode?: string;
    }): Promise<LocalAdminResolvePairingResponse>;
    listClients(): Promise<PairedClientsListResponse>;
    revokeClient(clientPubKey: string): Promise<RevokePairedClientResponse>;
    onEvent(listener: (event: LocalAdminPairingEvent) => void): () => void;
  };
  readonly settings: {
    get(): Promise<DesktopSettings>;
    setControlUrl(url: string): Promise<DesktopSettings>;
    update(patch: Partial<DesktopSettings>): Promise<DesktopSettings>;
  };
  readonly updates: {
    getState(): Promise<DesktopUpdateState>;
    check(): Promise<DesktopUpdateState>;
    syncSession(serverUrl: string | null): Promise<DesktopUpdateState>;
    download(): Promise<DesktopUpdateState>;
    cancel(): Promise<DesktopUpdateState>;
    install(): Promise<DesktopUpdateState>;
    ignore(): Promise<DesktopUpdateState>;
    openDialog(): Promise<DesktopUpdateState>;
    closeDialog(): Promise<DesktopUpdateState>;
    setPreferences(patch: DesktopUpdatePreferences): Promise<DesktopUpdateState>;
    onState(listener: (state: DesktopUpdateState) => void): () => void;
  };
  readonly network: {
    allowRemoteOrigin(urlOrOrigin: string): Promise<void>;
    allowWsEndpoint(url: string): Promise<void>;
  };
  readonly browser: {
    open(tabId: string, url?: string): Promise<SideBrowserTabState>;
    getState(tabId: string): Promise<SideBrowserTabState | null>;
    syncLayout(input: SideBrowserLayoutSync): Promise<void>;
    freeze(tabId: string): Promise<string | null>;
    goBack(tabId: string): Promise<SideBrowserTabState | null>;
    goForward(tabId: string): Promise<SideBrowserTabState | null>;
    reload(tabId: string, ignoreCache?: boolean): Promise<SideBrowserTabState | null>;
    stop(tabId: string): Promise<SideBrowserTabState | null>;
    toggleDevTools(tabId: string): Promise<SideBrowserTabState | null>;
    close(tabId: string): Promise<void>;
    hideAll(): Promise<void>;
    onEvent(listener: (event: SideBrowserEvent) => void): () => void;
  };
  readonly factoryReset: {
    exportBackup(payload: FactoryResetBackupPayload): Promise<FactoryResetExportResult>;
    execute(): Promise<FactoryResetResult>;
    onProgress(listener: (event: FactoryResetProgressEvent) => void): () => void;
  };
  readonly cli: {
    getStatus(): Promise<DesktopCliStatus>;
    install(): Promise<DesktopCliInstallResult>;
    uninstall(): Promise<DesktopCliInstallResult>;
    installSkill(targets?: string[]): Promise<DesktopCliSkillInstallResult>;
  };
  readonly files: {
    getPathForFile(file: File): string | null;
    statPath(filePath: string): Promise<DesktopFileStat | null>;
    openPath(filePath: string): Promise<DesktopFileActionResult>;
    showInFolder(filePath: string): Promise<DesktopFileActionResult>;
    listOpenWithApps(filePath: string): Promise<DesktopOpenWithApp[]>;
    openWith(filePath: string, appPath?: string | null): Promise<DesktopFileActionResult>;
    openTempPreview(name: string, data: Uint8Array): Promise<DesktopFileActionResult>;
  };
  readonly notifications: {
    show(payload: DesktopNotificationPayload): Promise<boolean>;
    setBadge(count: number): Promise<void>;
  };
  openExternal(url: string): Promise<void>;
  showContextMenu(
    items: readonly NativeContextMenuItem[],
    pos?: NativeContextMenuPosition,
  ): Promise<string | null>;
  onDeepLink(listener: (route: string) => void): () => void;
  consumePendingDeepLinks(): Promise<string[]>;
  onOpenSettings(listener: () => void): () => void;
  onSystemResume(listener: () => void): () => void;
}
