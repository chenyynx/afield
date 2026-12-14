/**
 * Sandboxed CommonJS preload (`dist/src/preload/preload.cjs`): exposes the frozen `window.afieldDesktop`
 * bridge to `app://afield/`. A sandboxed preload cannot require local modules, so IPC channel names are
 * repeated here verbatim and verified against `src/shared/bridge.ts` in unit tests.
 */

import type { IpcRendererEvent } from "electron";
import type {
  ConflictAction,
  DesktopBridge,
  DesktopCliInstallResult,
  DesktopCliSkillInstallResult,
  DesktopCliStatus,
  DesktopFileActionResult,
  DesktopFileStat,
  DesktopKeychainNoticeState,
  DesktopLocalConnection,
  DesktopNotificationPayload,
  DesktopOpenWithApp,
  DesktopSettings,
  DesktopStateSnapshot,
  DesktopUpdatePreferences,
  DesktopUpdateState,
  DeviceMode,
  FactoryResetBackupPayload,
  FactoryResetExportResult,
  FactoryResetProgressEvent,
  FactoryResetResult,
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
  NativeContextMenuItem,
  NativeContextMenuPosition,
  PairedClientsListResponse,
  RevokePairedClientResponse,
  SideBrowserEvent,
  SideBrowserLayoutSync,
  SideBrowserTabState,
} from "../shared/bridge.js";

// eslint-disable-next-line @typescript-eslint/no-require-imports
const { contextBridge, ipcRenderer, webUtils } = require("electron") as typeof import("electron");

const IPC = {
  secureAvailable: "afield:secure:available",
  secureGet: "afield:secure:get",
  secureSet: "afield:secure:set",
  secureDelete: "afield:secure:delete",
  secureKeychainNoticeState: "afield:secure:keychain-notice-state",
  secureKeychainNoticeAck: "afield:secure:keychain-notice-ack",
  secureKeychainNoticeEvent: "afield:secure:keychain-notice-event",

  connectorGetState: "afield:connector:get-state",
  connectorStart: "afield:connector:start",
  connectorRestart: "afield:connector:restart",
  connectorResolveConflict: "afield:connector:resolve-conflict",
  connectorRefreshLocalConnection: "afield:connector:refresh-local-connection",
  connectorStateEvent: "afield:connector:state-event",
  connectorLocalConnectionEvent: "afield:connector:local-connection-event",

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

  pairingsList: "afield:pairings:list",
  pairingsResolve: "afield:pairings:resolve",
  pairingsClientsList: "afield:pairings:clients-list",
  pairingsClientRevoke: "afield:pairings:client-revoke",
  pairingsEvent: "afield:pairings:event",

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

  factoryResetExportBackup: "afield:factory-reset:export-backup",
  factoryResetExecute: "afield:factory-reset:execute",
  factoryResetProgressEvent: "afield:factory-reset:progress-event",

  cliGetStatus: "afield:cli:get-status",
  cliInstall: "afield:cli:install",
  cliUninstall: "afield:cli:uninstall",
  cliInstallSkill: "afield:cli:install-skill",

  filesStatPath: "afield:files:stat-path",
  filesOpenPath: "afield:files:open-path",
  filesShowInFolder: "afield:files:show-in-folder",
  filesListOpenWithApps: "afield:files:list-open-with-apps",
  filesOpenWith: "afield:files:open-with",
  filesOpenTempPreview: "afield:files:open-temp-preview",

  notificationsShow: "afield:notifications:show",
  notificationsSetBadge: "afield:notifications:set-badge",
} as const;

function invoke<T>(channel: string, ...args: unknown[]): Promise<T> {
  return ipcRenderer.invoke(channel, ...args) as Promise<T>;
}

function subscribe<T>(channel: string, listener: (payload: T) => void): () => void {
  const wrapped = (_event: IpcRendererEvent, payload: T) => listener(payload);
  ipcRenderer.on(channel, wrapped);
  return () => {
    ipcRenderer.removeListener(channel, wrapped);
  };
}

