import AfieldClientCore
import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

/// One local→server creation bind: the `local:` id a send was staged under
/// and the server id that replaced it.
struct CreationBind: Equatable {
    let localID: V2SessionID
    let serverID: V2SessionID
}

@MainActor @Observable
final class AppState {
    enum Route {
        case loading
        case signedOut
        case signedIn
    }

    private(set) var route: Route = .loading
    private(set) var serverURL: URL?
    private(set) var me: AuthMe? {
        didSet {
            guard me != oldValue else { return }
            accountAvatarSource = AccountAvatarImageSource.parse(me?.avatar)
            let displayName = me?.displayName
            Task { await v1Runtime.pool.setClientUserName(displayName) }
        }
    }
    var chatSelection = ChatShellSelection.newSession {
        didSet { if let scope = cachedServices?.scope, scope.accountID == me?.userId { restoration.save(selection: chatSelection, in: scope) } }
    }
    /// The newest local→server creation bind. A bind is not a navigation
    /// intent: the tab shell renames the page the compose push staged under
    /// the local id instead of replacing the tree, so the list (and its back
    /// button) stays beneath it. Read, never observed, by the shell.
    @ObservationIgnored private(set) var lastCreationBind: CreationBind?
    private(set) var restoreConnectionError: String?
    private(set) var accountAvatarSource: AccountAvatarImageSource?
    private(set) var connectors: [V2Connector] = []
    private(set) var sessions: [V2SessionMeta] = []
    private(set) var projects: [V2Project] = []
    /// The dashboard's loading flags, read by the views that draw a spinner
    /// — never by the shell. See `DashboardLoadingState` for why this is a
    /// `let` on a separate object instead of a property here.
    let dashboardLoading = DashboardLoadingState()
    private(set) var hasLoadedConnectors = false
    private(set) var hasLoadedSessions = false
    var authError: String?
    private(set) var authNeedsLocalNetworkSettings = false
    var dashboardError: String?
    var sessionsError: String?
    var connectorsError: String?
    var isWorking = false
    private(set) var isRetryingServerConnection = false
    private(set) var sessionActionError: String?
    private(set) var isAccountWorking = false
    private(set) var accountError: String?

    /// Single v1 session stack (keychain identity/trust, AuthSession, control plane, tunnel pool).
    @ObservationIgnored let v1Runtime: V1SessionRuntime
    /// Remote push registration owner for the signed-in v1 session. Reads the
    /// same `v1Runtime.auth` so token upload/sign-out ordering uses its tokens.
    @ObservationIgnored let pushRegistration: PushRegistrationController
    @ObservationIgnored private let legacyKeychain = KeychainStore()
    @ObservationIgnored private let restoration = V2RestorationStore()
    @ObservationIgnored private var accountSyncTask: Task<Void, Never>?
    @ObservationIgnored private var accountSyncID = UUID()
    @ObservationIgnored private var authenticationEpoch = UUID()
    @ObservationIgnored private let legacyTokenAccount = "accessToken"
    @ObservationIgnored private var authEventsTask: Task<Void, Never>?
    @ObservationIgnored private var signOutTask: Task<Void, Never>?
    @ObservationIgnored private var mobileLoginSecrets: [String: String] = [:]
    @ObservationIgnored private var loginConfigs: [URL: AuthConfigResponse] = [:]
    /// `local` or `oidc` for the signed-in server; drives capability gating (e.g. password settings).
    private(set) var serverAuthMode: String?
    @ObservationIgnored private var lastDashboardRefreshAt: Date?
    @ObservationIgnored private var dashboardUpdatesTask: Task<Void, Never>?
    /// Local-database dashboard source: snapshots are merged on the store's
    /// actor and list data arrives through this object. Falls back to the
    /// in-memory repository when disabled.
    @ObservationIgnored private(set) var dashboardLibrary: DashboardLibrary?
    @ObservationIgnored private var dashboardIngestTask: Task<Void, Never>?
    @ObservationIgnored private var pendingDashboardInput: DashboardIngestInput?

    /// The library only while it is live (store opened, observation running).
    /// Views and the snapshot path fall back to the legacy repository when the
    /// local database is unavailable (e.g. the transcript-cache switch is off
    /// or the database failed to open).
    var activeDashboardLibrary: DashboardLibrary? {
        guard DashboardLibraryPreferences.isEnabled,
              let library = dashboardLibrary, library.isLive else { return nil }
        return library
    }
    /// Ownership token for `dashboardUpdatesTask`. A task may only clear its
    /// own registration: an offline→online flip can cancel a task while its
    /// bounded wait is still finishing, and a new task can be registered
    /// before the old continuation runs (P1-3).
    @ObservationIgnored private var dashboardUpdatesToken: UUID?
    @ObservationIgnored private var dashboardV1UpdatesTask: Task<Void, Never>?
    @ObservationIgnored private var dashboardV1UpdatesToken: UUID?
    /// Keychain is the durable source; view bodies and task identities read
    /// this copy instead of performing a Security framework round trip each time.
    @ObservationIgnored private var cachedServices: V2ClientServices?
    @ObservationIgnored private var isInBackground = false
    /// The product (not the Settings probe) started the keep-alive ladder for
    /// the current background window; only that instance is auto-stopped.
    @ObservationIgnored private var autoKeepAlive = false
    /// The ladder's stop, held back after a return to the foreground. Its
    /// `AVAudioEngine.stop` + `AVAudioSession.setActive(false)` are
    /// synchronous on the main thread (2026-12-06 log: up to 118 ms, p50
    /// 18 ms) and used to land inside the very first frames after the user
    /// came back; a quick trip out and back again now keeps the ladder
    /// running instead of a stop/start pair (104 restarts that day).
    @ObservationIgnored private var keepAliveStopTask: Task<Void, Never>?
    /// The watched session's 20 s background read (official BackgroundReader).
    @ObservationIgnored private let backgroundSessionReader = BackgroundSessionReader()
    nonisolated static let keepAliveForegroundStopDelay: Duration = .seconds(2)
    /// While the app is backgrounded the ladder and the long poll stay up for
    /// the whole window (P3 常驻), so a turn that starts after the user leaves
    /// still reaches them. The loop reads the server's records directly.
    @ObservationIgnored private var notificationPollTask: Task<Void, Never>?
    /// Foreground catch-up: a turn that ends just before the user returns can
    /// miss the 10 s poll and the stopped socket. Re-read a few times on
    /// foreground; ids dedupe against anything already posted.
    @ObservationIgnored private var notificationCatchUpTask: Task<Void, Never>?
    @ObservationIgnored private var openSessionObserver: NSObjectProtocol?
    @ObservationIgnored private var openDeviceObserver: NSObjectProtocol?
    /// A notification tap that can arrive before the launch restore finishes.
    /// Buffered so the saved selection cannot overwrite the tapped session or
    /// device page (OpenMinis `NotificationNavigationStore`); entries expire
    /// after 30 s. Session taps keep their historical behavior; device taps
    /// cover encrypted devices and notices without a session id.
    @ObservationIgnored private var notificationTarget: (target: NotificationLaunchTarget, at: Date)?
    /// The same tap, held for the tab shell. This buffer is separate from
    /// `notificationTarget` on purpose: the launch restore consumes that one
    /// to keep `chatSelection`, but the shell's pane snapshot (the tab shell's
    /// truth) must still see the tap when its first load runs (H-01).
    @ObservationIgnored private var notificationLaunch = NotificationLaunchBuffer()
    /// Bumped on every notification tap so the shell can apply a warm tap even
    /// when `chatSelection` already equals the target (tapping the selected
    /// device/session while another tab is on screen leaves the selection
    /// unchanged, so its `.onChange` never fires).
    private(set) var notificationNavigationRequest = 0
    @ObservationIgnored private var visibleSessionID: V2SessionID?
    /// The session the reader is on, independent of scene phase. The background
    /// keep-alive uses it so a session open in the Devices tab stays on the
    /// wire; `visibleSessionID` clears when the app leaves the foreground.
    @ObservationIgnored private var watchedSessionID: V2SessionID?

