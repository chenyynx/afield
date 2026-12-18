import CryptoKit
import Foundation
import Testing
@testable import AfieldClientCore

/// Tiny URLProtocol stub so AuthSession/ControlHTTPClient tests can assert the exact
/// HTTP calls (method, path, headers, JSON/form bodies) without a live server.
private final class StubURLProtocol: URLProtocol {
    struct Request: Sendable {
        let method: String
        let url: URL
        let headers: [String: String]
        let body: Data?

        var path: String { url.path }
        var bodyString: String { body.flatMap { String(data: $0, encoding: .utf8) } ?? "" }

        func json() -> [String: Any] {
            guard let body,
                  let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            else { return [:] }
            return object
        }

        func header(_ name: String) -> String? {
            headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
    }

    struct Response: Sendable {
        let status: Int
        let headers: [String: String]
        let body: Data

        init(status: Int = 200, headers: [String: String] = ["Content-Type": "application/json"], json: Any) {
            self.status = status
            self.headers = headers
            self.body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        }
    }

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var handler: (@Sendable (Request) throws -> Response)?
        var requests: [Request] = []
    }

    private struct StubError: Error {}

    private static let state = State()

    static func install(_ handler: @escaping @Sendable (Request) throws -> Response) {
        state.lock.withLock {
            state.handler = handler
            state.requests = []
        }
    }

    static func recorded() -> [Request] {
        state.lock.withLock { state.requests }
    }

    static func reset() {
        state.lock.withLock {
            state.handler = nil
            state.requests = []
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: StubError())
            return
        }
        let recorded = Request(
            method: request.httpMethod ?? "GET",
            url: url,
            headers: request.allHTTPHeaderFields ?? [:],
            body: Self.bodyData(of: request)
        )
        let handler: (@Sendable (Request) throws -> Response)? = Self.state.lock.withLock {
            Self.state.requests.append(recorded)
            return Self.state.handler
        }
        do {
            guard let handler else { throw StubError() }
            let stub = try handler(recorded)
            guard let response = HTTPURLResponse(
                url: url,
                statusCode: stub.status,
                httpVersion: "HTTP/1.1",
                headerFields: stub.headers
            ) else { throw StubError() }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: stub.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func bodyData(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data.isEmpty ? nil : data
    }
}

private func makeStubSession(_ handler: @escaping @Sendable (StubURLProtocol.Request) throws -> StubURLProtocol.Response) -> URLSession {
    StubURLProtocol.install(handler)
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: config)
}

private func makeSession(
    _ handler: @escaping @Sendable (StubURLProtocol.Request) throws -> StubURLProtocol.Response
) -> (AuthSession, MemorySecretStore) {
    let secrets = MemorySecretStore()
    let identity = ClientIdentityStore(store: secrets)
    let urlSession = makeStubSession(handler)
    let session = AuthSession(store: secrets, identity: identity, urlSession: urlSession)
    return (session, secrets)
}

private func userJSON(
    id: String = "usr_1",
    email: String = "alice@example.test",
    displayName: String = "Alice",
    emailVerified: Bool = true,
    role: String = "member",
    avatar: String? = nil
) -> [String: Any] {
    var user: [String: Any] = [
        "id": id,
        "email": email,
        "email_verified": emailVerified,
        "display_name": displayName,
        "role": role,
        "disabled": false,
        "created_at": "2026-12-15T00:00:00Z",
    ]
    if let avatar { user["avatar"] = avatar }
    return user
}

private func tokenJSON(
    user: [String: Any] = userJSON(),
    accessToken: String = "at1",
    refreshToken: String = "rt1",
    expiresIn: Int = 3600
) -> [String: Any] {
    [
        "user": user,
        "access_token": accessToken,
        "refresh_token": refreshToken,
        "expires_in": expiresIn,
        "client_id": "cli_test",
        "access_level": "full",
    ]
}

private let controlBase = "https://v1.example.test/api/control"

