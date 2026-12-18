import Foundation
import MeshCall

public struct OidcPublicConfig: Codable, Sendable, Hashable {
    public var issuer: String?
    public var authorizationEndpoint: String?
    public var tokenEndpoint: String?
    public var userinfoEndpoint: String?
    public var clientID: String?
    public var scopes: String?

    enum CodingKeys: String, CodingKey {
        case issuer
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case userinfoEndpoint = "userinfo_endpoint"
        case clientID = "client_id"
        case scopes
    }

    public init(
        issuer: String? = nil,
        authorizationEndpoint: String? = nil,
        tokenEndpoint: String? = nil,
        userinfoEndpoint: String? = nil,
        clientID: String? = nil,
        scopes: String? = nil
    ) {
        self.issuer = issuer
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
        self.userinfoEndpoint = userinfoEndpoint
        self.clientID = clientID
        self.scopes = scopes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.issuer = try c.decodeIfPresent(String.self, forKey: .issuer)
        self.authorizationEndpoint = try c.decodeIfPresent(String.self, forKey: .authorizationEndpoint)
        self.tokenEndpoint = try c.decodeIfPresent(String.self, forKey: .tokenEndpoint)
        self.userinfoEndpoint = try c.decodeIfPresent(String.self, forKey: .userinfoEndpoint)
        self.clientID = try c.decodeIfPresent(String.self, forKey: .clientID)
        if let str = try? c.decodeIfPresent(String.self, forKey: .scopes) {
            self.scopes = str
        } else if let arr = try? c.decodeIfPresent([String].self, forKey: .scopes) {
            self.scopes = arr.joined(separator: " ")
        } else {
            self.scopes = nil
        }
    }
}

public struct AuthConfigResponse: Codable, Sendable, Hashable {
    public var authMode: String
    public var needsBootstrap: Bool
    public var registrationOpen: Bool
    public var emailVerificationRequired: Bool?
    public var oauthRegistrationOpen: Bool?
    public var setupTokenExpiresAt: String?
    public var oauthEnabled: Bool
    public var oauthProviderLabel: String?
    public var oidc: OidcPublicConfig?
    public var webOrigin: String?
    public var termsURL: String?
    public var privacyURL: String?
    public var serverTime: String

    enum CodingKeys: String, CodingKey {
        case authMode = "auth_mode"
        case needsBootstrap = "needs_bootstrap"
        case registrationOpen = "registration_open"
        case emailVerificationRequired = "email_verification_required"
        case oauthRegistrationOpen = "oauth_registration_open"
        case setupTokenExpiresAt = "setup_token_expires_at"
        case oauthEnabled = "oauth_enabled"
        case oauthProviderLabel = "oauth_provider_label"
        case oidc
        case webOrigin = "web_origin"
        case termsURL = "terms_url"
        case privacyURL = "privacy_url"
        case serverTime = "server_time"
    }
}

public struct UserView: Codable, Sendable, Hashable {
    public var id: String
    public var email: String
    public var emailVerified: Bool?
    public var displayName: String?
    public var role: String?
    public var isAdmin: Bool?
    public var disabled: Bool?
    public var avatarURL: String?
    public var plan: String?
    public var entitlements: [String: JSONValue]?

    enum CodingKeys: String, CodingKey {
        case id
        case email
        case emailVerified = "email_verified"
        case displayName = "display_name"
        case role
        case isAdmin = "is_admin"
        case disabled
        case avatar
        case avatarURL = "avatar_url"
        case plan
        case entitlements
    }

