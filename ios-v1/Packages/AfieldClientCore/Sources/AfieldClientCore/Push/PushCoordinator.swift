// Dual-channel mobile push coordination (direct APNs + JPush) aligned with `server-v1/afield_control/api/push.py`.
// Queries `GET /push/config` so the app registers whichever token kind (`apns` hex vs `jpush` registration_id)
// the connected server actually delivers on, with fallback to a build-channel default for older servers.

import Foundation

public enum PushNotificationRoute: Sendable, Hashable {
    /// Normal device with a session id: open the session on the device.
    case session(deviceID: String, sessionID: String)
    /// Encrypted device, or a notice without a session id: open the device page.
    case device(deviceID: String)

    public var deviceID: String {
        switch self {
        case let .session(deviceID, _), let .device(deviceID): return deviceID
        }
    }

    public var sessionID: String? {
        switch self {
        case let .session(_, sessionID): return sessionID
        case .device: return nil
        }
    }
}

public struct PushNotificationDestination: Sendable, Hashable {
    public let deviceID: String
    public let sessionID: String?
    public let eventType: String
    public let encryptedDevice: Bool
    public let agentID: String?
    public let deviceColor: String?

    public init(
        deviceID: String,
        sessionID: String?,
        eventType: String,
        encryptedDevice: Bool,
        agentID: String? = nil,
        deviceColor: String? = nil
    ) {
        self.deviceID = deviceID
        self.sessionID = encryptedDevice ? nil : sessionID
        self.eventType = eventType
        self.encryptedDevice = encryptedDevice
        self.agentID = encryptedDevice ? nil : agentID
        self.deviceColor = deviceColor
    }