@Suite(.serialized)
struct AuthSessionTests {
    @Test func localSignInPreservesControlBasePathAndPersistsSession() async throws {
        defer { StubURLProtocol.reset() }
        let (session, secrets) = makeSession { request in
            #expect(request.method == "POST")
            #expect(request.path == "/api/control/auth/login")
            let body = request.json()
            #expect(body["email"] as? String == "alice@example.test")
            #expect(body["password"] as? String == "secret-123")
            #expect((body["client_id"] as? String)?.hasPrefix("ios_") == true)
            #expect(body["client_platform"] as? String == "ios")
            return .init(json: tokenJSON())
        }

        let before = await session.snapshot()
        #expect(!before.isSignedIn)

        let user = try await session.signInLocal(serverURL: controlBase, email: "alice@example.test", password: "secret-123")
        #expect(user.id == "usr_1")
        #expect(user.emailVerified == true)

        let snapshot = await session.snapshot()
        #expect(snapshot.isSignedIn)
        #expect(snapshot.serverURL?.absoluteString == controlBase)
        #expect(snapshot.authMode == "local")
        #expect(snapshot.user?.displayName == "Alice")

        // A fresh AuthSession over the same SecretStore restores the persisted session offline.
        let restored = AuthSession(store: secrets, identity: ClientIdentityStore(store: secrets))
        let restoredSnapshot = await restored.snapshot()
        #expect(restoredSnapshot.isSignedIn)
        #expect(restoredSnapshot.serverURL?.absoluteString == controlBase)
        #expect(restoredSnapshot.user?.id == "usr_1")
        #expect(restoredSnapshot.authMode == "local")
    }

    @Test func refreshRotatesTokensOnceAndKeepsSession() async throws {
        defer { StubURLProtocol.reset() }
        let (session, secrets) = makeSession { request in
            switch (request.method, request.path) {
            case ("POST", "/api/control/auth/login"):
                return .init(json: tokenJSON(accessToken: "at1", refreshToken: "rt1"))
            case ("POST", "/api/control/auth/refresh"):
                #expect(request.json()["refresh_token"] as? String == "rt1")
                return .init(json: tokenJSON(accessToken: "at2", refreshToken: "rt2"))
            default:
                Issue.record("unexpected request \(request.method) \(request.path)")
                return .init(status: 500, json: ["detail": "unexpected"])
            }
        }

        _ = try await session.signInLocal(serverURL: controlBase, email: "a@b.test", password: "pw")
        let token = try await session.validAccessToken(forceRefresh: true)
        #expect(token == "at2")
        let again = try await session.validAccessToken(forceRefresh: false)
        #expect(again == "at2")

        let refreshCalls = StubURLProtocol.recorded().filter { $0.path == "/api/control/auth/refresh" }
        #expect(refreshCalls.count == 1)

        let snapshot = await session.snapshot()
        #expect(snapshot.authMode == "local")

        let restored = AuthSession(store: secrets, identity: ClientIdentityStore(store: secrets))
        let restoredSnapshot = await restored.snapshot()
        #expect(restoredSnapshot.isSignedIn)
    }

    @Test func refreshAuthFailureClearsSessionAndEmitsEvent() async throws {
        defer { StubURLProtocol.reset() }
        let (session, secrets) = makeSession { request in
            switch (request.method, request.path) {
            case ("POST", "/api/control/auth/login"):
                return .init(json: tokenJSON())
            case ("POST", "/api/control/auth/refresh"):
                return .init(status: 401, json: ["detail": "invalid refresh token"])
            default:
                Issue.record("unexpected request \(request.method) \(request.path)")
                return .init(status: 500, json: ["detail": "unexpected"])
            }
        }

        _ = try await session.signInLocal(serverURL: controlBase, email: "a@b.test", password: "pw")
        let events = await session.events()
        let eventTask = Task {
            var iterator = events.makeAsyncIterator()
            return await iterator.next()
        }

        do {
            _ = try await session.validAccessToken(forceRefresh: true)
            Issue.record("expected unauthorized refresh failure")
        } catch let error as ControlHTTPError {
            #expect(error.isAuthFailure)
        }

        let event = await eventTask.value
        #expect(event == .authCleared)
        let clearedSnapshot = await session.snapshot()
        #expect(!clearedSnapshot.isSignedIn)
        let restored = AuthSession(store: secrets, identity: ClientIdentityStore(store: secrets))
        let restoredSnapshot = await restored.snapshot()
        #expect(!restoredSnapshot.isSignedIn)
    }