    init() {
        let runtime = V1SessionRuntime()
        v1Runtime = runtime
        pushRegistration = PushRegistrationController(auth: runtime.auth)
        let build = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion"
        ) as? String ?? "?"
        let version = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "?"
        ClientDiagnosticsLog.shared.record(
            kind: "app.launch",
            detail: ["build": build, "version": version],
            dedupe: false
        )
        // An overwrite install keeps the diagnostics store, so the day file
        // continues across builds (pp 2026-11-19 installs builds constantly).
        // Announce the switch once per process so later lines can be attributed
        // to the build that wrote them.
        let previousBuild = UserDefaults.standard.string(
            forKey: ClientDiagnosticsLog.lastBuildKey
        )
        if previousBuild != build {
            ClientDiagnosticsLog.shared.record(
                kind: "build.changed",
                detail: [
                    "from": previousBuild ?? "-",
                    "to": build,
                    "version": version,
                ],
                dedupe: false
            )
            UserDefaults.standard.set(
                build, forKey: ClientDiagnosticsLog.lastBuildKey
            )
        }
        openSessionObserver = NotificationCenter.default.addObserver(
            forName: NotificationService.openSessionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let sessionID = note.userInfo?["sessionId"] as? String,
                  !sessionID.isEmpty else { return }
            // The observer queue is the main queue: no extra Task hop, so the
            // selection is written on this turn rather than the next one.
            MainActor.assumeIsolated {
                self?.openSessionFromNotification(sessionID)
            }
        }
        openDeviceObserver = NotificationCenter.default.addObserver(
            forName: NotificationService.openDeviceNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let deviceID = note.userInfo?["deviceId"] as? String,
                  !deviceID.isEmpty else { return }
            MainActor.assumeIsolated {
                self?.openDeviceFromNotification(deviceID)
            }
        }
        NotificationService.shared.activate()
        let auth = v1Runtime.auth
        authEventsTask = Task { [weak self] in
            let stream = await auth.events()
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                self.handleAuthEvent(event)
            }
        }
        Task { await restoreSession() }
    }

    var isServerConnected: Bool { cachedServices?.dashboardRepository.canWrite == true }
    var phoneBridge: PhoneBridgeClient? { cachedServices?.phoneBridge }
    /// OIDC accounts authenticate through the provider, so local password
    /// settings do not apply to them.
    var supportsPasswordChange: Bool { serverAuthMode != "oidc" }

    func makeDeviceDiagnosticsSession() -> DeviceDiagnosticsSession? {
        guard me != nil else { return nil }
        return DeviceDiagnosticsSession(runtime: v1Runtime)
    }

    func restoreSession() async {
        let epoch = authenticationEpoch
        // Legacy v2 installs stored only an access token under the old Keychain
        // service; a v1 session needs a refresh token, so drop the old token
        // and force a fresh sign-in instead of migrating it.
        if (try? legacyKeychain.readString(account: legacyTokenAccount)) != nil {
            try? legacyKeychain.delete(account: legacyTokenAccount)
        }
        let snapshot = await v1Runtime.auth.snapshot()
        guard epoch == authenticationEpoch else { return }
        guard let url = snapshot.serverURL, let user = snapshot.user, snapshot.isSignedIn else {
            route = .signedOut
            return
        }
        serverURL = url
        serverAuthMode = snapshot.authMode
        me = AuthMe(user: user)
        chatSelection = preferredSelection(
            restoration.selection(in: .init(serverURL: url, accountID: user.id)))
        if let services = makeV2Services() { await services.restoreCache(selection: chatSelection) }
        guard epoch == authenticationEpoch else { return }
        // Only local reads precede the first page. No HTTP response is needed to
        // display the saved navigation and durable session content.
        route = .signedIn
        startDashboardUpdates()
        beginAccountSynchronization()
        pushRegistration.syncRegistration(reason: "restore")
        if snapshot.authMode == nil {
            let auth = v1Runtime.auth
            Task { [weak self] in
                if let config = try? await auth.fetchServerAuthConfig(serverURL: url.absoluteString) {
                    guard let self else { return }
                    self.serverAuthMode = config.authMode
                    self.loginConfigs[url] = config
                }
            }
        }
    }

    /// Routes a notification tap to its session. A tap that arrives before the
    /// launch restore is buffered so `preferredSelection` can keep it: on a
    /// cold launch the saved selection is applied after the tap is delivered,
    /// and without the buffer it overwrites the conversation the user asked
    /// for. The tap itself lands on this main-queue turn (no extra Task hop).
    private func openSessionFromNotification(_ sessionID: V2SessionID) {
        openNotificationTarget(.session(sessionID))
    }

    /// Routes an encrypted-device or session-less notification tap to the
    /// device page with the same cold-launch buffering as session taps.
    private func openDeviceFromNotification(_ deviceID: V2ConnectorID) {
        openNotificationTarget(.device(deviceID))
    }

    private func openNotificationTarget(_ target: NotificationLaunchTarget) {
        notificationNavigationRequest &+= 1
        let beforeRestore = route != .signedIn
        if beforeRestore {
            notificationTarget = (target, Date())
        }
        // Always held for the shell, not only before `route == .signedIn`: the
        // shell may not have loaded its panes yet, and on the tab shell those
        // restored panes outrank `chatSelection`. One-shot; `loadPanes` or the
        // warm selection sync consumes/discards it.
        switch target {
        case let .session(sessionID):
            notificationLaunch.note(sessionID)
            chatSelection = .session(sessionID)
            ClientDiagnosticsLog.shared.record(
                kind: "notification.tap",
                sessionID: sessionID,
                detail: ["preRestore": beforeRestore ? "1" : "0"],
                dedupe: false)
        case let .device(deviceID):
            notificationLaunch.note(deviceID: deviceID)
            chatSelection = .device(deviceID)
            ClientDiagnosticsLog.shared.record(
                kind: "notification.tap",
                detail: [
                    "preRestore": beforeRestore ? "1" : "0",
                    "target": "device",
                    "device": deviceID,
                ],
                dedupe: false)
        }
    }

    /// The tab shell's first pane load: a tap that raced the restore is applied
    /// over the restored panes exactly once. Nil means no tap was waiting.
    func consumeNotificationLaunchTarget() -> NotificationLaunchTarget? {
        // The tap may have landed inside `restoreCache`, after the launch
        // restore already adopted its selection: dropping that buffer too
        // keeps a leftover tap from being re-adopted by an account switch in
        // the next 30 s.
        notificationTarget = nil
        return notificationLaunch.consume()
    }

    /// The warm selection path already placed the tap; nothing may replay it
    /// when the shell loads panes again (size-class re-entry, account switch).
    func discardNotificationLaunchTarget() {
        notificationLaunch.discard()
    }

    /// A fresh notification tap outranks the saved selection. The buffer is
    /// one-shot and expires after 30 s so a stale tap cannot hijack a later
    /// account change (OpenMinis `NotificationNavigationStore`).
    private func preferredSelection(_ restored: ChatShellSelection) -> ChatShellSelection {
        guard let target = notificationTarget else { return restored }
        notificationTarget = nil
        let age = Date().timeIntervalSince(target.at)
        guard age <= 30 else { return restored }
        switch target.target {
        case let .session(sessionID):
            ClientDiagnosticsLog.shared.record(
                kind: "notification.tap.restore",
                sessionID: sessionID,
                detail: ["ageSec": String(Int(age))],
                dedupe: false)
            return .session(sessionID)
        case let .device(deviceID):
            ClientDiagnosticsLog.shared.record(
                kind: "notification.tap.restore",
                detail: ["ageSec": String(Int(age)), "target": "device", "device": deviceID],
                dedupe: false)
            return .device(deviceID)
        }
    }

    func retryServerConnection() async {
        beginAccountSynchronization(force: true)
        await accountSyncTask?.value
    }

    private func beginAccountSynchronization(force: Bool = false) {
        guard !isInBackground, route == .signedIn, serverURL != nil, me != nil else { return }
        if accountSyncTask != nil && !force { return }
        accountSyncTask?.cancel()
        let id = UUID(); accountSyncID = id
        let epoch = authenticationEpoch
        let auth = v1Runtime.auth
        isRetryingServerConnection = true
        accountSyncTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if accountSyncID == id { accountSyncTask = nil; isRetryingServerConnection = false }
            }
            var attempt = 0
            while !Task.isCancelled, authenticationEpoch == epoch, !isInBackground {
                do {
                    let fresh = try await auth.refreshCurrentUser(force: true)
                    let profile = AuthMe(user: fresh)
                    guard !Task.isCancelled, authenticationEpoch == epoch, accountSyncID == id else { return }
                    let accountChanged = me?.userId != profile.userId
                    if accountChanged {
                        // Old-account records must not point at sessions the
                        // new account does not own; drop the previous
                        // account's control connection and pooled tunnels too.
                        NotificationService.shared.reset()
                        pushRegistration.resetLocalState()
                        lastCreationBind = nil
                        let runtime = v1Runtime
                        Task { await runtime.closeConnections() }
                        if let url = serverURL {
                            chatSelection = preferredSelection(
                                restoration.selection(in: .init(serverURL: url, accountID: profile.userId)))
                        }
                    }
                    me = profile
                    if accountChanged {
                        pushRegistration.syncRegistration(reason: "accountChange")
                    }
                    if accountChanged, let services = makeV2Services() { await services.restoreCache(selection: chatSelection) }
                    guard !Task.isCancelled, authenticationEpoch == epoch else { return }
                    restoreConnectionError = nil
                    startDashboardUpdates()
                    await refreshDashboard()
                    return
                } catch {
                    guard !Task.isCancelled, authenticationEpoch == epoch, accountSyncID == id else { return }
                    if isAuthenticationFailure(error) {
                        signOut(); authError = error.localizedDescription; return
                    }
                    restoreConnectionError = error.localizedDescription
                    // A transport failure retains the profile, route and cache.
                    // Backoff performs reads only; pending sends are never replayed.
                    do { try await Task.sleep(for: .seconds(min(5 * (1 << min(attempt, 3)), 30))) } catch { return }
                    attempt += 1
                }
            }
        }
    }

    func returnToLogin() {
        signOut()
    }

    func checkServer(_ value: String) async -> URL? {
        authError = nil; authNeedsLocalNetworkSettings = false
        isWorking = true
        defer { isWorking = false }
        do {
            let url = try URL.controlServer(from: value)
            try await LocalNetworkAccess.prepare(for: url)
            try Task.checkCancellation()
            let client = try ControlHTTPClient(baseURL: url)
            let health = try await client.healthz()
            guard health.status == "ok" else {
                throw ControlHTTPError.serverError(status: 503, code: "server_not_ready", message: health.status)
            }
            let config = try await client.authConfig()
            try Task.checkCancellation()
            loginConfigs[url] = config
            serverAuthMode = config.authMode
            return url
        } catch {
            if Task.isCancelled { return nil }
            authNeedsLocalNetworkSettings = error is LocalNetworkAccessError
            authError = error.localizedDescription
            return nil
        }
    }

    func loginConfig(for url: URL) async throws -> AuthConfigResponse {
        if let cached = loginConfigs[url] { return cached }
        let config = try await v1Runtime.auth.fetchServerAuthConfig(serverURL: url.absoluteString)
        loginConfigs[url] = config
        serverAuthMode = config.authMode
        return config
    }

    func login(serverURL: URL, email: String, password: String) async {
        authError = nil
        isWorking = true
        defer { isWorking = false }
        do {
            await signOutTask?.value
            signOutTask = nil
            let user = try await v1Runtime.auth.signInLocal(
                serverURL: serverURL.absoluteString,
                email: email,
                password: password
            )
            try Task.checkCancellation()
            await finishLogin(user: user, serverURL: serverURL, authMode: "local", showSignedInRoute: true)
        } catch {
            if !Task.isCancelled { authError = error.localizedDescription }
        }
    }

    // MARK: - Browser login (OIDC / server OAuth / device flow)

    func beginOIDCLogin(serverURL: URL) async throws -> OidcPendingLogin {
        let config = try await loginConfig(for: serverURL)
        guard config.authMode == "oidc" else {
            throw ControlHTTPError.serverError(status: 400, code: "oidc_not_configured", message: "该服务器未启用 OIDC 登录")
        }
        return try await v1Runtime.auth.beginOidcLogin(serverURL: serverURL.absoluteString)
    }

    func completeOIDCLogin(
        serverURL: URL,
        pending: OidcPendingLogin,
        code: String,
        state: String,
        showSignedInRoute: Bool
    ) async throws {
        await signOutTask?.value
        signOutTask = nil
        let user = try await v1Runtime.auth.completeOidcLogin(
            serverURL: serverURL.absoluteString,
            pending: pending,
            code: code,
            state: state
        )
        try Task.checkCancellation()
        await finishLogin(user: user, serverURL: serverURL, authMode: "oidc", showSignedInRoute: showSignedInRoute)
    }

    func startServerOAuthLogin(serverURL: URL) async throws -> OAuthStartResponse {
        try await v1Runtime.auth.startOAuthLogin(serverURL: serverURL.absoluteString)
    }

    func completeServerOAuthLogin(
        serverURL: URL,
        code: String,
        redirectURI: String,
        state: String,
        showSignedInRoute: Bool
    ) async throws {
        await signOutTask?.value
        signOutTask = nil
        let user = try await v1Runtime.auth.completeOAuth(
            serverURL: serverURL.absoluteString,
            code: code,
            redirectURI: redirectURI,
            state: state
        )
        try Task.checkCancellation()
        await finishLogin(user: user, serverURL: serverURL, authMode: "local", showSignedInRoute: showSignedInRoute)
    }

    func startDeviceLogin(serverURL: URL, clientName: String) async throws -> DeviceAuthStartResponse {
        try await v1Runtime.auth.startDeviceFlow(serverURL: serverURL.absoluteString, clientName: clientName)
    }

    func pollDeviceLogin(serverURL: URL, deviceCode: String) async throws -> DeviceFlowPollOutcome {
        try await v1Runtime.auth.pollDeviceFlow(serverURL: serverURL.absoluteString, deviceCode: deviceCode)
    }

    func completeDeviceLogin(
        serverURL: URL,
        response: AuthTokenResponse,
        authMode: String?,
        showSignedInRoute: Bool
    ) async throws {
        await signOutTask?.value
        signOutTask = nil
        let user = try await v1Runtime.auth.completeTokenLogin(
            serverURL: serverURL.absoluteString,
            response: response,
            authMode: authMode
        )
        try Task.checkCancellation()
        await finishLogin(user: user, serverURL: serverURL, authMode: authMode, showSignedInRoute: showSignedInRoute)
    }

    private func finishLogin(user: UserView, serverURL: URL, authMode: String?, showSignedInRoute: Bool) async {
        authenticationEpoch = UUID(); accountSyncID = UUID()
        accountSyncTask?.cancel(); accountSyncTask = nil; isRetryingServerConnection = false
        restoreConnectionError = nil
        self.serverURL = serverURL
        if let authMode { serverAuthMode = authMode }
        me = AuthMe(user: user)
        if showSignedInRoute {
            route = .signedIn
            await refreshDashboard()
            startDashboardUpdates()
        }
        pushRegistration.syncRegistration(reason: "login")
        if authMode == nil {
            let auth = v1Runtime.auth
            Task { [weak self] in
                if let config = try? await auth.fetchServerAuthConfig(serverURL: serverURL.absoluteString) {
                    guard let self else { return }
                    self.serverAuthMode = config.authMode
                    self.loginConfigs[serverURL] = config
                }
            }
        }
    }

    // MARK: - QR mobile login (v3, request_secret)

    func requestMobileLogin(payload: MobileLoginPayload) async -> Bool {
        authError = nil; authNeedsLocalNetworkSettings = false
        isWorking = true
        defer { isWorking = false }
        do {
            let serverURL = try URL.controlServer(from: payload.serverURL)
            try await LocalNetworkAccess.prepare(for: serverURL)
            try Task.checkCancellation()
            let response = try await v1Runtime.auth.requestMobileLogin(
                serverURL: serverURL.absoluteString,
                userID: payload.userID,
                loginToken: payload.loginToken,
                deviceName: currentDeviceName()
            )
            try Task.checkCancellation()
            mobileLoginSecrets[payload.loginToken] = response.requestSecret
            self.serverURL = serverURL
            return true
        } catch {
            if Task.isCancelled { return false }
            authNeedsLocalNetworkSettings = error is LocalNetworkAccessError
            authError = error.localizedDescription
            return false
        }
    }

    func mobileLoginStatus(payload: MobileLoginPayload) async -> MobileLoginStatusResponse? {
        authError = nil
        do {
            let serverURL = try URL.controlServer(from: payload.serverURL)
            guard let secret = mobileLoginSecrets[payload.loginToken] else {
                authError = String(localized: "登录已失效，请重新登录。")
                return nil
            }
            return try await v1Runtime.auth.mobileLoginStatus(
                serverURL: serverURL.absoluteString,
                loginToken: payload.loginToken,
                requestSecret: secret
            )
        } catch {
            authError = error.localizedDescription
            return nil
        }
    }

    func exchangeMobileLogin(payload: MobileLoginPayload, showSignedInRoute: Bool = true) async {
        authError = nil
        isWorking = true
        defer { isWorking = false }
        do {
            await signOutTask?.value
            signOutTask = nil
            let serverURL = try URL.controlServer(from: payload.serverURL)
            guard let secret = mobileLoginSecrets[payload.loginToken] else {
                authError = String(localized: "登录已失效，请重新登录。")
                return
            }
            let user = try await v1Runtime.auth.completeMobileLogin(
                serverURL: serverURL.absoluteString,
                userID: payload.userID,
                loginToken: payload.loginToken,
                requestSecret: secret
            )
            mobileLoginSecrets.removeValue(forKey: payload.loginToken)
            try Task.checkCancellation()
            await finishLogin(user: user, serverURL: serverURL, authMode: nil, showSignedInRoute: showSignedInRoute)
        } catch {
            if !Task.isCancelled { authError = error.localizedDescription }
        }
    }

    func refreshDashboardIfStale(minimumInterval: TimeInterval = 1.5) async {
        if dashboardLoading.untrackedIsLoading { return }
        if let lastDashboardRefreshAt,
           Date().timeIntervalSince(lastDashboardRefreshAt) < minimumInterval
        {
            return
        }
        await refreshDashboard()
    }

    func refreshDashboard() async {
        guard let services = makeV2Services() else { return }
        await services.dashboardRepository.refresh()
        if cachedServices === services { lastDashboardRefreshAt = Date() }
    }

    /// Wiki uses the same account-scoped services as chat; nil while signed
    /// out or before the server/account are configured.
    func makeWikiClient() -> WikiClient? {
        guard let services = makeV2Services() else { return nil }
        return WikiClient(files: services.workspaceFiles, realtime: services.wikiRealtime)
    }

    /// Fills the new-session composer with the Wiki kickoff message. Returns
    /// false when the composer already holds text or attachments: the user's
    /// draft always wins over the template.
    @discardableResult
    func prefillNewSessionDraft(_ text: String) -> Bool {
        guard let services = makeV2Services() else { return false }
        let draft = services.newSession.draft
        guard draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              draft.attachments.isEmpty
        else { return false }
        draft.text = text
        return true
    }

    private func syncDashboard(_ services: V2ClientServices) {
        guard cachedServices === services else { return }
        // With the local library on, list data belongs to it: the in-memory
        // repository keeps only the scalar flags this path publishes.
        let libraryMode = activeDashboardLibrary != nil
#if AFIELD_TIMELINE_PROBE
        let probeStart = CFAbsoluteTimeGetCurrent()
#endif
        let repository = services.dashboardRepository
        // Each tracked write invalidates every view reading that property; only publish real changes.
        // The comparisons read the macro's backing storage (`_x`), not the
        // tracked accessor: this runs synchronously from callbacks that can
        // fire inside a SwiftUI update (the read coordinator's `onChange`
        // from the shell's visible-session sync on each return to the
        // foreground), and a tracked read there subscribed the shell to
        // `isDashboardLoading` (b2033 log: one `ChatShellView` rebuild per
        // foreground on `\AppState.isDashboardLoading`, after the shell
        // itself stopped reading it).
        if !libraryMode {
            if _connectors != repository.connectors {
                connectors = repository.connectors
                // The untracked mirror, not the tracked accessor: this call
                // runs synchronously from callbacks that can fire inside a
                // SwiftUI update (see the note above).
                ConnectorNameMemo.remember(_connectors)
            }
            if _projects != repository.projects { projects = repository.projects }
        }
#if AFIELD_TIMELINE_PROBE
        let probeFromSessions = CFAbsoluteTimeGetCurrent()
#endif
        var sessionsChanged = false
        if !libraryMode {
            sessionsChanged = _sessions != repository.sessions
            if sessionsChanged { sessions = repository.sessions }
        }
#if AFIELD_TIMELINE_PROBE
        let probeCompared = CFAbsoluteTimeGetCurrent()
#endif
        if dashboardLoading.untrackedIsLoading != repository.isLoading {
            dashboardLoading.untrackedIsLoading = repository.isLoading
            dashboardLoading.isLoading = repository.isLoading
        }
        if _hasLoadedConnectors != repository.hasLoaded { hasLoadedConnectors = repository.hasLoaded }
        if _hasLoadedSessions != repository.hasLoaded { hasLoadedSessions = repository.hasLoaded }
        if _dashboardError != repository.error { dashboardError = repository.error }
        if _connectorsError != repository.error { connectorsError = repository.error }
        if _sessionsError != repository.error { sessionsError = repository.error }
        services.sessionReads.setActive(!isInBackground)
        services.sessionReads.updateConnectivity(repository.isFresh ? services.connectivity.status : .init(availability: .offline))
        if !libraryMode {
            services.sessionRepository.applyMetadata(_sessions)
            services.updateAgentConnections()
            if repository.hasLoaded {
                services.newSession.updateProjects(_projects)
                services.newSession.updateConnectors(_connectors)
            }
        }
#if AFIELD_TIMELINE_PROBE
        // The same landing that produces the Devices scroll hitch (b1718:
        // 31–48 ms, one per snapshot). Split compare vs everything else.
        let probeTotal = (CFAbsoluteTimeGetCurrent() - probeStart) * 1000
        if probeTotal >= 3 {
            ClientDiagnosticsLog.shared.record(
                kind: "dashboard.sync.slow",
                detail: [
                    "ms": String(format: "%.1f", probeTotal),
                    "compare": String(format: "%.1f", (probeCompared - probeFromSessions) * 1000),
                    "tail": String(format: "%.1f", (CFAbsoluteTimeGetCurrent() - probeCompared) * 1000),
                    "sessionsChanged": sessionsChanged ? "1" : "0",
                    "sessions": String(sessions.count),
                ],
                dedupe: false)
        }
#endif
    }

    /// Starts the v1 Control-plane device directory: a list snapshot plus the
    /// live `watch_devices` stream that keeps presence and device metadata
    /// current. Replaces the legacy `/api/v2` dashboard WebSocket.
    func startDashboardUpdates() {
        guard dashboardUpdatesTask == nil, !isInBackground, route == .signedIn else { return }
        guard let services = makeV2Services() else { return }
        guard services.connectivity.status.availability != .offline else { return }

        let token = UUID()
        let directory = services.deviceDirectory
        dashboardUpdatesToken = token
        dashboardUpdatesTask = Task { [weak self] in
            guard let self else { return }
            // Path availability is a scheduling hint: hold the stream until the
            // monitor reports (bounded), and skip the attempt entirely while
            // the path is known to be down. A later connectivity change
            // restarts this task.
            guard await services.connectivity.waitUntilOnline() else {
                // Only the task that still owns the registration may clear it;
                // an offline→online flip can already have replaced it.
                if self.cachedServices === services, self.dashboardUpdatesToken == token {
                    self.dashboardUpdatesTask = nil
                    self.dashboardUpdatesToken = nil
                }
                return
            }
            let stream = await directory.updates()
            await directory.start()
            for await event in stream {
                guard !Task.isCancelled, self.dashboardUpdatesToken == token else { return }
                switch event {
                case let .changed(update):
                    await self.applyDeviceDirectoryUpdate(update, services: services)
                case let .failed(message):
                    ClientDiagnosticsLog.shared.record(
                        kind: "device.watch.error",
                        detail: ["message": message],
                        dedupe: true)
                }
            }
            if self.dashboardUpdatesToken == token {
                self.dashboardUpdatesTask = nil
                self.dashboardUpdatesToken = nil
            }
        }

        let v1Token = UUID()
        let dashboardV1 = services.dashboardV1
        dashboardV1UpdatesToken = v1Token
        dashboardV1UpdatesTask = Task { [weak self] in
            guard let self else { return }
            guard await services.connectivity.waitUntilOnline() else {
                if self.cachedServices === services, self.dashboardV1UpdatesToken == v1Token {
                    self.dashboardV1UpdatesTask = nil
                    self.dashboardV1UpdatesToken = nil
                }
                return
            }
            let stream = await dashboardV1.updates()
            for await snapshot in stream {
                guard !Task.isCancelled, self.dashboardV1UpdatesToken == v1Token else { return }
                services.dashboardRepository.applyLive(
                    projects: snapshot.projects,
                    sessions: snapshot.sessions,
                    authoritativeSessionDeviceIDs: snapshot.authoritativeSessionDeviceIDs,
                    authoritativeProjectDeviceIDs: snapshot.authoritativeProjectDeviceIDs
                )
            }
            if self.dashboardV1UpdatesToken == v1Token {
                self.dashboardV1UpdatesTask = nil
                self.dashboardV1UpdatesToken = nil
            }
        }
    }

    /// Detaches the UI consumer. The directory's watch loop keeps running for
    /// this services lifetime (bounded buffer, refreshed on re-attach) and is
    /// stopped by `V2ClientServices` teardown at sign-out / scope switch, so a
    /// fast background→foreground flip can never cancel the new consumer.
    private func cancelDashboardUpdates() {
        dashboardUpdatesTask?.cancel()
        dashboardUpdatesTask = nil
        dashboardUpdatesToken = nil
        dashboardV1UpdatesTask?.cancel()
        dashboardV1UpdatesTask = nil
        dashboardV1UpdatesToken = nil
    }

    /// Applies one v1 device directory update: syncs tunnel mode hints and
    /// trust name hints, prunes removed devices (tunnel + caches + dashboard
    /// rows), and publishes the mapped connector list.
    private func applyDeviceDirectoryUpdate(
        _ update: DeviceDirectoryUpdate,
        services: V2ClientServices
    ) async {
        guard cachedServices === services else { return }
        let records = update.devices
        await v1Runtime.pool.updateModeHints(records)
        v1Runtime.trust.syncDeviceNameHints(from: records)
        switch update.change {
        case let .snapshot(removedDeviceIDs):
            await handleDeviceRemovals(removedDeviceIDs, services: services)
            let cache = coreLocalCache(for: services)
            await cache.pruneSessionSlices(keeping: Set(records.map(\.id)))
        case let .upsert(previous, device):
            let transition = DeviceSync.classifyDeviceUpsertTransition(
                previous: previous,
                next: device,
                hasTrust: v1Runtime.trust.record(for: device.id) != nil,
                isActivatedEncrypted: false
            )
            // Any normal -> encrypted switch invalidates plaintext cached
            // snapshots, trusted or not (encrypted devices are not activated
            // in this build).
            let switchedToEncrypted = previous?.modeHint != "encrypted"
                && device.modeHint == "encrypted"
            if transition.wentOffline || switchedToEncrypted || transition.switchedToNormal {
                await v1Runtime.pool.invalidate(deviceID: device.id)
            }
            if switchedToEncrypted || transition.switchedToEncryptedUnpaired {
                await handleDeviceRemovals([device.id], services: services)
            }
        case let .removed(deviceID, _):
            await handleDeviceRemovals([deviceID], services: services)
        }
        let connectors = records.map {
            DeviceConnectorMapper.connector(from: $0, accountID: services.scope.accountID)
        }
        services.dashboardRepository.applyConnectors(connectors)
        await services.dashboardV1.setDevices(connectors)
    }

    /// Drops every local trace of devices removed from the account: live
    /// sessions, dashboard rows (connector + projects + sessions), name memo,
    /// pooled tunnel and the core per-device cache slice/snapshots.
    private func handleDeviceRemovals(_ ids: [String], services: V2ClientServices) async {
        let unique = Array(Set(ids))
        guard !unique.isEmpty else { return }
        let removed = Set(unique)
        let sessionIDs = sessions.filter { removed.contains($0.connectorId) }.map(\.id)
        if !sessionIDs.isEmpty {
            services.sessionRepository.remove(sessionIds: sessionIDs)
        }
        for id in unique {
            services.dashboardRepository.removeConnector(id)
            ConnectorNameMemo.remove(id)
            await v1Runtime.pool.invalidate(deviceID: id)
            await services.aapSession.forgetDevice(id)
            let cache = coreLocalCache(for: services)
            await cache.deleteSessionSlice(deviceID: id)
        }
        await services.dashboardV1.forgetDevices(removed)
    }

    private func coreLocalCache(for services: V2ClientServices) -> AfieldClientCore.LocalCache {
        AfieldClientCore.LocalCache.forScope(
            serverURL: services.scope.serverURL,
            accountID: services.scope.accountID
        )
    }

    func renameSession(sessionId: V2SessionID, title: String) async -> Bool {
        sessionActionError = nil
        guard let services = makeV2Services() else {
            sessionActionError = String(localized: "The signed-in server is unavailable.")
            return false
        }
        do {
            let updated = try await services.dashboard.renameSession(sessionId: sessionId, title: title)
            guard cachedServices === services else { return false }
            updateSession(updated)
            return true
        } catch {
            sessionActionError = error.localizedDescription
            return false
        }
    }

    func setVisibleSession(_ sessionId: V2SessionID?) {
        guard route == .signedIn else { return }
        visibleSessionID = sessionId
        NotificationService.shared.setVisibleSession(sessionId)
        makeV2Services()?.sessionReads.setVisibleSession(sessionId?.hasPrefix("local:") == true ? nil : sessionId)
    }

    /// The shell's scene-independent "reader is here" session. It survives the
    /// app leaving the foreground, unlike `visibleSessionID`.
    func setWatchedSession(_ sessionId: V2SessionID?) {
        watchedSessionID = sessionId?.hasPrefix("local:") == true ? nil : sessionId
    }

    /// Server/account scope the tab shell restores its pane state against.
    var clientScope: V2ClientScope? {
        guard let serverURL, let me else { return nil }
        return V2ClientScope(serverURL: serverURL, accountID: me.userId)
    }

    /// Account-scoped directory for the Wiki offline mirror: cached note
    /// bodies must never cross accounts. Signed-out sessions get their own
    /// empty bucket.
    var wikiMirrorDirectory: URL {
        let base = URL.applicationSupportDirectory
            .appendingPathComponent("Afield/WikiMirror/v1", isDirectory: true)
        guard let scope = clientScope else {
            return base.appendingPathComponent("signed-out", isDirectory: true)
        }
        return base.appendingPathComponent(V2RestorationStore.scopeKey(scope), isDirectory: true)
    }

    func shellPanes(in scope: V2ClientScope) -> ShellPanesModel {
        restoration.panes(in: scope)
    }

    func saveShellPanes(_ panes: ShellPanesModel, in scope: V2ClientScope) {
        restoration.save(panes: panes, in: scope)
    }

    func setSessionPinned(sessionId: V2SessionID, pinned: Bool) async -> Bool {
        sessionActionError = nil
        guard let services = makeV2Services() else {
            sessionActionError = String(localized: "The signed-in server is unavailable.")
            return false
        }
        do {
            let updated = try await services.dashboard.setSessionPinned(sessionId: sessionId, pinned: pinned)
            guard cachedServices === services else { return false }
            updateSession(updated)
            await services.localStore.updatePinned([sessionId: pinned])
            return true
        } catch {
            sessionActionError = error.localizedDescription
            return false
        }
    }

    func setSessionArchived(sessionId: V2SessionID, archived: Bool) async -> Bool {
        await setSessionsArchived(sessionIds: [sessionId], archived: archived)
    }

    func setSessionsArchived(sessionIds: [V2SessionID], archived: Bool) async -> Bool {
        sessionActionError = nil
        guard let services = makeV2Services() else {
            sessionActionError = String(localized: "The signed-in server is unavailable.")
            return false
        }
        do {
            let updatedSessions = if archived {
                try await services.dashboard.archive(sessionIds: sessionIds)
            } else {
                try await services.dashboard.unarchive(sessionIds: sessionIds)
            }
            guard cachedServices === services else { return false }
            for updated in updatedSessions {
                updateSession(updated)
            }
            return true
        } catch {
            sessionActionError = error.localizedDescription
            return false
        }
    }

    func dismissSessionActionError() {
        sessionActionError = nil
    }

    /// Performs authenticated network I/O and refreshes the current account profile.
    func refreshAccount() async -> Bool {
        guard !isAccountWorking else { return false }
        accountError = nil
        guard let services = makeV2Services() else {
            accountError = String(localized: "The signed-in server is unavailable.")
            return false
        }
        isAccountWorking = true
        defer { isAccountWorking = false }
        do {
            let profile = try await services.account.profile()
            guard cachedServices === services else { return false }
            me = profile
            return true
        } catch {
            // A cancelled call (pull-to-refresh released, sheet closed) is not
            // a failure; it surfaced as 「未能完成操作。(Swift.CancellationError)」
            // (pp 2026-12-06 IMG_0183).
            if !Self.isAccountCancellation(error) { accountError = error.localizedDescription }
            return false
        }
    }

    /// Performs authenticated network I/O and replaces the stored account avatar.
    func updateAccountAvatar(dataURL: String) async -> Bool {
        guard !isAccountWorking else { return false }
        accountError = nil
        guard let services = makeV2Services() else {
            accountError = String(localized: "The signed-in server is unavailable.")
            return false
        }
        isAccountWorking = true
        defer { isAccountWorking = false }
        do {
            let profile = try await services.account.updateAvatar(dataURL: dataURL)
            guard cachedServices === services else { return false }
            me = profile
            return true
        } catch {
            // A cancelled call (pull-to-refresh released, sheet closed) is not
            // a failure; it surfaced as 「未能完成操作。(Swift.CancellationError)」
            // (pp 2026-12-06 IMG_0183).
            if !Self.isAccountCancellation(error) { accountError = error.localizedDescription }
            return false
        }
    }

    /// Performs authenticated network I/O and removes the stored account avatar.
    func clearAccountAvatar() async -> Bool {
        guard !isAccountWorking else { return false }
        accountError = nil
        guard let services = makeV2Services() else {
            accountError = String(localized: "The signed-in server is unavailable.")
            return false
        }
        isAccountWorking = true
        defer { isAccountWorking = false }
        do {
            let profile = try await services.account.clearAvatar()
            guard cachedServices === services else { return false }
            me = profile
            return true
        } catch {
            // A cancelled call (pull-to-refresh released, sheet closed) is not
            // a failure; it surfaced as 「未能完成操作。(Swift.CancellationError)」
            // (pp 2026-12-06 IMG_0183).
            if !Self.isAccountCancellation(error) { accountError = error.localizedDescription }
            return false
        }
    }

    /// Performs authenticated network I/O and changes the current account password.
    func changeAccountPassword(newPassword: String, confirmation: String) async -> Bool {
        guard !isAccountWorking else { return false }
        accountError = nil
        guard let services = makeV2Services() else {
            accountError = String(localized: "The signed-in server is unavailable.")
            return false
        }
        isAccountWorking = true
        defer { isAccountWorking = false }
        do {
            try await services.account.changePassword(
                newPassword: newPassword,
                confirmation: confirmation
            )
            return true
        } catch {
            // A cancelled call (pull-to-refresh released, sheet closed) is not
            // a failure; it surfaced as 「未能完成操作。(Swift.CancellationError)」
            // (pp 2026-12-06 IMG_0183).
            if !Self.isAccountCancellation(error) { accountError = error.localizedDescription }
            return false
        }
    }

    /// Same rule as `WikiModel.isCancellation`: Swift cancellation or a
    /// cancelled URL load.
    nonisolated static func isAccountCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    func accountAuthConfig() async throws -> AuthConfig {
        guard let services = makeV2Services() else {
            throw APIClientError.invalidServerURL
        }
        let config = try await services.account.authConfig()
        serverAuthMode = config.authMode
        return config
    }

    func updateAccountProfile(displayName: String) async throws {
        guard let services = makeV2Services() else {
            throw APIClientError.invalidServerURL
        }
        let profile = try await services.account.updateProfile(displayName: displayName)
        guard cachedServices === services else { throw CancellationError() }
        me = profile
    }

    func sendAccountEmailCode(email: String) async throws -> V2EmailCodeResponse {
        guard let services = makeV2Services() else {
            throw APIClientError.invalidServerURL
        }
        return try await services.account.sendEmailCode(email: email)
    }

    func bindAccountEmail(email: String, code: String?) async throws {
        guard let services = makeV2Services() else {
            throw APIClientError.invalidServerURL
        }
        let profile = try await services.account.bindEmail(email: email, code: code)
        guard cachedServices === services else { throw CancellationError() }
        me = profile
    }

    func dismissAccountError() {
        accountError = nil
    }

    /// Looks up a pending CLI/Desktop device-login code so the user can
    /// confirm which machine is asking to sign in.
    func previewDeviceAuthorization(code: String) async throws -> DeviceAuthPreviewResponse {
        let formatted = SASProtocol.formatCode(code) ?? code
        return try await v1Runtime.auth.previewDeviceAuthorization(userCode: formatted)
    }

    /// Approves a pending device-login code. The device then polls, signs in
    /// and appears in the device directory through its own watch upsert.
    @discardableResult
    func claimDeviceAuthorization(code: String) async throws -> DeviceAuthClaimResponse {
        let formatted = SASProtocol.formatCode(code) ?? code
        let response = try await v1Runtime.auth.claimDeviceAuthorization(userCode: formatted)
        await refreshDashboard()
        return response
    }

    var deviceManagementService: V2DeviceManagementService? {
        makeV2Services()?.deviceManagement
    }

    var workspaceFilesService: V2WorkspaceFilesService? {
        makeV2Services()?.workspaceFiles
    }

    func updateSession(_ updated: V2SessionMeta) {
        cachedServices?.dashboardRepository.upsert([updated])
    }

    func updateConnector(_ updated: V2Connector) {
        cachedServices?.dashboardRepository.upsertConnector(updated)
    }

    func removeConnector(connectorId: V2ConnectorID) {
        let sessionIDs = sessions.filter { $0.connectorId == connectorId }.map(\.id)
        if !sessionIDs.isEmpty {
            cachedServices?.sessionRepository.remove(sessionIds: sessionIDs)
        }
        cachedServices?.dashboardRepository.removeConnector(connectorId)
        ConnectorNameMemo.remove(connectorId)
        let runtime = v1Runtime
        let cache = cachedServices.map { coreLocalCache(for: $0) }
        let aapSession = cachedServices?.aapSession
        Task {
            await runtime.pool.invalidate(deviceID: connectorId)
            await aapSession?.forgetDevice(connectorId)
            await cache?.deleteSessionSlice(deviceID: connectorId)
        }
    }

    func updateSessions(_ updated: [V2SessionMeta]) {
        cachedServices?.dashboardRepository.upsert(updated)
    }

    func signOut(showSignedOutRoute: Bool = true) {
        do {
            try signOutAndDeleteCredentials(showSignedOutRoute: showSignedOutRoute)
        } catch {
            authError = error.localizedDescription
        }
    }

    /// Clears every authenticated in-memory record immediately, then signs the
    /// shared v1 AuthSession out (local persistence + server refresh revoke)
    /// and closes its router/tunnel connections.
    func signOutAndDeleteCredentials(showSignedOutRoute: Bool = true) throws {
        try? legacyKeychain.delete(account: legacyTokenAccount)
        // Persist the unregister intent before clearing state so a failed or
        // interrupted DELETE still retries on the next signed-in sync.
        pushRegistration.noteSignOutUnregisterIntent()
        clearAuthenticatedState(showSignedOutRoute: showSignedOutRoute)
        let runtime = v1Runtime
        let registration = pushRegistration
        let previous = signOutTask
        signOutTask = Task {
            await previous?.value
            // Unregister while the session token is still valid: DELETE
            // /push/token needs authorization before AuthSession clears.
            await registration.unregisterForSignOut()
            await runtime.auth.signOut()
            await runtime.closeConnections()
        }
    }

    private func clearAuthenticatedState(showSignedOutRoute: Bool = true) {
        cancelDashboardUpdates()
        authenticationEpoch = UUID(); accountSyncID = UUID()
        accountSyncTask?.cancel(); accountSyncTask = nil; isRetryingServerConnection = false
        restoration.clear(scope: cachedServices?.scope)
        dashboardLibrary?.stop()
        dashboardLibrary = nil
        dashboardIngestTask?.cancel(); dashboardIngestTask = nil
        pendingDashboardInput = nil
        cachedServices?.shutdown(removingCache: true)
        cachedServices = nil
        chatSelection = .newSession; restoreConnectionError = nil
        lastCreationBind = nil
        notificationTarget = nil
        notificationLaunch.discard()
        visibleSessionID = nil
        watchedSessionID = nil
        mobileLoginSecrets = [:]
        NotificationService.shared.reset()
        pushRegistration.resetLocalState()
        me = nil
        serverURL = nil
        serverAuthMode = nil
        connectors = []
        sessions = []
        projects = []
        ConnectorNameMemo.clear()
        RuntimeFreshnessMemo.clear()
        ModelPickerMemory.clear()
        dashboardLoading.untrackedIsLoading = false
        dashboardLoading.isLoading = false
        hasLoadedConnectors = false
        hasLoadedSessions = false
        lastDashboardRefreshAt = nil
        dashboardError = nil
        sessionsError = nil
        connectorsError = nil
        sessionActionError = nil
        isAccountWorking = false
        accountError = nil
        authError = nil
        if showSignedOutRoute {
            route = .signedOut
        }
    }

    /// AuthSession clears itself on a definitive refresh rejection; mirror that
    /// into the app state and return to the sign-in screen with the reason.
    private func handleAuthEvent(_ event: AuthSessionEvent) {
        switch event {
        case .authCleared:
            clearAuthenticatedState(showSignedOutRoute: true)
            authError = String(localized: "登录已失效，请重新登录。")
            let runtime = v1Runtime
            Task { await runtime.closeConnections() }
        }
    }

    func showSignedOutRoute() {
        route = .signedOut
    }

    func showSignedInRoute() async {
        route = .signedIn
        await refreshDashboard()
        startDashboardUpdates()
        pushRegistration.syncRegistration(reason: "signedIn")
    }

    func activateSignedInRoute() {
        route = .signedIn
        Task {
            await refreshDashboard()
            startDashboardUpdates()
        }
        pushRegistration.syncRegistration(reason: "signedIn")
    }

    /// Single-flight dashboard ingest: one store transaction at a time; only
    /// the newest pending snapshot is kept.
    private func enqueueDashboardIngest(_ input: DashboardIngestInput,
                                        library: DashboardLibrary) {
        pendingDashboardInput = input
        guard dashboardIngestTask == nil else { return }
        dashboardIngestTask = Task { [weak self, weak library] in
            guard let self, let library else { return }
            while !Task.isCancelled, let next = self.pendingDashboardInput {
                self.pendingDashboardInput = nil
                _ = await library.ingest(next)
            }
            // A cancelled (superseded) task must not clear the new task's
            // handle: only the current owner clears it.
            if !Task.isCancelled { self.dashboardIngestTask = nil }
        }
    }

    /// Library publish → the properties the rest of the app still reads.
    /// The element views move to the library itself in P3; until then this is
    /// the single bridge.
    private func applyLibraryRows(_ rows: DashboardRows, services: V2ClientServices) {
        ConnectorNameMemo.remember(rows.connectors)
        if connectors != rows.connectors { connectors = rows.connectors }
        if projects != rows.projects { projects = rows.projects }
        if sessions != rows.sessions { sessions = rows.sessions }
        // Only connectors stay mirrored: services' online checks read them.
        // Project/session lists are read from the library by their views.
        services.dashboardRepository.noteLibraryConnectors(rows.connectors)
        services.dashboardRepository.noteLibrarySessions(rows.sessions)
        services.sessionRepository.applyMetadata(sessions)
        services.updateAgentConnections()
        if services.dashboardRepository.hasLoaded {
            services.newSession.updateProjects(projects)
            services.newSession.updateConnectors(connectors)
        }
    }

    private func startNotificationLongPolling(services: V2ClientServices) {
        guard NotificationSettings.isEnabled else { return }
        notificationPollTask?.cancel()
        notificationPollTask = Task { @MainActor [weak self] in
            // The server holds the request until a record outside this set
            // appears. Sending it is what makes the wait long: a live turn
            // emits dashboard events every second, and without `known` the
            // server answered each one with the same unread record.
            var poll = NotificationPollBackoff()
            let hold = 25
            // Failures (server not deployed, offline, 5xx) back off
            // exponentially so a broken route cannot tight-loop every second;
            // a successful response resets the ladder.
            var failureDelay: TimeInterval = 1
            while !Task.isCancelled {
                guard !Task.isCancelled, let self,
                      self.autoKeepAlive, self.isInBackground else { return }
                do {
                    // The server holds this up to 25 s and answers the moment
                    // a new record exists: delivery within a second, two
                    // requests a minute. The shared session's 30 s request
                    // timeout leaves margin; foregrounding cancels the held
                    // request.
                    let started = ContinuousClock.now
                    let response = try await services.notificationAPI.notifications(
                        wait: hold,
                        known: poll.known
                    )
                    let elapsed = started.duration(to: .now)
                    guard !Task.isCancelled, self.autoKeepAlive,
                          self.isInBackground else { return }
                    failureDelay = 1
                    ClientDiagnosticsLog.shared.record(
                        kind: "notification.longpoll",
                        detail: ["records": String(response.notifications.count)],
                        dedupe: false)
                    NotificationService.shared.handle(
                        records: response.notifications,
                        serverTime: response.serverTime)
                    // Keep the newest ids the server can accept (its `known`
                    // cap is 128). Dropping ids made the server treat them as
                    // unseen and answer at once; a round that still returns
                    // immediately without teaching a new id now backs off
                    // instead of re-requesting in a tight loop.
                    let sleep = poll.ingest(
                        responseIDs: response.notifications.map(\.id),
                        wasImmediate: elapsed < .seconds(hold))
                    if sleep > 0 {
                        try? await Task.sleep(for: .seconds(sleep))
                    }
                } catch {
                    if Task.isCancelled { return }
                    ClientDiagnosticsLog.shared.record(
                        kind: "notification.longpoll",
                        detail: ["error": "1", "backoff": String(Int(failureDelay))],
                        dedupe: true)
                    try? await Task.sleep(for: .seconds(failureDelay))
                    failureDelay = min(failureDelay * 2, 30)
                }
            }
        }
    }

    private func stopNotificationPolling() {
        notificationPollTask?.cancel()
        notificationPollTask = nil
    }

    private func startForegroundNotificationCatchUp(services: V2ClientServices) {
        guard NotificationSettings.isEnabled else { return }
        notificationCatchUpTask?.cancel()
        notificationCatchUpTask = Task { @MainActor [weak self] in
            for delay in [0, 5, 15] {
                if delay > 0 {
                    try? await Task.sleep(for: .seconds(delay))
                }
                guard !Task.isCancelled, self != nil else { return }
                do {
                    let response = try await services.notificationAPI.notifications()
                    ClientDiagnosticsLog.shared.record(
                        kind: "notification.catchup",
                        detail: ["records": String(response.notifications.count)],
                        dedupe: false)
                    NotificationService.shared.handle(
                        records: response.notifications,
                        serverTime: response.serverTime)
                } catch {
                    ClientDiagnosticsLog.shared.record(
                        kind: "notification.catchup",
                        detail: ["error": "1"],
                        dedupe: true)
                }
            }
        }
    }

    private func isAuthenticationFailure(_ error: Error) -> Bool {
        if let error = error as? ControlHTTPError {
            switch error {
            case .unauthorized, .forbidden:
                return true
            default:
                return false
            }
        }
        guard case let APIClientError.server(status, _) = error else { return false }
        return status == 401 || status == 403
    }

    var sessionRepository: V2SessionRepository? { makeV2Services()?.sessionRepository }
    var nativeChatServices: V2ClientServices? { makeV2Services() }

    func sessionModel(id: V2SessionID) -> V2SessionModel? { sessionRepository?.session(id: id) }

    func setAppInBackground(_ background: Bool) {
        if background {
            // Capture the session still on screen before any scene-visibility
            // callback clears it; records created while it was visible must
            // not be re-bannered when the app backgrounds.
            NotificationService.shared.appDidEnterBackground(
                visibleSessionId: visibleSessionID ?? watchedSessionID)
        }
        isInBackground = background
        NotificationService.shared.appInForeground = !background
        if !background {
            NotificationService.shared.refreshAuthorization()
            // A banner delivered while the app was away for the conversation
            // still on screen is stale now; the same consume path withdraws it.
            NotificationService.shared.appDidBecomeForeground()
            if NotificationSettings.isEnabled {
                pushRegistration.syncRegistration(reason: "foreground")
            } else {
                pushRegistration.ensureUnregistered(reason: "foreground")
            }
        }
        cachedServices?.sessionReads.setActive(!background)
        if background {
            accountSyncID = UUID(); accountSyncTask?.cancel(); accountSyncTask = nil; isRetryingServerConnection = false
            if let services = cachedServices {
                // Drafts, queued sends and the last streamed rows are written
                // before the app can be suspended or killed, then the cache
                // limit is enforced. The assertion asks iOS for the few
                // seconds this needs.
                let selection = chatSelection
                let assertion = BackgroundWorkAssertion(name: "afield.cache.background")
                Task {
                    await services.backgroundCacheMaintenance(selection: selection)
                    assertion.end()
                }
            }
            // P3 常驻: hold the ladder and the long poll for the whole
            // background window, not only while a turn is live — a turn that
            // starts after the user leaves (scheduled task, another device)
            // still notifies. The dashboard websocket stays foreground-only;
            // the long-poll response carries what the reader needs.
            // No ladder on the login screen: a signed-out install (or one
            // whose account has no services yet) has nothing to notify about,
            // and silent audio there is both wasted battery and an App Store
            // 2.5.4 risk. The policy is pure so the matrix stays testable in
            // ClientCore; see `BackgroundKeepAlivePolicy`.
            //
            // The signed-in fact is `me != nil`, not `route == .signedIn`:
            // restoreSession sets `me` before awaiting restoreCache and only
            // then flips the route, so a background entry inside that await
            // would otherwise skip the ladder and never re-evaluate (the
            // ladder only starts here). Sign-out clears `me` before the route,
            // so the login screen still reads false.
            let notificationsKeepAlive = BackgroundKeepAlivePolicy.notificationsKeepAlive(
                isEnabled: NotificationSettings.isEnabled,
                authorizationGranted: NotificationService.shared.authorizationGranted,
                isSignedIn: me != nil,
                hasServices: cachedServices != nil)
            // Phone control must survive the app leaving the foreground even
            // when notifications are off: the user expects the Mac to drive a
            // phone that is in their pocket. KeepAlive is the same ladder.
            let phoneBridgeKeepAlive = cachedServices?.phoneBridge.isEnabled == true
                && (cachedServices?.phoneBridge.isFatalError ?? false) == false
            let keepAlive = notificationsKeepAlive || phoneBridgeKeepAlive
            cancelDashboardUpdates()
            // A stop still pending from the last foreground: the ladder is
            // still up, so `start()` below keeps it as is.
            let pendingKeepAliveStop = keepAliveStopTask != nil
            keepAliveStopTask?.cancel()
            keepAliveStopTask = nil
            if !keepAlive, pendingKeepAliveStop {
                KeepAliveCoordinator.shared.stop()
            }
            if keepAlive {
                KeepAliveCoordinator.shared.start()
                autoKeepAlive = true
                if notificationsKeepAlive, let services = cachedServices {
                    startNotificationLongPolling(services: services)
                }
            }
            // The conversation the user is watching stays on the wire under a
            // UIKit background task (official BackgroundReader, 20 s limit);
            // every other session socket closes now. With the user's "keep
            // the current session updating" switch on, Afield never closes it
            // (iOS suspending the process does); off, it closes when the
            // read ends (timeout / expired / refused).
            let watchedSession: V2SessionID? = watchedSessionID ?? {
                if case let .session(id) = chatSelection { return id }
                return nil
            }()
            let keepSessionSwitch = NotificationSettings.isEnabled
                && NotificationSettings.sessionSocketEnabled
            let keptSession: Set<V2SessionID> = watchedSession.map { [$0] } ?? []
            cachedServices?.sessionRepository.suspend(keeping: keptSession)
            if let watchedSession {
                let repository = cachedServices?.sessionRepository
                backgroundSessionReader.begin(
                    sessionID: watchedSession,
                    keepAlive: keepSessionSwitch,
                    ladder: keepAlive) { [weak self, weak repository] action, reason in
                    guard let self, self.isInBackground, action == .closeSocket else { return }
                    repository?.closeKeptSockets(reason: reason.rawValue)
                }
            }
        } else {
            backgroundSessionReader.end(.foreground)
            stopNotificationPolling()
            if let services = cachedServices {
                startForegroundNotificationCatchUp(services: services)
            }
            if autoKeepAlive {
                autoKeepAlive = false
                keepAliveStopTask?.cancel()
                keepAliveStopTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: Self.keepAliveForegroundStopDelay)
                    guard !Task.isCancelled, let self, !self.isInBackground else { return }
                    self.keepAliveStopTask = nil
                    KeepAliveCoordinator.shared.stop()
                }
            }
            cachedServices?.sessionRepository.resume()
            startDashboardUpdates()
            beginAccountSynchronization()
        }
    }

    private func makeV2Services() -> V2ClientServices? {
        guard
            let serverURL,
            let accountID = me?.userId
        else {
            return nil
        }
        let scope = V2ClientScope(serverURL: serverURL, accountID: accountID)
        if let cachedServices, cachedServices.scope == scope {
            return cachedServices
        }
        cancelDashboardUpdates()
        dashboardLoading.untrackedIsLoading = false
        dashboardLoading.isLoading = false
        cachedServices?.shutdown()
        let tokenProvider = AuthSessionTokenProvider(auth: v1Runtime.auth)
        let api = V2APIClient(
            serverURL: serverURL,
            tokenProvider: tokenProvider
        )
        let services = V2ClientServices(api: api, accountID: accountID, runtime: v1Runtime)
        cachedServices = services
        services.dashboardRepository.reconcile = { [weak services] in services?.sessionReads.ingest($0) ?? $0 }
        services.dashboardRepository.onChange = { [weak self, weak services] in
            guard let services else { return }
            self?.syncDashboard(services)
        }
        dashboardLibrary?.stop()
        dashboardIngestTask?.cancel(); dashboardIngestTask = nil
        pendingDashboardInput = nil
        services.dashboardRepository.onMutation = nil
        services.dashboardRepository.onSnapshot = nil
        if DashboardLibraryPreferences.isEnabled {
            let library = DashboardLibrary(store: services.localStore)
            // Publish-time projection only: the read coordinator's watermarks
            // are updated from the authoritative snapshot on the main actor.
            library.reconcile = { [weak services] in services?.sessionReads.project($0) ?? $0 }
            library.onPublish = { [weak self, weak services] rows in
                guard let self, let services, self.cachedServices === services else { return }
                self.applyLibraryRows(rows, services: services)
            }
            dashboardLibrary = library
            services.dashboardRepository.onMutation = { [weak library] mutation in
                guard let library else { return }
                Task { await library.apply(mutation) }
            }
            services.dashboardRepository.onSnapshot = { [weak self, weak library] connectors, projects, sessions in
                guard let self, let library else { return }
                self.enqueueDashboardIngest(
                    DashboardIngestInput(connectors: connectors,
                                         projects: projects,
                                         sessions: sessions),
                    library: library)
            }
            // Import the legacy JSON archive before observing, so the first
            // read already contains it (the import is an upsert, so a WS frame
            // landing first cannot erase those rows).
            Task { [weak library, weak services] in
                if let library, let services,
                   let archive = await services.localStore.dashboard() {
                    _ = await library.seedFromArchive(archive)
                }
                library?.start()
            }
        } else {
            dashboardLibrary = nil
        }
        services.onSelectPage = { [weak self] selection in self?.chatSelection = selection }
        services.onCreationBound = { [weak self] localID, serverID in
            guard let self else { return }
            self.lastCreationBind = CreationBind(localID: localID, serverID: serverID)
            if self.chatSelection == .session(localID) { self.chatSelection = .session(serverID) }
        }
        syncDashboard(services)
        services.sessionReads.setActive(!isInBackground)
        services.sessionReads.onChange = { [weak self, weak services] id in
            guard let self, let services, self.cachedServices === services else { return }
            guard let updated = services.sessionReads.projectedMeta(for: id)
                ?? self.sessions.first(where: { $0.id == id }) else { return }
            if let current = self.sessions.first(where: { $0.id == id }), current == updated {
                return
            }
            services.dashboardRepository.upsertReadProjection([updated])
        }
        services.sessionReads.setVisibleSession(visibleSessionID?.hasPrefix("local:") == true ? nil : visibleSessionID)
        if isInBackground {
            services.sessionRepository.suspend()
            // The scene can go to the background before the services exist
            // (launch restore); P3 keeps the poll up for the whole window.
            if autoKeepAlive { startNotificationLongPolling(services: services) }
        }
        services.onConnectivityChange = { [weak self, weak services] status in
            guard let self, let services, self.cachedServices === services else { return }
            if status.availability == .offline {
                self.cancelDashboardUpdates()
            } else {
                self.startDashboardUpdates()
                if self.restoreConnectionError != nil {
                    // Only re-probe the account once the path is usable; the
                    // wait is bounded and returns immediately when online.
                    Task { [weak self, weak services] in
                        guard let self, let services else { return }
                        guard await services.connectivity.waitUntilOnline() else { return }
                        guard self.cachedServices === services, self.restoreConnectionError != nil else { return }
                        self.beginAccountSynchronization(force: true)
                    }
                }
            }
        }
        return services
    }

    private func currentDeviceName() -> String {
        #if os(iOS)
        UIDevice.current.name
        #else
        Host.current().localizedName ?? "Afield iOS"
        #endif
    }
}