const bridge: DesktopBridge = {
  version: process.versions.electron ? `electron-${process.versions.electron}` : "unknown",
  platform: process.platform,
  secureStore: Object.freeze({
    available: () => invoke<boolean>(IPC.secureAvailable),
    get: (key: string) => invoke<string | null>(IPC.secureGet, key),
    set: (key: string, value: string) => invoke<void>(IPC.secureSet, key, value),
    delete: (key: string) => invoke<void>(IPC.secureDelete, key),
    getKeychainNoticeState: () =>
      invoke<DesktopKeychainNoticeState>(IPC.secureKeychainNoticeState),
    acknowledgeKeychainNotice: () => invoke<void>(IPC.secureKeychainNoticeAck),
    onKeychainNotice: (listener: (state: DesktopKeychainNoticeState) => void) =>
      subscribe<DesktopKeychainNoticeState>(IPC.secureKeychainNoticeEvent, listener),
  }),
  connector: Object.freeze({
    getState: () => invoke<DesktopStateSnapshot>(IPC.connectorGetState),
    start: () => invoke<DesktopStateSnapshot>(IPC.connectorStart),
    restart: () => invoke<DesktopStateSnapshot>(IPC.connectorRestart),
    resolveConflict: (action: ConflictAction) =>
      invoke<DesktopStateSnapshot>(IPC.connectorResolveConflict, action),
    refreshLocalConnection: () =>
      invoke<DesktopLocalConnection>(IPC.connectorRefreshLocalConnection),
    onState: (listener: (state: DesktopStateSnapshot) => void) =>
      subscribe<DesktopStateSnapshot>(IPC.connectorStateEvent, listener),
    onLocalConnection: (listener: (conn: DesktopLocalConnection | null) => void) =>
      subscribe<DesktopLocalConnection | null>(IPC.connectorLocalConnectionEvent, listener),
  }),
  auth: Object.freeze({
    status: () => invoke<LocalAdminAuthStatus>(IPC.authStatus),
    loginStart: (input?: { serverUrl?: string; openBrowser?: boolean; watch?: boolean }) =>
      invoke<LocalAdminLoginStart>(IPC.authLoginStart, input ?? {}),
    loginHandoffStart: (input: {
      serverUrl: string;
      userId: string;
      loginToken: string;
      watch?: boolean;
    }) => invoke<LocalAdminLoginHandoffStart>(IPC.authLoginHandoffStart, input),
    loginPoll: () => invoke<LocalAdminLoginState>(IPC.authLoginPoll),
    loginCancel: () => invoke<LocalAdminLoginCancelResponse>(IPC.authLoginCancel),
    getAccessToken: (minValiditySeconds?: number) =>
      invoke<LocalAdminAccessToken>(IPC.authGetAccessToken, minValiditySeconds),
    logout: (options?: { unbind?: boolean }) =>
      invoke<LocalAdminLogoutResponse>(IPC.authLogout, options ?? {}),
    enrollOnline: (mode: DeviceMode) => invoke<LocalAdminStatus>(IPC.authEnrollOnline, mode),
    goOnline: () => invoke<LocalAdminStatus>(IPC.authGoOnline),
    goOffline: () => invoke<LocalAdminStatus>(IPC.authGoOffline),
    switchMode: (mode: DeviceMode) => invoke<LocalAdminStatus>(IPC.authSwitchMode, mode),
    setMcp: (allow: boolean) => invoke<LocalAdminMcpResponse>(IPC.authSetMcp, allow),
    setMcpPolicy: (policy: { allowLocalMcp?: boolean; allowCloudMcp?: boolean }) =>
      invoke<LocalAdminMcpResponse>(IPC.authSetMcpPolicy, policy ?? {}),
    getLocalMcp: () => invoke<LocalAdminLocalMcpConfig>(IPC.authGetLocalMcp),
    rotateLocalMcpToken: () => invoke<LocalAdminLocalMcpConfig>(IPC.authRotateLocalMcpToken),
  }),
  pairings: Object.freeze({
    list: (includeTerminal?: boolean) =>
      invoke<LocalAdminPairing[]>(IPC.pairingsList, includeTerminal ?? false),
    resolve: (input: { pairingId: string; decision: "allow" | "approve" | "reject"; sasCode?: string }) =>
      invoke<LocalAdminResolvePairingResponse>(IPC.pairingsResolve, input),
    listClients: () => invoke<PairedClientsListResponse>(IPC.pairingsClientsList),
    revokeClient: (clientPubKey: string) =>
      invoke<RevokePairedClientResponse>(IPC.pairingsClientRevoke, clientPubKey),
    onEvent: (listener: (event: LocalAdminPairingEvent) => void) =>
      subscribe<LocalAdminPairingEvent>(IPC.pairingsEvent, listener),
  }),
  settings: Object.freeze({
    get: () => invoke<DesktopSettings>(IPC.settingsGet),
    setControlUrl: (url: string) => invoke<DesktopSettings>(IPC.settingsSetControlUrl, url),
    update: (patch: Partial<DesktopSettings>) => invoke<DesktopSettings>(IPC.settingsUpdate, patch ?? {}),
  }),
  updates: Object.freeze({
    getState: () => invoke<DesktopUpdateState>(IPC.updatesGetState),
    check: () => invoke<DesktopUpdateState>(IPC.updatesCheck),
    syncSession: (serverUrl: string | null) => invoke<DesktopUpdateState>(IPC.updatesSyncSession, serverUrl),
    download: () => invoke<DesktopUpdateState>(IPC.updatesDownload),
    cancel: () => invoke<DesktopUpdateState>(IPC.updatesCancel),
    install: () => invoke<DesktopUpdateState>(IPC.updatesInstall),
    ignore: () => invoke<DesktopUpdateState>(IPC.updatesIgnore),
    openDialog: () => invoke<DesktopUpdateState>(IPC.updatesOpenDialog),
    closeDialog: () => invoke<DesktopUpdateState>(IPC.updatesCloseDialog),
    setPreferences: (patch: DesktopUpdatePreferences) =>
      invoke<DesktopUpdateState>(IPC.updatesSetPreferences, patch ?? {}),
    onState: (listener: (state: DesktopUpdateState) => void) =>
      subscribe<DesktopUpdateState>(IPC.updatesStateEvent, listener),
  }),
  network: Object.freeze({
    allowRemoteOrigin: (urlOrOrigin: string) => invoke<void>(IPC.netAllowRemoteOrigin, urlOrOrigin),
    allowWsEndpoint: (url: string) => invoke<void>(IPC.netAllowWsEndpoint, url),
  }),
  browser: Object.freeze({
    open: (tabId: string, url?: string) => invoke<SideBrowserTabState>(IPC.browserOpen, tabId, url),
    getState: (tabId: string) => invoke<SideBrowserTabState | null>(IPC.browserGetState, tabId),
    syncLayout: (input: SideBrowserLayoutSync) => invoke<void>(IPC.browserSyncLayout, input),
    freeze: (tabId: string) => invoke<string | null>(IPC.browserFreeze, tabId),
    goBack: (tabId: string) => invoke<SideBrowserTabState | null>(IPC.browserGoBack, tabId),
    goForward: (tabId: string) => invoke<SideBrowserTabState | null>(IPC.browserGoForward, tabId),
    reload: (tabId: string, ignoreCache?: boolean) =>
      invoke<SideBrowserTabState | null>(IPC.browserReload, tabId, ignoreCache ?? false),
    stop: (tabId: string) => invoke<SideBrowserTabState | null>(IPC.browserStop, tabId),
    toggleDevTools: (tabId: string) =>
      invoke<SideBrowserTabState | null>(IPC.browserToggleDevTools, tabId),
    close: (tabId: string) => invoke<void>(IPC.browserClose, tabId),
    hideAll: () => invoke<void>(IPC.browserHideAll),
    onEvent: (listener: (event: SideBrowserEvent) => void) =>
      subscribe<SideBrowserEvent>(IPC.browserEvent, listener),
  }),
  factoryReset: Object.freeze({
    exportBackup: (payload: FactoryResetBackupPayload) =>
      invoke<FactoryResetExportResult>(IPC.factoryResetExportBackup, payload),
    execute: () => invoke<FactoryResetResult>(IPC.factoryResetExecute),
    onProgress: (listener: (event: FactoryResetProgressEvent) => void) =>
      subscribe<FactoryResetProgressEvent>(IPC.factoryResetProgressEvent, listener),
  }),
  cli: Object.freeze({
    getStatus: () => invoke<DesktopCliStatus>(IPC.cliGetStatus),
    install: () => invoke<DesktopCliInstallResult>(IPC.cliInstall),
    uninstall: () => invoke<DesktopCliInstallResult>(IPC.cliUninstall),
    installSkill: (targets?: string[]) =>
      invoke<DesktopCliSkillInstallResult>(IPC.cliInstallSkill, targets),
  }),
  files: Object.freeze({
    getPathForFile: (file: File): string | null => {
      try {
        const value = webUtils.getPathForFile(file);
        return typeof value === "string" && value.length > 0 ? value : null;
      } catch {
        return null;
      }
    },
    statPath: (filePath: string) => invoke<DesktopFileStat | null>(IPC.filesStatPath, filePath),
    openPath: (filePath: string) => invoke<DesktopFileActionResult>(IPC.filesOpenPath, filePath),
    showInFolder: (filePath: string) => invoke<DesktopFileActionResult>(IPC.filesShowInFolder, filePath),
    listOpenWithApps: (filePath: string) => invoke<DesktopOpenWithApp[]>(IPC.filesListOpenWithApps, filePath),
    openWith: (filePath: string, appPath?: string | null) =>
      invoke<DesktopFileActionResult>(IPC.filesOpenWith, filePath, appPath ?? null),
    openTempPreview: (name: string, data: Uint8Array) =>
      invoke<DesktopFileActionResult>(IPC.filesOpenTempPreview, name, data),
  }),
  notifications: Object.freeze({
    show: (payload: DesktopNotificationPayload) => invoke<boolean>(IPC.notificationsShow, payload),
    setBadge: (count: number) => invoke<void>(IPC.notificationsSetBadge, count),
  }),
  openExternal: (url: string) => invoke<void>(IPC.openExternal, url),
  showContextMenu: (
    items: readonly NativeContextMenuItem[],
    pos?: NativeContextMenuPosition,
  ) => invoke<string | null>(IPC.showContextMenu, items, pos),
  onDeepLink: (listener: (route: string) => void) => subscribe<string>(IPC.deepLinkEvent, listener),
  consumePendingDeepLinks: () => invoke<string[]>(IPC.deepLinkConsumePending),
  onOpenSettings: (listener: () => void) => subscribe<void>(IPC.openSettingsEvent, () => listener()),
  onSystemResume: (listener: () => void) => subscribe<void>(IPC.systemResumeEvent, () => listener()),
};

contextBridge.exposeInMainWorld("afieldDesktop", Object.freeze(bridge));