    @Test func qrMobileLoginForwardsRequestSecretAndPersistsTokens() async throws {
        defer { StubURLProtocol.reset() }
        let (session, _) = makeSession { request in
            switch (request.method, request.path) {
            case ("POST", "/api/control/auth/mobile-login/request"):
                let body = request.json()
                #expect(body["user_id"] as? String == "usr_1")
                #expect(body["login_token"] as? String == "aaml_token")
                #expect(body["device_name"] as? String == "Test Phone")
                #expect((body["client_id"] as? String)?.hasPrefix("ios_") == true)
                #expect(body["client_platform"] as? String == "ios")
                return .init(json: [
                    "status": "pending_web_confirm",
                    "request_secret": "aamr_secret",
                    "expires_at": "2026-12-15T01:00:00Z",
                    "server_time": "2026-12-15T00:00:00Z",
                ])
            case ("POST", "/api/control/auth/mobile-login/status"):
                let body = request.json()
                #expect(body["login_token"] as? String == "aaml_token")
                #expect(body["request_secret"] as? String == "aamr_secret")
                return .init(json: [
                    "status": "approved",
                    "user_id": "usr_1",
                    "expires_at": "2026-12-15T01:00:00Z",
                    "server_time": "2026-12-15T00:00:00Z",
                ])
            case ("POST", "/api/control/auth/mobile-login/exchange"):
                let body = request.json()
                #expect(body["user_id"] as? String == "usr_1")
                #expect(body["login_token"] as? String == "aaml_token")
                #expect(body["request_secret"] as? String == "aamr_secret")
                return .init(json: tokenJSON())
            default:
                Issue.record("unexpected request \(request.method) \(request.path)")
                return .init(status: 500, json: ["detail": "unexpected"])
            }
        }

        let requested = try await session.requestMobileLogin(
            serverURL: controlBase,
            userID: "usr_1",
            loginToken: "aaml_token",
            deviceName: "Test Phone"
        )
        #expect(requested.requestSecret == "aamr_secret")

        let status = try await session.mobileLoginStatus(
            serverURL: controlBase,
            loginToken: "aaml_token",
            requestSecret: requested.requestSecret
        )
        #expect(status.status == "approved")

        let user = try await session.completeMobileLogin(
            serverURL: controlBase,
            userID: "usr_1",
            loginToken: "aaml_token",
            requestSecret: requested.requestSecret
        )
        #expect(user.id == "usr_1")
        let snapshot = await session.snapshot()
        #expect(snapshot.isSignedIn)
        #expect(snapshot.user?.id == "usr_1")
    }

    @Test func mobileLoginPayloadAcceptsV3AndLegacyV1() throws {
        let v3 = """
        {"type":"afield.mobile-login","version":3,"serverUrl":"https://afield.pipicore.cn/api/control","userId":"usr_1","userLabel":"Alice","loginToken":"aaml_token","expiresAt":"2026-12-15T01:00:00Z"}
        """
        let decodedV3 = try JSONDecoder().decode(MobileLoginPayload.self, from: Data(v3.utf8))
        #expect(decodedV3.serverURL == "https://afield.pipicore.cn/api/control")
        #expect(decodedV3.userID == "usr_1")
        #expect(decodedV3.isSupportedMobileLoginCode)

        let v1 = """
        {"type":"afield.mobile-login","version":1,"webUrl":"https://legacy.example.test","userId":"usr_1","loginToken":"tok_v1"}
        """
        let decodedV1 = try JSONDecoder().decode(MobileLoginPayload.self, from: Data(v1.utf8))
        #expect(decodedV1.serverURL == "https://legacy.example.test")
        #expect(decodedV1.isSupportedMobileLoginCode)

        let v2 = """
        {"type":"afield.mobile-login","version":2,"serverUrl":"https://x.test","userId":"u","loginToken":"t"}
        """
        let decodedV2 = try JSONDecoder().decode(MobileLoginPayload.self, from: Data(v2.utf8))
        #expect(!decodedV2.isSupportedMobileLoginCode)
    }