/// The watched session's background read (2026-12-07, official
/// `BackgroundReader`, RE round-bg-resume-20261207 §1.3): a UIKit background
/// task plus a 20 s limit. Whichever comes first of the limit, iOS's
/// expiration handler, or a refused task ends it; the caller then closes the
/// kept socket unless the user's keep switch is on
/// (`BackgroundSessionRead.action`). The foreground ends it without closing.
@MainActor
private final class BackgroundSessionReader {
    typealias Finish = (BackgroundSessionRead.Action, BackgroundSessionRead.EndReason) -> Void

    private var state = BackgroundSessionRead.State()
    private var limitTask: Task<Void, Never>?
    private var onFinish: Finish?
    private var sessionID: String?
    private var keepAlive = false
    #if os(iOS)
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    #endif

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func begin(sessionID: String, keepAlive: Bool, ladder: Bool, onFinish: @escaping Finish) {
        // A read left over from an earlier edge (no foreground in between)
        // ends first; its socket is the one `suspend(keeping:)` just reset.
        if state.isReading { end(.foreground) }
        state.reset()
        guard state.begin(at: now) else { return }
        self.sessionID = sessionID
        self.keepAlive = keepAlive
        self.onFinish = onFinish
        var refused = false
        #if os(iOS)
        identifier = UIApplication.shared.beginBackgroundTask(withName: "afield.session.backgroundRead") { [weak self] in
            self?.end(.expired)
        }
        refused = identifier == .invalid
        #endif
        ClientDiagnosticsLog.shared.record(
            kind: "session.background.read",
            sessionID: sessionID,
            detail: ["phase": "begin",
                     "keepAlive": keepAlive ? "1" : "0",
                     "ladder": ladder ? "1" : "0",
                     "limitS": String(Int(BackgroundSessionRead.limitSeconds)),
                     "task": refused ? "refused" : "ok"],
            dedupe: false)
        if refused {
            end(.refused)
            return
        }
        limitTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(BackgroundSessionRead.limitSeconds))
            guard !Task.isCancelled else { return }
            self?.end(.timeout)
        }
    }

    func end(_ reason: BackgroundSessionRead.EndReason) {
        guard let ended = state.end(reason, at: now) else { return }
        limitTask?.cancel()
        limitTask = nil
        let action = BackgroundSessionRead.action(on: reason, keepAlive: keepAlive)
        ClientDiagnosticsLog.shared.record(
            kind: "session.background.read",
            sessionID: sessionID,
            detail: ["phase": "end",
                     "reason": reason.rawValue,
                     "ms": String(Int((ended.seconds * 1000).rounded())),
                     "keepAlive": keepAlive ? "1" : "0",
                     "action": action.rawValue],
            dedupe: false)
        let finish = onFinish
        onFinish = nil
        finish?(action, reason)
        #if os(iOS)
        if identifier != .invalid {
            UIApplication.shared.endBackgroundTask(identifier)
            identifier = .invalid
        }
        #endif
        if reason == .foreground { state.reset() }
    }
}

/// Keeps the app running for a short piece of work after it leaves the
/// foreground (a cache flush). `end()` is idempotent, and iOS's expiry
/// handler ends it too.
@MainActor
private final class BackgroundWorkAssertion {
    #if os(iOS)
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    #endif

    init(name: String) {
        #if os(iOS)
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.end()
        }
        #endif
    }

    func end() {
        #if os(iOS)
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
        #endif
    }
}
