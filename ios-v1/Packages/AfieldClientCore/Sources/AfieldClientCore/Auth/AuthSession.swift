import CryptoKit
import Foundation
import Security

public struct PersistedAccountSession: Codable, Sendable, Hashable {
    public var serverURL: String
    public var user: UserView
    public var refreshToken: String
    /// `local` or `oidc`; nil for sessions created before the field existed.
    public var authMode: String?
    /// Direct OIDC sessions refresh against the provider token endpoint, not the control plane.
    public var oidcTokenEndpoint: String?
    public var oidcClientID: String?

    public init(
        serverURL: String,
        user: UserView,
        refreshToken: String,
        authMode: String? = nil,
        oidcTokenEndpoint: String? = nil,
        oidcClientID: String? = nil
    ) {
        self.serverURL = serverURL
        self.user = user
        self.refreshToken = refreshToken
        self.authMode = authMode
        self.oidcTokenEndpoint = oidcTokenEndpoint
        self.oidcClientID = oidcClientID
    }
}

/// Manages the authenticated user session with Keychain persistence and single-flight access-token refresh.
/// Connectivity errors never sign the user out; only a definitive 401 from `/auth/refresh` (or the
/// upstream OIDC token endpoint) clears credentials.
public actor AuthSession {
    private static let persistedKey = "active_account_session_v1"
    public static let oidcRedirectURI = "afield://auth/oidc/callback"
    public static let oauthRedirectURI = "afield://auth/callback"

    private let store: any SecretStore
    private let identity: ClientIdentityStore
    private let urlSession: URLSession

    public private(set) var serverURL: URL?
    public private(set) var user: UserView?
    private var accessToken: String?
    private var accessTokenExpiresAt: Date?
    private var refreshToken: String?
    private var authMode: String?
    private var oidcTokenEndpoint: String?
    private var oidcClientID: String?
    private var refreshInFlight: Task<String, Error>?
    private var eventContinuations: [UUID: AsyncStream<AuthSessionEvent>.Continuation] = [:]

    public init(store: any SecretStore, identity: ClientIdentityStore, urlSession: URLSession = .shared) {
        self.store = store
        self.identity = identity
        self.urlSession = urlSession
        if let saved = try? store.value(PersistedAccountSession.self, for: Self.persistedKey),
           let url = URL(string: saved.serverURL)
        {
            self.serverURL = url
            self.user = saved.user
            self.refreshToken = saved.refreshToken
            self.authMode = saved.authMode
            self.oidcTokenEndpoint = saved.oidcTokenEndpoint
            self.oidcClientID = saved.oidcClientID
        }
    }

    public var isSignedIn: Bool {
        serverURL != nil && refreshToken != nil && user != nil
    }

    /// Offline snapshot of the persisted session (no network I/O).
    public func snapshot() -> AuthSessionSnapshot {
        AuthSessionSnapshot(serverURL: serverURL, user: user, isSignedIn: isSignedIn, authMode: authMode)
    }

    /// Session lifecycle events. Currently emits `.authCleared` when a definitive refresh failure
    /// wipes the local session, so the app can return to the sign-in screen.
    public func events() -> AsyncStream<AuthSessionEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            eventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeEventContinuation(id) }
            }
        }
    }

    private func removeEventContinuation(_ id: UUID) {
        eventContinuations.removeValue(forKey: id)
    }

    public func clientID() throws -> String {
        try identity.clientID()
    }

    public func httpClient() throws -> ControlHTTPClient {
        guard let serverURL else {
            throw ControlHTTPError.unauthorized("尚未登录服务器")
        }
        return try ControlHTTPClient(baseURL: serverURL, session: urlSession)
    }

    public func signInLocal(serverURL: String, email: String, password: String) async throws -> UserView {
        let http = try ControlHTTPClient(serverURLString: serverURL, session: urlSession)
        let cid = try identity.clientID()
        let response = try await http.login(email: email, password: password, clientID: cid)
        try applyTokenResponse(response, serverURL: http.baseURL, authMode: "local")
        return response.user
    }

    public func completeOAuth(serverURL: String, code: String, redirectURI: String, state: String) async throws -> UserView {
        let http = try ControlHTTPClient(serverURLString: serverURL, session: urlSession)
        let cid = try identity.clientID()
        let response = try await http.oauthCallback(code: code, redirectURI: redirectURI, state: state, clientID: cid)
        try applyTokenResponse(response, serverURL: http.baseURL, authMode: "local")
        return response.user
    }

    /// Starts the server-mediated OAuth login (local mode with a configured OAuth provider).
    public func startOAuthLogin(
        serverURL: String,
        redirectURI: String = AuthSession.oauthRedirectURI
    ) async throws -> OAuthStartResponse {
        let http = try ControlHTTPClient(serverURLString: serverURL, session: urlSession)
        return try await http.oauthStart(redirectURI: redirectURI)
    }

    public func registerLocal(
        serverURL: String,
        email: String,
        password: String,
        displayName: String = "",
        setupToken: String? = nil
    ) async throws -> UserView {
        let http = try ControlHTTPClient(serverURLString: serverURL, session: urlSession)
        let cid = try identity.clientID()
        let response = try await http.register(
            email: email,
            password: password,
            displayName: displayName,
            setupToken: setupToken,
            clientID: cid
        )
        try applyTokenResponse(response, serverURL: http.baseURL, authMode: "local")
        return response.user
    }

    public func completeTokenLogin(
        serverURL: String,
        response: AuthTokenResponse,
        authMode: String? = nil
    ) throws -> UserView {
        let http = try ControlHTTPClient(serverURLString: serverURL, session: urlSession)
        try applyTokenResponse(response, serverURL: http.baseURL, authMode: authMode)
        return response.user
    }

    // MARK: - RFC 8628 Device Flow

    public func startDeviceFlow(
        serverURL: String,
        clientName: String,
        accessLevel: String = "full",
        platform: String = "ios"
    ) async throws -> DeviceAuthStartResponse {
        let http = try ControlHTTPClient(serverURLString: serverURL, session: urlSession)
        return try await http.startDeviceFlow(accessLevel: accessLevel, clientName: clientName, platform: platform)
    }

    public func pollDeviceFlow(serverURL: String, deviceCode: String) async throws -> DeviceFlowPollOutcome {
        let http = try ControlHTTPClient(serverURLString: serverURL, session: urlSession)
        return try await http.pollDeviceFlow(deviceCode: deviceCode)
    }

    // MARK: - QR Mobile Login (v3, request_secret bound)

    public func requestMobileLogin(
        serverURL: String,
        userID: String,
        loginToken: String,
        deviceName: String
    ) async throws -> MobileLoginRequestResponse {
        let http = try ControlHTTPClient(serverURLString: serverURL, session: urlSession)
        let cid = try identity.clientID()
        return try await http.requestMobileLogin(
            userID: userID,
            loginToken: loginToken,
            deviceName: deviceName,
            clientID: cid
        )
    }

    public func mobileLoginStatus(
        serverURL: String,
        loginToken: String,
        requestSecret: String
    ) async throws -> MobileLoginStatusResponse {
        let http = try ControlHTTPClient(serverURLString: serverURL, session: urlSession)
        return try await http.mobileLoginStatus(loginToken: loginToken, requestSecret: requestSecret)
    }

    public func completeMobileLogin(
        serverURL: String,
        userID: String,
        loginToken: String,
        requestSecret: String,
        authMode: String? = nil
    ) async throws -> UserView {
        let http = try ControlHTTPClient(serverURLString: serverURL, session: urlSession)
        let response = try await http.exchangeMobileLogin(
            userID: userID,
            loginToken: loginToken,
            requestSecret: requestSecret
        )
        try applyTokenResponse(response, serverURL: http.baseURL, authMode: authMode)
        return response.user
    }

    // MARK: - Direct OIDC PKCE (auth_mode == oidc)

    /// Fetches the server's OIDC provider configuration and builds an authorization URL with S256 PKCE.
    public func beginOidcLogin(serverURL: String) async throws -> OidcPendingLogin {
        let http = try ControlHTTPClient(serverURLString: serverURL, session: urlSession)
        let config = try await http.authConfig()
        guard config.authMode == "oidc",
              let oidc = config.oidc,
              let authorizationRaw = oidc.authorizationEndpoint,
              let authorizationEndpoint = URL(string: authorizationRaw),
              let tokenRaw = oidc.tokenEndpoint,
              let tokenEndpoint = URL(string: tokenRaw),
              let clientID = oidc.clientID,
              !clientID.isEmpty
        else {
            throw ControlHTTPError.serverError(
                status: 400,
                code: "oidc_not_configured",
                message: "该服务器未配置 OIDC 登录"
            )
        }
        let verifier = try Self.randomURLSafeString(byteCount: 32)
        let challenge = Base64URL.encode(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = try Self.randomURLSafeString(byteCount: 24)
        let redirectURI = Self.oidcRedirectURI
        let scope = oidc.scopes ?? "openid profile email offline_access entitlements"
        guard var components = URLComponents(url: authorizationEndpoint, resolvingAgainstBaseURL: false) else {
            throw ControlHTTPError.serverError(status: 400, code: "invalid_oidc_endpoint", message: "OIDC 授权地址无效")
        }
        var items = components.queryItems ?? []
        items.append(contentsOf: [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ])
        components.queryItems = items
        guard let authorizeURL = components.url else {
            throw ControlHTTPError.serverError(status: 400, code: "invalid_oidc_endpoint", message: "OIDC 授权地址无效")
        }
        return OidcPendingLogin(
            authorizeURL: authorizeURL,
            state: state,
            codeVerifier: verifier,
            redirectURI: redirectURI,
            tokenEndpoint: tokenEndpoint,
            clientID: clientID,
            issuer: oidc.issuer
        )
    }

    /// Exchanges the authorization code directly with the OIDC provider, then loads the Afield profile.
    public func completeOidcLogin(
        serverURL: String,
        pending: OidcPendingLogin,
        code: String,
        state: String
    ) async throws -> UserView {
        guard !state.isEmpty, state == pending.state else {
            throw ControlHTTPError.unauthorized("OIDC state 不匹配，请重新登录")
        }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ControlHTTPError.unauthorized("OIDC 回调缺少授权码")
        }
        let (data, http) = try await postForm(
            pending.tokenEndpoint,
            fields: [
                ("grant_type", "authorization_code"),
                ("client_id", pending.clientID),
                ("code", trimmed),
                ("redirect_uri", pending.redirectURI),
                ("code_verifier", pending.codeVerifier),
            ]
        )
        let token = try? JSONDecoder().decode(OidcTokenResponse.self, from: data)
        let terminalErrors: Set<String> = ["invalid_grant", "invalid_client", "unauthorized_client", "invalid_token"]
        if http.statusCode == 401 || (token?.error.map { terminalErrors.contains($0) } ?? false) {
            throw ControlHTTPError.unauthorized(token?.errorDescription ?? token?.error ?? "OIDC 登录失败")
        }
        guard (200..<300).contains(http.statusCode),
              let access = token?.accessToken,
              !access.isEmpty
        else {
            throw ControlHTTPError.serverError(
                status: http.statusCode,
                code: token?.error,
                message: token?.errorDescription ?? token?.error ?? "OIDC 令牌交换失败"
            )
        }
        let control = try ControlHTTPClient(serverURLString: serverURL, session: urlSession)
        let profile = try await control.me(accessToken: access, force: true)
        let ttl = TimeInterval(max(60, token?.expiresIn ?? 3600))
        applySession(
            serverURL: control.baseURL,
            user: profile,
            accessToken: access,
            refreshToken: token?.refreshToken ?? "",
            accessTokenExpiresAt: Date().addingTimeInterval(ttl),
            authMode: "oidc",
            oidcTokenEndpoint: pending.tokenEndpoint.absoluteString,
            oidcClientID: pending.clientID
        )
        try persistCurrentSession()
        return profile
    }

    // MARK: - Profile & account self-service

    public func refreshCurrentUser(force: Bool = true) async throws -> UserView {
        let http = try httpClient()
        let token = try await validAccessToken()
        let fresh: UserView
        do {
            fresh = try await http.me(accessToken: token, force: force)
        } catch let err as ControlHTTPError where err.isAuthFailure {
            let retryToken = try await validAccessToken(forceRefresh: true)
            fresh = try await http.me(accessToken: retryToken, force: force)
        }
        self.user = fresh
        try persistCurrentSession()
        return fresh
    }

    public func fetchCurrentServerAuthConfig() async throws -> AuthConfigResponse {
        let http = try httpClient()
        return try await http.authConfig()
    }

    public func fetchServerAuthConfig(serverURL: String) async throws -> AuthConfigResponse {
        let http = try ControlHTTPClient(serverURLString: serverURL, session: urlSession)
        return try await http.authConfig()
    }

    public func updateProfile(displayName: String) async throws -> UserView {
        let fresh = try await withFreshAccessToken { http, token in
            try await http.updateProfile(accessToken: token, displayName: displayName)
        }
        applyUpdatedUser(fresh)
        return fresh
    }

    public func sendEmailCode(email: String, purpose: String = "bind") async throws -> EmailCodeResponse {
        try await withFreshAccessToken { http, token in
            try await http.sendEmailCode(accessToken: token, email: email, purpose: purpose)
        }
    }

    public func bindEmail(email: String, code: String? = nil) async throws -> UserView {
        let fresh = try await withFreshAccessToken { http, token in
            try await http.bindEmail(accessToken: token, email: email, code: code)
        }
        applyUpdatedUser(fresh)
        return fresh
    }

    public func updateAvatar(dataURL: String) async throws -> UserView {
        let fresh = try await withFreshAccessToken { http, token in
            try await http.updateAvatar(accessToken: token, avatar: dataURL)
        }
        applyUpdatedUser(fresh)
        return fresh
    }

    public func clearAvatar() async throws -> UserView {
        let fresh = try await withFreshAccessToken { http, token in
            try await http.clearAvatar(accessToken: token)
        }
        applyUpdatedUser(fresh)
        return fresh
    }

    public func changePassword(newPassword: String) async throws {
        try await withFreshAccessToken { http, token in
            try await http.changePassword(accessToken: token, newPassword: newPassword)
        }
    }

    // MARK: - Device Authorization (CLI / Desktop login claim)

    public func previewDeviceAuthorization(userCode: String) async throws -> DeviceAuthPreviewResponse {
        try await withFreshAccessToken { http, token in
            try await http.previewDeviceAuthorization(accessToken: token, userCode: userCode)
        }
    }

    public func claimDeviceAuthorization(userCode: String) async throws -> DeviceAuthClaimResponse {
        try await withFreshAccessToken { http, token in
            try await http.claimDeviceAuthorization(accessToken: token, userCode: userCode)
        }
    }

    /// Fetches the short-lived recent notification projection with one automatic
    /// 401 refresh retry (long-poll `wait` up to 25 s).
    public func pushNotifications(
        wait: Int = 0,
        known: [String] = []
    ) async throws -> PushNotificationsResponse {
        try await withFreshAccessToken { http, token in
            try await http.pushNotifications(accessToken: token, wait: wait, known: known)
        }
    }

    public func fetchDriveQuota() async throws -> DriveQuotaResponse {
        let http = try httpClient()
        let token = try await validAccessToken()
        do {
            return try await http.driveQuota(accessToken: token)
        } catch let err as ControlHTTPError where err.isAuthFailure {
            let retryToken = try await validAccessToken(forceRefresh: true)
            return try await http.driveQuota(accessToken: retryToken)
        }
    }

    public func listMcpGrants() async throws -> [McpGrantItem] {
        try await withFreshAccessToken { http, token in
            try await http.listMcpGrants(accessToken: token)
        }
    }

    // MARK: - Wiki Vault Registry

    public func listWikiVaults() async throws -> [WikiVaultItem] {
        try await withFreshAccessToken { http, token in
            try await http.listWikiVaults(accessToken: token)
        }
    }

    public func upsertWikiVault(
        connectorID: String,
        root: String,
        name: String,
        sensitive: Bool = false
    ) async throws -> WikiVaultItem {
        try await withFreshAccessToken { http, token in
            try await http.upsertWikiVault(
                accessToken: token,
                connectorID: connectorID,
                root: root,
                name: name,
                sensitive: sensitive
            )
        }
    }

    public func setWikiVaultSensitive(vaultID: String, sensitive: Bool) async throws -> WikiVaultItem {
        try await withFreshAccessToken { http, token in
            try await http.setWikiVaultSensitive(
                accessToken: token,
                vaultID: vaultID,
                sensitive: sensitive
            )
        }
    }

    public func deleteWikiVault(vaultID: String) async throws {
        try await withFreshAccessToken { http, token in
            try await http.deleteWikiVault(accessToken: token, vaultID: vaultID)
        }
    }

    // MARK: - Device Sharing

    public func listDeviceShares(deviceID: String) async throws -> DeviceSharesListResponse {
        try await withFreshAccessToken { http, token in
            try await http.listDeviceShares(accessToken: token, deviceID: deviceID)
        }
    }

    public func createDeviceShareInvite(
        deviceID: String,
        request: CreateShareInviteRequest
    ) async throws -> CreateShareInviteResponse {
        try await withFreshAccessToken { http, token in
            try await http.createDeviceShareInvite(accessToken: token, deviceID: deviceID, request: request)
        }
    }

    public func revokeDeviceShareInvite(deviceID: String, inviteID: String) async throws -> Bool {
        try await withFreshAccessToken { http, token in
            try await http.revokeDeviceShareInvite(accessToken: token, deviceID: deviceID, inviteID: inviteID)
        }
    }

    public func revokeDeviceShare(deviceID: String, shareID: String) async throws -> RevokeShareResponse {
        try await withFreshAccessToken { http, token in
            try await http.revokeDeviceShare(accessToken: token, deviceID: deviceID, shareID: shareID)
        }
    }

    public func leaveSharedDevice(deviceID: String) async throws -> RevokeShareResponse {
        try await withFreshAccessToken { http, token in
            try await http.leaveSharedDevice(accessToken: token, deviceID: deviceID)
        }
    }

    public func previewShareInvite(inviteToken: String) async throws -> ShareInvitePreviewResponse {
        try await withFreshAccessToken { http, token in
            try await http.previewShareInvite(accessToken: token, inviteToken: inviteToken)
        }
    }

    public func acceptShareInvite(inviteToken: String) async throws -> AcceptShareInviteResponse {
        try await withFreshAccessToken { http, token in
            try await http.acceptShareInvite(accessToken: token, inviteToken: inviteToken)
        }
    }

    private func withFreshAccessToken<T: Sendable>(
        _ body: @Sendable (ControlHTTPClient, String) async throws -> T
    ) async throws -> T {
        let http = try httpClient()
        let token = try await validAccessToken()
        do {
            return try await body(http, token)
        } catch let err as ControlHTTPError where err.isAuthFailure {
            let retryToken = try await validAccessToken(forceRefresh: true)
            return try await body(http, retryToken)
        }
    }

    public func revokeMcpGrant(id: String) async throws {
        let http = try httpClient()
        let token = try await validAccessToken()
        do {
            try await http.revokeMcpGrant(accessToken: token, grantID: id)
        } catch let err as ControlHTTPError where err.isAuthFailure {
            let retryToken = try await validAccessToken(forceRefresh: true)
            try await http.revokeMcpGrant(accessToken: retryToken, grantID: id)
        }
    }

    /// Returns a fresh access token, coalescing concurrent refresh attempts into one network round-trip.
    public func validAccessToken(forceRefresh: Bool = false) async throws -> String {
        if !forceRefresh,
           let token = accessToken,
           let exp = accessTokenExpiresAt,
           exp.timeIntervalSinceNow > 45
        {
            return token
        }
        if let task = refreshInFlight {
            return try await task.value
        }
        guard let rt = refreshToken, let baseURL = serverURL else {
            throw ControlHTTPError.unauthorized("尚未登录")
        }
        let mode = authMode
        let oidcEndpoint = oidcTokenEndpoint.flatMap { URL(string: $0) }
        let oidcClient = oidcClientID
        let http = try ControlHTTPClient(baseURL: baseURL, session: urlSession)
        let task = Task<String, Error> {
            if mode == "oidc", let oidcEndpoint, let oidcClient {
                return try await self.refreshOidc(
                    refreshToken: rt,
                    tokenEndpoint: oidcEndpoint,
                    clientID: oidcClient
                )
            }
            guard !rt.isEmpty else {
                throw ControlHTTPError.unauthorized("登录已过期，请重新登录")
            }
            let response = try await http.refresh(refreshToken: rt)
            return try self.finishRefresh(response, serverURL: baseURL)
        }
        refreshInFlight = task
        defer { refreshInFlight = nil }
        do {
            return try await task.value
        } catch let error as ControlHTTPError where error.isAuthFailure {
            clearLocalState(emitEvent: true)
            throw error
        }
    }

    private func refreshOidc(
        refreshToken: String,
        tokenEndpoint: URL,
        clientID: String
    ) async throws -> String {
        let (data, http) = try await postForm(
            tokenEndpoint,
            fields: [
                ("grant_type", "refresh_token"),
                ("client_id", clientID),
                ("refresh_token", refreshToken),
            ]
        )
        let parsed = try? JSONDecoder().decode(OidcTokenResponse.self, from: data)
        let terminalErrors: Set<String> = ["invalid_grant", "invalid_client", "unauthorized_client", "invalid_token"]
        if http.statusCode == 401 || (parsed?.error.map { terminalErrors.contains($0) } ?? false) {
            throw ControlHTTPError.unauthorized(parsed?.errorDescription ?? parsed?.error ?? "登录已过期，请重新登录")
        }
        guard (200..<300).contains(http.statusCode),
              let access = parsed?.accessToken,
              !access.isEmpty
        else {
            throw ControlHTTPError.serverError(
                status: http.statusCode,
                code: parsed?.error,
                message: parsed?.errorDescription ?? parsed?.error ?? "OIDC 令牌刷新失败"
            )
        }
        // Apply the rotated tokens before the profile call so a transient failure there never discards them.
        let ttl = TimeInterval(max(60, parsed?.expiresIn ?? 3600))
        let rotatedRefresh = (parsed?.refreshToken?.isEmpty == false ? parsed?.refreshToken : nil) ?? refreshToken
        self.accessToken = access
        self.accessTokenExpiresAt = Date().addingTimeInterval(ttl)
        self.refreshToken = rotatedRefresh
        try persistCurrentSession()
        if let baseURL = serverURL, let control = try? ControlHTTPClient(baseURL: baseURL, session: urlSession) {
            do {
                let fresh = try await control.me(accessToken: access, force: true)
                self.user = fresh
                try persistCurrentSession()
            } catch let err as ControlHTTPError where err.isAuthFailure {
                throw ControlHTTPError.unauthorized(err.errorDescription ?? "登录已过期，请重新登录")
            } catch {
                // Transient profile refresh failure keeps the rotated tokens and the cached profile.
            }
        }
        return access
    }

    /// Authenticated relative-path proxy with one automatic 401 refresh retry.
    public func authenticatedProxyRequest(
        method: String,
        relativePath: String,
        headers: [String: String] = [:],
        body: Data? = nil
    ) async throws -> ProxiedHTTPResponse {
        let http = try httpClient()
        let token = try await validAccessToken()
        let first = try await http.proxyRequest(
            method: method,
            relativePath: relativePath,
            headers: headers,
            body: body,
            accessToken: token
        )
        if first.status == 401 {
            let refreshed = try await validAccessToken(forceRefresh: true)
            return try await http.proxyRequest(
                method: method,
                relativePath: relativePath,
                headers: headers,
                body: body,
                accessToken: refreshed
            )
        }
        return first
    }

    public func signOut() async {
        let rt = refreshToken
        let baseURL = serverURL
        let mode = authMode
        clearLocalState(emitEvent: false)
        // Direct OIDC sessions hold an IdP refresh token, not a control-plane one.
        guard mode != "oidc" else { return }
        if let rt, !rt.isEmpty, let baseURL, let http = try? ControlHTTPClient(baseURL: baseURL, session: urlSession) {
            try? await http.logout(refreshToken: rt)
        }
    }

    private func finishRefresh(_ response: AuthTokenResponse, serverURL: URL) throws -> String {
        try applyTokenResponse(response, serverURL: serverURL, authMode: nil)
        return response.accessToken
    }

    private func applyTokenResponse(_ response: AuthTokenResponse, serverURL: URL, authMode: String?) throws {
        self.serverURL = serverURL
        self.user = response.user
        self.accessToken = response.accessToken
        let ttl = TimeInterval(max(60, response.expiresIn ?? 900))
        self.accessTokenExpiresAt = Date().addingTimeInterval(ttl)
        if let newRefresh = response.refreshToken, !newRefresh.isEmpty {
            self.refreshToken = newRefresh
        }
        if let authMode {
            self.authMode = authMode
            if authMode != "oidc" {
                self.oidcTokenEndpoint = nil
                self.oidcClientID = nil
            }
        }
        try persistCurrentSession()
    }

    private func applySession(
        serverURL: URL,
        user: UserView,
        accessToken: String,
        refreshToken: String,
        accessTokenExpiresAt: Date,
        authMode: String?,
        oidcTokenEndpoint: String?,
        oidcClientID: String?
    ) {
        self.serverURL = serverURL
        self.user = user
        self.accessToken = accessToken
        self.accessTokenExpiresAt = accessTokenExpiresAt
        self.refreshToken = refreshToken
        self.authMode = authMode
        self.oidcTokenEndpoint = oidcTokenEndpoint
        self.oidcClientID = oidcClientID
    }

    private func applyUpdatedUser(_ fresh: UserView) {
        user = fresh
        try? persistCurrentSession()
    }

    private func persistCurrentSession() throws {
        guard let serverURL, let user, let refreshToken else { return }
        let persisted = PersistedAccountSession(
            serverURL: serverURL.absoluteString,
            user: user,
            refreshToken: refreshToken,
            authMode: authMode,
            oidcTokenEndpoint: oidcTokenEndpoint,
            oidcClientID: oidcClientID
        )
        try store.setValue(persisted, for: Self.persistedKey)
    }

    private func clearLocalState(emitEvent: Bool) {
        serverURL = nil
        user = nil
        accessToken = nil
        accessTokenExpiresAt = nil
        refreshToken = nil
        authMode = nil
        oidcTokenEndpoint = nil
        oidcClientID = nil
        try? store.remove(Self.persistedKey)
        if emitEvent {
            for continuation in eventContinuations.values {
                continuation.yield(.authCleared)
            }
        }
    }

    // MARK: - Helpers

    private func postForm(_ url: URL, fields: [(String, String)]) async throws -> (Data, HTTPURLResponse) {
        let encoded = fields
            .map { FormURLEncoding.encode($0.0) + "=" + FormURLEncoding.encode($0.1) }
            .joined(separator: "&")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(encoded.utf8)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await urlSession.data(for: request)
        } catch {
            throw ControlHTTPError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw ControlHTTPError.network("Invalid HTTP response")
        }
        return (data, http)
    }

    private static func randomURLSafeString(byteCount: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw ControlHTTPError.serverError(
                status: 500,
                code: "random_failed",
                message: "无法生成安全的登录请求"
            )
        }
        return Base64URL.encode(Data(bytes))
    }
}