    public init(
        id: String,
        email: String,
        emailVerified: Bool? = nil,
        displayName: String? = nil,
        role: String? = nil,
        isAdmin: Bool? = nil,
        disabled: Bool? = nil,
        avatarURL: String? = nil,
        plan: String? = nil,
        entitlements: [String: JSONValue]? = nil
    ) {
        self.id = id
        self.email = email
        self.emailVerified = emailVerified
        self.displayName = displayName
        self.role = role
        self.isAdmin = isAdmin ?? (role == "admin" ? true : nil)
        self.disabled = disabled
        self.avatarURL = avatarURL
        self.plan = plan
        self.entitlements = entitlements
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.email = (try? c.decodeIfPresent(String.self, forKey: .email)) ?? ""
        self.emailVerified = try c.decodeIfPresent(Bool.self, forKey: .emailVerified)
        self.displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
        let decodedRole = try c.decodeIfPresent(String.self, forKey: .role)
        self.role = decodedRole
        let decodedIsAdmin = try c.decodeIfPresent(Bool.self, forKey: .isAdmin)
        self.isAdmin = decodedIsAdmin ?? (decodedRole == "admin")
        self.disabled = try c.decodeIfPresent(Bool.self, forKey: .disabled)
        self.avatarURL = (try? c.decodeIfPresent(String.self, forKey: .avatar))
            ?? (try? c.decodeIfPresent(String.self, forKey: .avatarURL))
        self.plan = try c.decodeIfPresent(String.self, forKey: .plan)
        self.entitlements = try? c.decodeIfPresent([String: JSONValue].self, forKey: .entitlements)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(email, forKey: .email)
        try c.encodeIfPresent(emailVerified, forKey: .emailVerified)
        try c.encodeIfPresent(displayName, forKey: .displayName)
        try c.encodeIfPresent(role, forKey: .role)
        try c.encodeIfPresent(isAdmin, forKey: .isAdmin)
        try c.encodeIfPresent(disabled, forKey: .disabled)
        try c.encodeIfPresent(avatarURL, forKey: .avatar)
        try c.encodeIfPresent(plan, forKey: .plan)
        try c.encodeIfPresent(entitlements, forKey: .entitlements)
    }

    public var label: String {
        if let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        return email.isEmpty ? id : email
    }
}

public struct AuthTokenResponse: Codable, Sendable, Hashable {
    public var user: UserView
    public var accessToken: String
    public var refreshToken: String?
    public var expiresIn: Int?
    public var accessLevel: String?

    enum CodingKeys: String, CodingKey {
        case user
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
        case accessLevel = "access_level"
    }

    public init(
        user: UserView,
        accessToken: String,
        refreshToken: String? = nil,
        expiresIn: Int? = nil,
        accessLevel: String? = nil
    ) {
        self.user = user
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresIn = expiresIn
        self.accessLevel = accessLevel
    }
}

public struct OAuthStartResponse: Codable, Sendable, Hashable {
    public var authorizeURL: String
    public var state: String

    enum CodingKeys: String, CodingKey {
        case authorizeURL = "authorize_url"
        case state
    }
}

public struct RouterTokenEntry: Codable, Sendable, Hashable {
    public var routerID: String?
    public var routerURL: String
    public var token: String
    public var expiresAt: String

    enum CodingKeys: String, CodingKey {
        case routerID = "router_id"
        case routerURL = "router_url"
        case token
        case expiresAt = "expires_at"
    }

    public init(routerID: String? = nil, routerURL: String, token: String, expiresAt: String) {
        self.routerID = routerID
        self.routerURL = routerURL
        self.token = token
        self.expiresAt = expiresAt
    }
}

public struct ClientRouterTokenResponse: Codable, Sendable, Hashable {
    public var tokens: [RouterTokenEntry]

    public init(tokens: [RouterTokenEntry]) {
        self.tokens = tokens
    }
}

public enum IosPushRoute: String, Codable, Sendable, Hashable {
    case apns
    case jpush
    case disabled
}

public enum AndroidPushRoute: String, Codable, Sendable, Hashable {
    case jpush
    case disabled
}

public struct PushConfigResponse: Codable, Sendable, Hashable {
    public var iosRoute: IosPushRoute
    public var androidRoute: AndroidPushRoute
    public var webPushEnabled: Bool
    public var vapidPublicKey: String?
    public var apnsLiveActivityEnabled: Bool

    enum CodingKeys: String, CodingKey {
        case iosRoute = "ios_route"
        case androidRoute = "android_route"
        case webPushEnabled = "web_push_enabled"
        case vapidPublicKey = "vapid_public_key"
        case apnsLiveActivityEnabled = "apns_live_activity_enabled"
    }

    public init(
        iosRoute: IosPushRoute,
        androidRoute: AndroidPushRoute = .disabled,
        webPushEnabled: Bool = false,
        vapidPublicKey: String? = nil,
        apnsLiveActivityEnabled: Bool? = nil
    ) {
        self.iosRoute = iosRoute
        self.androidRoute = androidRoute
        self.webPushEnabled = webPushEnabled
        self.vapidPublicKey = vapidPublicKey
        self.apnsLiveActivityEnabled = apnsLiveActivityEnabled ?? (iosRoute == .apns)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let iosRoute = try c.decode(IosPushRoute.self, forKey: .iosRoute)
        let androidRoute = try c.decodeIfPresent(AndroidPushRoute.self, forKey: .androidRoute) ?? .disabled
        let webPushEnabled = try c.decodeIfPresent(Bool.self, forKey: .webPushEnabled) ?? false
        let vapidPublicKey = try c.decodeIfPresent(String.self, forKey: .vapidPublicKey)
        let apnsLA = try c.decodeIfPresent(Bool.self, forKey: .apnsLiveActivityEnabled) ?? (iosRoute == .apns)
        self.iosRoute = iosRoute
        self.androidRoute = androidRoute
        self.webPushEnabled = webPushEnabled
        self.vapidPublicKey = vapidPublicKey
        self.apnsLiveActivityEnabled = apnsLA
    }
}