    /// Encrypted devices or records without a session id route to the device
    /// page; only a normal device with a non-empty session id opens a session.
    public var route: PushNotificationRoute {
        guard !encryptedDevice,
              let sessionID,
              !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return .device(deviceID: deviceID)
        }
        return .session(deviceID: deviceID, sessionID: sessionID)
    }

    /// Parses APNs (`afield.*`) and JPush (`afield_*` top-level or `extras.afield_*`) notification `userInfo` dictionaries
    /// produced by `server-v1/afield_control/infra/push/payload.py`.
    public static func parse(userInfo: [AnyHashable: Any]) -> PushNotificationDestination? {
        let aaDict = userInfo["afield"] as? [AnyHashable: Any]
        let extrasDict = userInfo["extras"] as? [AnyHashable: Any]

        func readString(_ keys: [String]) -> String? {
            for dict in [aaDict, extrasDict, userInfo].compactMap({ $0 }) {
                for key in keys {
                    if let val = (dict[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !val.isEmpty
                    {
                        return val
                    }
                }
            }
            return nil
        }

        func readBool(_ keys: [String]) -> Bool {
            for dict in [aaDict, extrasDict, userInfo].compactMap({ $0 }) {
                for key in keys {
                    if let b = dict[key] as? Bool { return b }
                    if let s = (dict[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                        if s == "true" || s == "1" { return true }
                        if s == "false" || s == "0" { return false }
                    }
                    if let n = dict[key] as? NSNumber { return n.boolValue }
                }
            }
            return false
        }

        guard let deviceID = readString(["device_id", "afield_device_id"]) else {
            return nil
        }
        let encrypted = readBool(["encrypted", "encrypted_device", "afield_encrypted", "afield_encrypted_device"])
        let sessionID = encrypted ? nil : readString(["session_id", "afield_session_id"])
        let eventType = readString(["event_type", "afield_event_type", "event"]) ?? "activity"
        let agentID = encrypted ? nil : readString(["agent_id", "afield_agent_id"])
        let deviceColor = readString(["device_color", "afield_device_color"])

        return PushNotificationDestination(
            deviceID: deviceID,
            sessionID: sessionID,
            eventType: eventType,
            encryptedDevice: encrypted,
            agentID: agentID,
            deviceColor: deviceColor
        )
    }
}

public protocol PushTokenRegistrar: Sendable {
    func fetchPushConfig() async throws -> PushConfigResponse
    func putPushToken(clientID: String, token: String, label: String?) async throws
    func deletePushToken(clientID: String) async throws
}

/// Live `PushTokenRegistrar` backed by `AuthSession`.
public struct AuthSessionPushRegistrar: PushTokenRegistrar {
    private let auth: AuthSession

    public init(auth: AuthSession) {
        self.auth = auth
    }

    public func fetchPushConfig() async throws -> PushConfigResponse {
        let http = try await auth.httpClient()
        do {
            return try await http.pushConfig()
        } catch ControlHTTPError.notFound {
            // Older server-v1 deployments without `/push/config` still publish accurate push status on `/readyz`.
            if let fromReadyz = try? await http.readyzPushConfig() {
                return fromReadyz
            }
            throw ControlHTTPError.notFound("/push/config")
        }
    }

    public func putPushToken(clientID: String, token: String, label: String?) async throws {
        let http = try await auth.httpClient()
        let accessToken = try await auth.validAccessToken()
        _ = try await http.putMobilePushToken(
            accessToken: accessToken,
            clientID: clientID,
            platform: "ios",
            pushToken: token,
            label: label
        )
    }

    public func deletePushToken(clientID: String) async throws {
        let http = try await auth.httpClient()
        let accessToken = try await auth.validAccessToken()
        _ = try await http.deleteMobilePushToken(accessToken: accessToken, clientID: clientID)
    }
}

public struct PushSyncState: Sendable, Hashable {
    public var activeRoute: IosPushRoute
    public var liveActivityPushEnabled: Bool
    public var registeredToken: String?
    public var lastError: String?
    /// True when the server selects a route this build has no token source for
    /// (currently `ios_route == "jpush"` without a linked/configured JPush
    /// iOS adapter). No token is uploaded and nothing is faked; clients
    /// surface the state.
    public var routeUnsupported: Bool

    public init(
        activeRoute: IosPushRoute = .disabled,
        liveActivityPushEnabled: Bool = false,
        registeredToken: String? = nil,
        lastError: String? = nil,
        routeUnsupported: Bool = false
    ) {
        self.activeRoute = activeRoute
        self.liveActivityPushEnabled = liveActivityPushEnabled
        self.registeredToken = registeredToken
        self.lastError = lastError
        self.routeUnsupported = routeUnsupported
    }
}

/// Coordinates APNs device token and JPush registration_id and uploads only the token matching `server-v1`'s `ios_route`.
public actor PushCoordinator {
    private let registrar: any PushTokenRegistrar
    private let fallbackRoute: IosPushRoute
    private let deviceLabel: String

    private var apnsHexToken: String?
    private var jpushRegistrationID: String?
    /// Whether this build has a usable JPush SDK adapter configured. While
    /// false, a server `ios_route == "jpush"` is reported as unsupported
    /// instead of waiting forever for a registration id that cannot arrive.
    private var jpushAdapterAvailable = false
    /// Which route the token currently uploaded on the server belongs to, so
    /// an APNs hex token is deleted when the route switches to JPush while a
    /// registration id is still pending (and a JPush id is kept).
    private var registeredTokenRoute: IosPushRoute?
    public private(set) var state = PushSyncState()

    public init(
        registrar: any PushTokenRegistrar,
        fallbackRoute: IosPushRoute = .apns,
        deviceLabel: String = "iOS"
    ) {
        self.registrar = registrar
        self.fallbackRoute = fallbackRoute
        self.deviceLabel = deviceLabel
    }

    public static func hexToken(from deviceTokenData: Data) -> String {
        deviceTokenData.map { String(format: "%02x", $0) }.joined()
    }

    public func setAPNsDeviceToken(_ data: Data) {
        apnsHexToken = Self.hexToken(from: data)
    }

    public func setAPNsHexToken(_ hex: String) {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        apnsHexToken = trimmed.isEmpty ? nil : trimmed
    }

    public func setJPushRegistrationID(_ registrationID: String) {
        let trimmed = registrationID.trimmingCharacters(in: .whitespacesAndNewlines)
        jpushRegistrationID = trimmed.isEmpty ? nil : trimmed
    }

    /// Tells the coordinator whether a usable JPush iOS adapter is present.
    /// With the adapter available, a JPush route with no registration id yet
    /// waits (not unsupported); without it, the route is reported unsupported.
    public func setJPushAdapterAvailable(_ available: Bool) {
        jpushAdapterAvailable = available
    }

    /// Queries `GET /push/config` (falling back to `fallbackRoute` on HTTP 404) and uploads the matching token.
    @discardableResult
    public func syncRegistration(clientID: String, enabledByUser: Bool = true) async -> PushSyncState {
        guard enabledByUser else {
            await unregister(clientID: clientID)
            return state
        }

        let route: IosPushRoute
        let liveActivityEnabled: Bool
        do {
            let cfg = try await registrar.fetchPushConfig()
            route = cfg.iosRoute
            liveActivityEnabled = cfg.apnsLiveActivityEnabled
        } catch let error as ControlHTTPError {
            if case .notFound = error {
                route = fallbackRoute
                liveActivityEnabled = (fallbackRoute == .apns)
            } else {
                state.lastError = error.localizedDescription
                return state
            }
        } catch {
            state.lastError = error.localizedDescription
            return state
        }

        state.activeRoute = route
        state.liveActivityPushEnabled = liveActivityEnabled
        let tokenToUpload: String?
        switch route {
        case .apns:
            tokenToUpload = apnsHexToken
        case .jpush:
            tokenToUpload = jpushRegistrationID
        case .disabled:
            tokenToUpload = nil
        }
        // JPush iOS is supported only when the SDK adapter is linked and
        // configured; never upload a placeholder token. Without the adapter
        // the route is reported unsupported; with it, a pending registration
        // id is a wait state rather than an error.
        state.routeUnsupported = route == .jpush && tokenToUpload == nil && !jpushAdapterAvailable
        // When the server no longer delivers over the token we uploaded
        // (disabled, or JPush with no client adapter), a previously uploaded
        // token is stale: delete it before returning so the server does not
        // keep a dead token (and so a later fallback cannot reuse it by
        // mistake). A failed DELETE keeps the old token and error in state so
        // the caller can retry.
        if state.routeUnsupported || route == .disabled {
            if state.registeredToken != nil {
                await unregister(clientID: clientID)
            } else {
                state.lastError = nil
            }
            return state
        }

        if route == .jpush, tokenToUpload == nil, jpushAdapterAvailable {
            // The SDK is configured but has not produced a registration id
            // yet. If the previous upload was an APNs hex token, delete it so
            // the JPush dispatcher does not treat it as a registration id; a
            // previously uploaded JPush id is kept while we wait.
            if state.registeredToken != nil, registeredTokenRoute == .apns {
                await unregister(clientID: clientID)
            } else {
                state.lastError = nil
            }
            return state
        }

        guard let tokenToUpload, !tokenToUpload.isEmpty else {
            state.registeredToken = nil
            registeredTokenRoute = nil
            state.lastError = nil
            return state
        }

        if state.registeredToken == tokenToUpload {
            registeredTokenRoute = route
            state.lastError = nil
            return state
        }

        do {
            try await registrar.putPushToken(clientID: clientID, token: tokenToUpload, label: deviceLabel)
            state.registeredToken = tokenToUpload
            registeredTokenRoute = route
            state.lastError = nil
        } catch {
            state.lastError = error.localizedDescription
        }
        return state
    }

    public func unregister(clientID: String) async {
        do {
            try await registrar.deletePushToken(clientID: clientID)
            state.registeredToken = nil
            registeredTokenRoute = nil
            state.lastError = nil
        } catch {
            state.lastError = error.localizedDescription
        }
    }

    /// Forget the remembered upload (account switch / sign-out boundary) while
    /// keeping the device's own APNs token and JPush registration id so the
    /// next account can register them.
    public func resetSyncState() {
        state = PushSyncState()
        registeredTokenRoute = nil
    }
}