    @Test func deviceFlowPollsToApprovedAndCompletesLogin() async throws {
        defer { StubURLProtocol.reset() }
        let counter = CounterBox()
        let (session, _) = makeSession { request in
            switch (request.method, request.path) {
            case ("POST", "/api/control/auth/device/start"):
                let body = request.json()
                #expect(body["access_level"] as? String == "full")
                #expect(body["client_name"] as? String == "Test iPhone")
                #expect(body["platform"] as? String == "ios")
                return .init(json: [
                    "device_code": "aadc_device",
                    "user_code": "ABCD-EFGH",
                    "verification_uri": "https://v1.example.test/claim",
                    "verification_uri_complete": "https://v1.example.test/claim?code=ABCD-EFGH",
                    "access_level": "full",
                    "expires_at": "2026-12-15T01:00:00Z",
                    "expires_in": 600,
                    "interval": 1,
                ])
            case ("POST", "/api/control/auth/device/poll"):
                #expect(request.json()["device_code"] as? String == "aadc_device")
                let n = counter.increment()
                if n == 1 {
                    return .init(status: 202, json: [
                        "status": "pending",
                        "error": "authorization_pending",
                        "code": "authorization_pending",
                        "interval": 1,
                    ])
                }
                return .init(json: tokenJSON())
            default:
                Issue.record("unexpected request \(request.method) \(request.path)")
                return .init(status: 500, json: ["detail": "unexpected"])
            }
        }

        let started = try await session.startDeviceFlow(serverURL: controlBase, clientName: "Test iPhone")
        #expect(started.userCode == "ABCD-EFGH")

        let first = try await session.pollDeviceFlow(serverURL: controlBase, deviceCode: started.deviceCode)
        if case let .pending(interval) = first {
            #expect(interval == 1)
        } else {
            Issue.record("expected pending outcome")
        }

        let second = try await session.pollDeviceFlow(serverURL: controlBase, deviceCode: started.deviceCode)
        switch second {
        case .approved(let tokens):
            #expect(tokens.accessToken == "at1")
            _ = try await session.completeTokenLogin(serverURL: controlBase, response: tokens, authMode: "local")
            let snapshot = await session.snapshot()
            #expect(snapshot.isSignedIn)
            #expect(snapshot.authMode == "local")
        default:
            Issue.record("expected approved outcome")
        }
    }

    @Test func oidcDirectPkceLoginAndIdpRefresh() async throws {
        defer { StubURLProtocol.reset() }
        let (session, secrets) = makeSession { request in
            let host = request.url.host
            switch (host, request.method, request.path) {
            case ("v1.example.test", "GET", "/api/control/auth/config"):
                return .init(json: [
                    "auth_mode": "oidc",
                    "needs_bootstrap": false,
                    "registration_open": false,
                    "oauth_enabled": true,
                    "oidc": [
                        "issuer": "https://account.afield.pipicore.cn",
                        "client_id": "afield-v1",
                        "scopes": "openid profile email offline_access",
                        "authorization_endpoint": "https://account.afield.pipicore.cn/oauth/authorize",
                        "token_endpoint": "https://account.afield.pipicore.cn/oauth/token",
                    ],
                    "server_time": "2026-12-15T00:00:00Z",
                ])
            case ("account.afield.pipicore.cn", "POST", "/oauth/token"):
                let form = formValues(request.bodyString)
                if form["grant_type"] == "authorization_code" {
                    #expect(form["code"] == "auth-code-1")
                    #expect(form["client_id"] == "afield-v1")
                    #expect(form["redirect_uri"] == "afield://auth/oidc/callback")
                    #expect((form["code_verifier"]?.isEmpty ?? true) == false)
                    return .init(json: [
                        "access_token": "oidc-at1",
                        "refresh_token": "oidc-rt1",
                        "expires_in": 3600,
                        "token_type": "Bearer",
                    ])
                } else if form["grant_type"] == "refresh_token" {
                    #expect(form["client_id"] == "afield-v1")
                    let rt = form["refresh_token"] ?? ""
                    if rt == "oidc-rt1" {
                        return .init(json: [
                            "access_token": "oidc-at2",
                            "refresh_token": "oidc-rt2",
                            "expires_in": 3600,
                        ])
                    }
                    if rt == "oidc-rt2" {
                        return .init(json: [
                            "access_token": "oidc-at3",
                            "refresh_token": "oidc-rt3",
                            "expires_in": 3600,
                        ])
                    }
                    return .init(status: 400, json: ["error": "invalid_grant"])
                }
                Issue.record("unexpected OIDC grant_type \(form)")
                return .init(status: 400, json: ["error": "invalid_request"])
            case ("v1.example.test", "GET", "/api/control/auth/me"):
                let auth = request.header("Authorization") ?? ""
                if auth == "Bearer oidc-at1" {
                    return .init(json: userJSON(displayName: "OIDC One"))
                }
                if auth == "Bearer oidc-at2" {
                    return .init(json: userJSON(displayName: "OIDC Two"))
                }
                return .init(json: userJSON(displayName: "OIDC Three"))
            default:
                Issue.record("unexpected request \(request.method) \(request.url.absoluteString)")
                return .init(status: 500, json: ["detail": "unexpected"])
            }
        }

        let pending = try await session.beginOidcLogin(serverURL: controlBase)
        #expect(pending.redirectURI == "afield://auth/oidc/callback")
        #expect(pending.tokenEndpoint.absoluteString == "https://account.afield.pipicore.cn/oauth/token")
        let components = try #require(URLComponents(url: pending.authorizeURL, resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(query["response_type"] == "code")
        #expect(query["client_id"] == "afield-v1")
        #expect(query["redirect_uri"] == "afield://auth/oidc/callback")
        #expect(query["state"] == pending.state)
        #expect(query["code_challenge_method"] == "S256")
        let expectedChallenge = Base64URL.encode(Data(SHA256.hash(data: Data(pending.codeVerifier.utf8))))
        #expect(query["code_challenge"] == expectedChallenge)

        // A mismatched state must fail before any token exchange.
        do {
            _ = try await session.completeOidcLogin(
                serverURL: controlBase,
                pending: pending,
                code: "auth-code-1",
                state: "wrong-state"
            )
            Issue.record("expected state mismatch")
        } catch let error as ControlHTTPError {
            #expect(error.isAuthFailure)
        }

        let user = try await session.completeOidcLogin(
            serverURL: controlBase,
            pending: pending,
            code: "auth-code-1",
            state: pending.state
        )
        #expect(user.displayName == "OIDC One")
        let snapshot = await session.snapshot()
        #expect(snapshot.isSignedIn)
        #expect(snapshot.authMode == "oidc")

        // Refresh goes to the IdP, rotates the refresh token, and refreshes the profile.
        let refreshed = try await session.validAccessToken(forceRefresh: true)
        #expect(refreshed == "oidc-at2")
        let afterFirstRefresh = await session.snapshot()
        #expect(afterFirstRefresh.user?.displayName == "OIDC Two")

        let refreshedAgain = try await session.validAccessToken(forceRefresh: true)
        #expect(refreshedAgain == "oidc-at3")
        let afterSecondRefresh = await session.snapshot()
        #expect(afterSecondRefresh.user?.displayName == "OIDC Three")

        // The rotated OIDC metadata survives persistence so the next launch can refresh too.
        let restored = AuthSession(store: secrets, identity: ClientIdentityStore(store: secrets))
        let restoredSnapshot = await restored.snapshot()
        #expect(restoredSnapshot.authMode == "oidc")
        #expect(restoredSnapshot.isSignedIn)
    }