public struct PutMobilePushTokenResponse: Codable, Sendable, Hashable {
    public var ok: Bool
    public var clientID: String
    public var platform: String

    enum CodingKeys: String, CodingKey {
        case ok
        case clientID = "client_id"
        case platform
    }
}

public struct DeleteMobilePushTokenResponse: Codable, Sendable, Hashable {
    public var ok: Bool
    public var removed: Bool
}

public struct ProxiedHTTPResponse: Sendable, Hashable {
    public let status: Int
    public let headers: [String: String]
    public let body: Data

    public init(status: Int, headers: [String: String], body: Data) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

// MARK: - Mobile QR Code Login & RFC 8628 Device Flow

public struct MobileLoginPayload: Codable, Sendable, Hashable {
    public var type: String
    public var version: Int
    public var serverURL: String
    public var userID: String
    public var userLabel: String
    public var loginToken: String
    public var expiresAt: String?

    enum CodingKeys: String, CodingKey {
        case type
        case version
        case serverURL = "serverUrl"
        case webURL = "webUrl"
        case userID = "userId"
        case userLabel
        case loginToken
        case expiresAt
    }

    public init(
        type: String = "afield.mobile-login",
        version: Int = 3,
        serverURL: String,
        userID: String,
        userLabel: String,
        loginToken: String,
        expiresAt: String? = nil
    ) {
        self.type = type
        self.version = version
        self.serverURL = serverURL
        self.userID = userID
        self.userLabel = userLabel
        self.loginToken = loginToken
        self.expiresAt = expiresAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.type = try c.decode(String.self, forKey: .type)
        self.version = try c.decode(Int.self, forKey: .version)
        let resolvedServer = (try? c.decodeIfPresent(String.self, forKey: .serverURL))
            ?? (try? c.decodeIfPresent(String.self, forKey: .webURL))
            ?? ""
        self.serverURL = resolvedServer.trimmingCharacters(in: .whitespacesAndNewlines)
        self.userID = try c.decode(String.self, forKey: .userID)
        let rawLabel = try? c.decodeIfPresent(String.self, forKey: .userLabel)
        let cleanedLabel = rawLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.userLabel = cleanedLabel.isEmpty ? self.userID : cleanedLabel
        self.loginToken = try c.decode(String.self, forKey: .loginToken)
        self.expiresAt = try c.decodeIfPresent(String.self, forKey: .expiresAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(type, forKey: .type)
        try c.encode(version, forKey: .version)
        try c.encode(serverURL, forKey: .serverURL)
        try c.encode(userID, forKey: .userID)
        try c.encode(userLabel, forKey: .userLabel)
        try c.encode(loginToken, forKey: .loginToken)
        try c.encodeIfPresent(expiresAt, forKey: .expiresAt)
    }

    public var isSupportedMobileLoginCode: Bool {
        type == "afield.mobile-login"
            && (version == 3 || version == 1)
            && !serverURL.isEmpty
            && !userID.isEmpty
            && !loginToken.isEmpty
    }
}

public struct MobileLoginRequestResponse: Codable, Sendable, Hashable {
    public var status: String
    public var requestSecret: String
    public var expiresAt: String
    public var serverTime: String

    enum CodingKeys: String, CodingKey {
        case status
        case requestSecret = "request_secret"
        case expiresAt = "expires_at"
        case serverTime = "server_time"
    }
}

public struct MobileLoginStatusResponse: Codable, Sendable, Hashable {
    public var status: String
    public var userID: String
    public var deviceName: String?
    public var clientPlatform: String?
    public var expiresAt: String
    public var requestedAt: String?
    public var approvedAt: String?
    public var serverTime: String