    @Test func accountSelfServiceUpdatesPersistAndRetryAfterRefresh() async throws {
        defer { StubURLProtocol.reset() }
        let (session, secrets) = makeSession { request in
            switch (request.method, request.path) {
            case ("POST", "/api/control/auth/login"):
                return .init(json: tokenJSON(accessToken: "at1", refreshToken: "rt1"))
            case ("POST", "/api/control/auth/refresh"):
                #expect(request.json()["refresh_token"] as? String == "rt1")
                return .init(json: tokenJSON(accessToken: "at2", refreshToken: "rt2"))
            case ("PUT", "/api/control/auth/me/profile"):
                #expect(request.header("Authorization") == "Bearer at1")
                #expect(request.json()["display_name"] as? String == "New Name")
                return .init(json: userJSON(displayName: "New Name"))
            case ("PUT", "/api/control/auth/me/email"):
                if request.header("Authorization") == "Bearer at1" {
                    return .init(status: 401, json: ["detail": "expired"])
                }
                #expect(request.header("Authorization") == "Bearer at2")
                #expect(request.json()["email"] as? String == "new@example.test")
                return .init(json: userJSON(email: "new@example.test", emailVerified: true))
            case ("POST", "/api/control/auth/change-password"):
                #expect(request.header("Authorization") == "Bearer at2")
                #expect(request.json()["new_password"] as? String == "new-pass-123")
                return .init(json: ["ok": true])
            case ("PUT", "/api/control/auth/me/avatar"):
                #expect(request.json()["avatar"] as? String == "data:image/png;base64,AAAA")
                return .init(json: userJSON(email: "new@example.test", avatar: "data:image/png;base64,AAAA"))
            case ("DELETE", "/api/control/auth/me/avatar"):
                return .init(json: userJSON(email: "new@example.test"))
            default:
                Issue.record("unexpected request \(request.method) \(request.path)")
                return .init(status: 500, json: ["detail": "unexpected"])
            }
        }

        _ = try await session.signInLocal(serverURL: controlBase, email: "a@b.test", password: "pw")
        let profile = try await session.updateProfile(displayName: "New Name")
        #expect(profile.displayName == "New Name")
        let afterProfile = await session.snapshot()
        #expect(afterProfile.user?.displayName == "New Name")

        // 401 triggers a single refresh retry and the mutated user is persisted.
        let bound = try await session.bindEmail(email: "new@example.test")
        #expect(bound.email == "new@example.test")

        try await session.changePassword(newPassword: "new-pass-123")

        let avatar = try await session.updateAvatar(dataURL: "data:image/png;base64,AAAA")
        #expect(avatar.avatarURL == "data:image/png;base64,AAAA")
        let cleared = try await session.clearAvatar()
        #expect(cleared.avatarURL == nil)

        let restored = AuthSession(store: secrets, identity: ClientIdentityStore(store: secrets))
        let restoredSnapshot = await restored.snapshot()
        #expect(restoredSnapshot.user?.email == "new@example.test")
    }