    enum CodingKeys: String, CodingKey {
        case status
        case userID = "user_id"
        case deviceName = "device_name"
        case clientPlatform = "client_platform"
        case expiresAt = "expires_at"
        case requestedAt = "requested_at"
        case approvedAt = "approved_at"
        case serverTime = "server_time"
    }
}

public struct DeviceAuthStartResponse: Codable, Sendable, Hashable {
    public var deviceCode: String
    public var userCode: String
    public var verificationURI: String
    public var verificationURIComplete: String
    public var accessLevel: String
    public var expiresAt: String
    public var expiresIn: Int
    public var interval: Int

    enum CodingKeys: String, CodingKey {
        case deviceCode = "device_code"
        case userCode = "user_code"
        case verificationURI = "verification_uri"
        case verificationURIComplete = "verification_uri_complete"
        case accessLevel = "access_level"
        case expiresAt = "expires_at"
        case expiresIn = "expires_in"
        case interval
    }
}

public struct DeviceAuthPreviewResponse: Codable, Sendable, Hashable {
    public var userCode: String
    public var accessLevel: String
    public var clientLabel: String?
    public var platform: String?
    public var expiresAt: String
    public var status: String

    enum CodingKeys: String, CodingKey {
        case userCode = "user_code"
        case accessLevel = "access_level"
        case clientLabel = "client_label"
        case platform
        case expiresAt = "expires_at"
        case status
    }
}

public struct DeviceAuthClaimResponse: Codable, Sendable, Hashable {
    public var ok: Bool
    public var accessLevel: String

    enum CodingKeys: String, CodingKey {
        case ok
        case accessLevel = "access_level"
    }
}

public enum DeviceFlowPollOutcome: Sendable, Hashable {
    case pending(interval: Int)
    case approved(AuthTokenResponse)
    case denied
    case expired
}

// MARK: - Cloud Drive Quota & MCP Authorized Apps

public struct DriveQuotaResponse: Codable, Sendable, Hashable {
    public var enabled: Bool
    public var usedBytes: Int64
    public var quotaBytes: Int64
    public var maxFileBytes: Int64
    public var defaultTTLSeconds: Int
    public var fileCount: Int?

    enum CodingKeys: String, CodingKey {
        case enabled
        case usedBytes = "used_bytes"
        case quotaBytes = "quota_bytes"
        case maxFileBytes = "max_file_bytes"
        case defaultTTLSeconds = "default_ttl_seconds"
        case fileCount = "file_count"
    }
}

public struct McpGrantItem: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var clientID: String
    public var clientName: String
    public var scopes: [String]
    public var createdAt: String
    public var lastUsedAt: String?

    enum CodingKeys: String, CodingKey {
        case id
        case clientID = "client_id"
        case clientName = "client_name"
        case scopes
        case createdAt = "created_at"
        case lastUsedAt = "last_used_at"
    }
}

public struct McpGrantListResponse: Codable, Sendable, Hashable {
    public var grants: [McpGrantItem]
}

/// One row of the server-side Wiki vault registry (`/wiki/vaults`). The vault
/// lives on the connector; this row lets the server grant MCP clients access
/// to selected vaults.
public struct WikiVaultItem: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var connectorID: String
    public var root: String
    public var name: String
    public var sensitive: Bool
    public var createdAt: String
    public var updatedAt: String
    public var lastSeenAt: String

    enum CodingKeys: String, CodingKey {
        case id
        case connectorID = "connector_id"
        case root
        case name
        case sensitive
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case lastSeenAt = "last_seen_at"
    }

    public init(
        id: String,
        connectorID: String,
        root: String,
        name: String,
        sensitive: Bool,
        createdAt: String,
        updatedAt: String,
        lastSeenAt: String
    ) {
        self.id = id
        self.connectorID = connectorID
        self.root = root
        self.name = name
        self.sensitive = sensitive
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastSeenAt = lastSeenAt
    }
}

/// Strict application/x-www-form-urlencoded percent-encoding (RFC 3986 unreserved
/// characters only). `URLComponents.queryItems` leaves `:/` literal, which both
/// breaks `ControlHTTPClient.validateRelativePath` (it rejects `://`) and is not
/// form-urlencoded compliant.
enum FormURLEncoding {
    private static let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))

    static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

// MARK: - OAuth callback parsing

public enum OAuthCallbackParseResult: Sendable, Equatable {
    case code(String)
    case cancelled
    case providerError(String)
}

public enum OAuthCallbackParseError: Error, Equatable, Sendable {
    case invalidCallback
}

/// Parses a custom-scheme OAuth redirect (`afield://<host><path>?code=...&state=...`).
/// Shared by the server-mediated OAuth callback and the direct OIDC PKCE callback.
public enum OAuthCallbackParser {
    public static func parse(
        _ url: URL,
        expectedState: String,
        host: String,
        path: String
    ) throws -> OAuthCallbackParseResult {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "afield",
              parts.host?.lowercased() == host.lowercased(),
              parts.path == path,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil
        else { throw OAuthCallbackParseError.invalidCallback }
        let values = parts.queryItems ?? []
        func unique(_ name: String) throws -> String? {
            let matches = values.filter { $0.name == name }
            guard matches.count <= 1 else { throw OAuthCallbackParseError.invalidCallback }
            return matches.first?.value
        }
        guard !expectedState.isEmpty, try unique("state") == expectedState else {
            throw OAuthCallbackParseError.invalidCallback
        }
        let code = try unique("code")
        let error = try unique("error")
        let description = try unique("error_description")
        guard code == nil || error == nil else { throw OAuthCallbackParseError.invalidCallback }
        if let error, !error.isEmpty {
            if error == "access_denied" { return .cancelled }
            return .providerError(description?.isEmpty == false ? description! : error)
        }
        guard let code, !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OAuthCallbackParseError.invalidCallback
        }
        return .code(code)
    }
}

// MARK: - Direct OIDC PKCE

public struct OidcTokenResponse: Decodable, Sendable, Hashable {
    public var accessToken: String?
    public var refreshToken: String?
    public var idToken: String?
    public var expiresIn: Int?
    public var tokenType: String?
    public var error: String?
    public var errorDescription: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case idToken = "id_token"
        case expiresIn = "expires_in"
        case tokenType = "token_type"
        case error
        case errorDescription = "error_description"
    }
}

public struct OidcPendingLogin: Sendable, Hashable {
    public var authorizeURL: URL
    public var state: String
    public var codeVerifier: String
    public var redirectURI: String
    public var tokenEndpoint: URL
    public var clientID: String
    public var issuer: String?

    public init(
        authorizeURL: URL,
        state: String,
        codeVerifier: String,
        redirectURI: String,
        tokenEndpoint: URL,
        clientID: String,
        issuer: String? = nil
    ) {
        self.authorizeURL = authorizeURL
        self.state = state
        self.codeVerifier = codeVerifier
        self.redirectURI = redirectURI
        self.tokenEndpoint = tokenEndpoint
        self.clientID = clientID
        self.issuer = issuer
    }
}

// MARK: - Session snapshot & events

public struct AuthSessionSnapshot: Sendable, Hashable {
    public var serverURL: URL?
    public var user: UserView?
    public var isSignedIn: Bool
    public var authMode: String?

    public init(serverURL: URL?, user: UserView?, isSignedIn: Bool, authMode: String?) {
        self.serverURL = serverURL
        self.user = user
        self.isSignedIn = isSignedIn
        self.authMode = authMode
    }
}

public enum AuthSessionEvent: Sendable, Equatable {
    /// The session was cleared after a definitive 401 from the refresh endpoint.
    case authCleared
}

// MARK: - Account self-service & control plane helpers

public struct EmailCodeResponse: Codable, Sendable, Hashable {
    public var expiresIn: Int
    public var retryAfter: Int
    public var serverTime: String?

    enum CodingKeys: String, CodingKey {
        case expiresIn = "expires_in"
        case retryAfter = "retry_after"
        case serverTime = "server_time"
    }

    public init(expiresIn: Int, retryAfter: Int, serverTime: String? = nil) {
        self.expiresIn = expiresIn
        self.retryAfter = retryAfter
        self.serverTime = serverTime
    }
}

public struct ControlHealthResponse: Decodable, Sendable, Hashable {
    public var ok: Bool?
    public var status: String
    public var version: String?
    public var serverTime: String?

    enum CodingKeys: String, CodingKey {
        case ok
        case status
        case version
        case serverTime = "server_time"
    }
}

public struct ControlAnnouncementView: Decodable, Sendable, Hashable {
    public var markdown: String
    public var publishedAt: String

    enum CodingKeys: String, CodingKey {
        case markdown
        case publishedAt = "published_at"
    }
}

public struct ControlAnnouncementResponse: Decodable, Sendable, Hashable {
    public var announcement: ControlAnnouncementView?
    public var readAt: String?

    enum CodingKeys: String, CodingKey {
        case announcement
        case readAt = "read_at"
    }
}