    @Test func deviceAuthorizationPreviewAndClaimUseUserSession() async throws {
        defer { StubURLProtocol.reset() }
        let (session, _) = makeSession { request in
            switch (request.method, request.path) {
            case ("POST", "/api/control/auth/login"):
                return .init(json: tokenJSON(accessToken: "at1", refreshToken: "rt1"))
            case ("GET", "/api/control/auth/device/preview"):
                #expect(request.header("Authorization") == "Bearer at1")
                let query = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "user_code" })?.value
                #expect(query == "ABCD-EFGH")
                return .init(json: [
                    "user_code": "ABCD-EFGH",
                    "access_level": "device",
                    "client_label": "Build Mac",
                    "platform": "macos",
                    "expires_at": "2026-12-15T00:10:00Z",
                    "status": "pending",
                ])
            case ("POST", "/api/control/auth/device/claim"):
                #expect(request.header("Authorization") == "Bearer at1")
                #expect(request.json()["user_code"] as? String == "ABCD-EFGH")
                return .init(json: ["ok": true, "access_level": "device"])
            default:
                Issue.record("unexpected request \(request.method) \(request.path)")
                return .init(status: 500, json: ["detail": "unexpected"])
            }
        }

        _ = try await session.signInLocal(serverURL: controlBase, email: "a@b.test", password: "pw")
        let preview = try await session.previewDeviceAuthorization(userCode: "ABCD-EFGH")
        #expect(preview.userCode == "ABCD-EFGH")
        #expect(preview.accessLevel == "device")
        #expect(preview.clientLabel == "Build Mac")
        #expect(preview.platform == "macos")
        #expect(preview.status == "pending")

        let claim = try await session.claimDeviceAuthorization(userCode: "ABCD-EFGH")
        #expect(claim.ok)
        #expect(claim.accessLevel == "device")
    }

    @Test func controlHTTPClientHealthAndAnnouncementDecodeSnakeCase() async throws {
        defer { StubURLProtocol.reset() }
        let urlSession = makeStubSession { request in
            switch request.path {
            case "/api/control/healthz":
                return .init(json: [
                    "ok": true,
                    "status": "ok",
                    "version": "3.0.0",
                    "server_time": "2026-12-15T00:00:00Z",
                ])
            case "/api/control/announcement":
                return .init(json: [
                    "announcement": [
                        "markdown": "Hello",
                        "published_at": "2026-12-15T00:00:00Z",
                    ],
                ])
            default:
                Issue.record("unexpected request \(request.path)")
                return .init(status: 404, json: ["detail": "not found"])
            }
        }
        let client = try ControlHTTPClient(serverURLString: controlBase, session: urlSession)
        let health = try await client.healthz()
        #expect(health.status == "ok")
        #expect(health.serverTime == "2026-12-15T00:00:00Z")

        let announcement = try await client.publicAnnouncement()
        #expect(announcement.announcement?.markdown == "Hello")
        #expect(announcement.announcement?.publishedAt == "2026-12-15T00:00:00Z")
    }

    @Test func pushNotificationsLongPollRetriesAfter401Refresh() async throws {
        defer { StubURLProtocol.reset() }
        let notificationAttempts = CounterBox()
        let (session, _) = makeSession { request in
            switch (request.method, request.path) {
            case ("POST", "/api/control/auth/login"):
                return .init(json: tokenJSON(accessToken: "at1", refreshToken: "rt1"))
            case ("POST", "/api/control/auth/refresh"):
                #expect(request.json()["refresh_token"] as? String == "rt1")
                return .init(json: tokenJSON(accessToken: "at2", refreshToken: "rt2"))
            case ("GET", "/api/control/push/notifications"):
                let components = URLComponents(url: request.url, resolvingAgainstBaseURL: false)
                let items = components?.queryItems ?? []
                #expect(items.first { $0.name == "wait" }?.value == "5")
                #expect(items.first { $0.name == "known" }?.value == "push:activity:1,push:activity:2")
                let attempt = notificationAttempts.increment()
                if attempt == 1 {
                    #expect(request.header("Authorization") == "Bearer at1")
                    return .init(status: 401, json: ["detail": "token expired"])
                }
                #expect(request.header("Authorization") == "Bearer at2")
                return .init(json: [
                    "notifications": [
                        [
                            "id": "push:approval:3",
                            "type": "approval",
                            "device_id": "dev-1",
                            "encrypted": false,
                            "session_id": "claude:s1",
                            "agent_id": "claude",
                            "title": "Run tests?",
                            "preview": "Claude Code · Mac",
                            "summary": "待处理审批",
                            "created_at": "2026-12-15T00:00:00Z",
                        ],
                        [
                            "id": "push:activity:4",
                            "type": "activity",
                            "device_id": "dev-enc",
                            "encrypted": true,
                            "title": "Afield",
                            "preview": "加密设备有新动态，请打开客户端查看。",
                            "summary": "加密设备有新动态，请打开客户端查看。",
                            "created_at": "2026-12-15T00:00:01Z",
                        ],
                    ],
                    "server_time": "2026-12-15T00:00:02Z",
                ])
            default:
                Issue.record("unexpected request \(request.method) \(request.path)")
                return .init(status: 500, json: ["detail": "unexpected"])
            }
        }

        _ = try await session.signInLocal(serverURL: controlBase, email: "push@example.test", password: "pw")
        let response = try await session.pushNotifications(wait: 5, known: ["push:activity:1", "push:activity:2"])
        #expect(notificationAttempts.increment() == 3)
        #expect(response.serverTime == "2026-12-15T00:00:02Z")
        #expect(response.notifications.count == 2)
        #expect(response.notifications[0].deviceID == "dev-1")
        #expect(response.notifications[0].sessionID == "claude:s1")
        #expect(response.notifications[0].encrypted == false)
        #expect(response.notifications[1].encrypted == true)
        #expect(response.notifications[1].sessionID == nil)
        #expect(response.notifications[1].agentID == nil)
    }

    @Test func oauthCallbackParserHandlesLocalAndOidcCallbacks() throws {
        let local = try #require(URL(string: "afield://auth/callback?code=abc&state=s1"))
        let parsedLocal = try OAuthCallbackParser.parse(local, expectedState: "s1", host: "auth", path: "/callback")
        #expect(parsedLocal == .code("abc"))

        let oidc = try #require(URL(string: "afield://auth/oidc/callback?code=xyz&state=s2"))
        let parsedOidc = try OAuthCallbackParser.parse(oidc, expectedState: "s2", host: "auth", path: "/oidc/callback")
        #expect(parsedOidc == .code("xyz"))

        let denied = try #require(URL(string: "afield://auth/callback?error=access_denied&state=s1"))
        #expect(try OAuthCallbackParser.parse(denied, expectedState: "s1", host: "auth", path: "/callback") == .cancelled)

        let provider = try #require(URL(string: "afield://auth/callback?error=server_error&error_description=nope&state=s1"))
        #expect(try OAuthCallbackParser.parse(provider, expectedState: "s1", host: "auth", path: "/callback") == .providerError("nope"))

        let wrongState = try #require(URL(string: "afield://auth/callback?code=abc&state=other"))
        #expect(throws: OAuthCallbackParseError.invalidCallback) {
            try OAuthCallbackParser.parse(wrongState, expectedState: "s1", host: "auth", path: "/callback")
        }

        let duplicate = try #require(URL(string: "afield://auth/callback?code=abc&code=def&state=s1"))
        #expect(throws: OAuthCallbackParseError.invalidCallback) {
            try OAuthCallbackParser.parse(duplicate, expectedState: "s1", host: "auth", path: "/callback")
        }

        let userinfo = try #require(URL(string: "afield://user@app/callback?code=abc&state=s1"))
        #expect(throws: OAuthCallbackParseError.invalidCallback) {
            try OAuthCallbackParser.parse(userinfo, expectedState: "s1", host: "auth", path: "/callback")
        }

        let wrongPath = try #require(URL(string: "afield://auth/other?code=abc&state=s1"))
        #expect(throws: OAuthCallbackParseError.invalidCallback) {
            try OAuthCallbackParser.parse(wrongPath, expectedState: "s1", host: "auth", path: "/callback")
        }
    }

    @Test func serverOAuthStartPercentEncodesRedirectURI() async throws {
        defer { StubURLProtocol.reset() }
        let (session, _) = makeSession { request in
            #expect(request.method == "GET")
            #expect(request.path == "/api/control/auth/oauth/start")
            let components = URLComponents(url: request.url, resolvingAgainstBaseURL: false)
            #expect(components?.percentEncodedQuery == "redirect_uri=afield%3A%2F%2Fauth%2Fcallback")
            let redirect = (components?.queryItems ?? []).first { $0.name == "redirect_uri" }?.value
            #expect(redirect == "afield://auth/callback")
            return .init(json: [
                "authorize_url": "https://provider.example.test/authorize?state=abc",
                "state": "abc",
            ])
        }
        let started = try await session.startOAuthLogin(serverURL: controlBase, redirectURI: "afield://auth/callback")
        #expect(started.state == "abc")
        #expect(started.authorizeURL == "https://provider.example.test/authorize?state=abc")
    }

    @Test func controlHTTPClientRoundTripsWikiVaultRegistry() async throws {
        defer { StubURLProtocol.reset() }
        let urlSession = makeStubSession { request in
            let vaultJSON: [String: Any] = [
                "id": "wv_1",
                "connector_id": "dev-1",
                "root": "/Users/me/wiki",
                "name": "My Wiki",
                "sensitive": false,
                "created_at": "2026-12-18T00:00:00Z",
                "updated_at": "2026-12-18T00:00:00Z",
                "last_seen_at": "2026-12-18T00:00:00Z",
            ]
            switch (request.method, request.path) {
            case ("GET", "/api/control/wiki/vaults"):
                #expect(request.header("Authorization") == "Bearer tok")
                return .init(json: ["vaults": [vaultJSON]])
            case ("POST", "/api/control/wiki/vaults"):
                #expect(request.header("Authorization") == "Bearer tok")
                let body = request.json()
                #expect(body["connector_id"] as? String == "dev-1")
                #expect(body["root"] as? String == "/Users/me/wiki")
                #expect(body["name"] as? String == "My Wiki")
                #expect(body["sensitive"] as? Bool == true)
                return .init(json: ["vault": vaultJSON])
            case ("PATCH", "/api/control/wiki/vaults/wv_1"):
                #expect(request.json()["sensitive"] as? Bool == true)
                return .init(json: ["vault": vaultJSON])
            case ("DELETE", "/api/control/wiki/vaults/wv_1"):
                return .init(json: ["ok": true])
            default:
                Issue.record("unexpected request \(request.method) \(request.path)")
                return .init(status: 404, json: ["detail": "not found"])
            }
        }
        let client = try ControlHTTPClient(serverURLString: controlBase, session: urlSession)
        let vaults = try await client.listWikiVaults(accessToken: "tok")
        #expect(vaults.count == 1)
        #expect(vaults[0].id == "wv_1")
        #expect(vaults[0].connectorID == "dev-1")
        #expect(vaults[0].root == "/Users/me/wiki")
        let upserted = try await client.upsertWikiVault(
            accessToken: "tok",
            connectorID: "dev-1",
            root: "/Users/me/wiki",
            name: "My Wiki",
            sensitive: true
        )
        #expect(upserted.name == "My Wiki")
        #expect(upserted.sensitive == false)
        let patched = try await client.setWikiVaultSensitive(
            accessToken: "tok",
            vaultID: "wv_1",
            sensitive: true
        )
        #expect(patched.id == "wv_1")
        try await client.deleteWikiVault(accessToken: "tok", vaultID: "wv_1")
        #expect(StubURLProtocol.recorded().map(\.path) == [
            "/api/control/wiki/vaults",
            "/api/control/wiki/vaults",
            "/api/control/wiki/vaults/wv_1",
            "/api/control/wiki/vaults/wv_1",
        ])
    }
}

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}

private func formValues(_ encoded: String) -> [String: String] {
    var result: [String: String] = [:]
    for pair in encoded.split(separator: "&") {
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { continue }
        let name = String(parts[0]).removingPercentEncoding ?? String(parts[0])
        let value = String(parts[1]).removingPercentEncoding ?? String(parts[1])
        result[name] = value
    }
    return result
}
