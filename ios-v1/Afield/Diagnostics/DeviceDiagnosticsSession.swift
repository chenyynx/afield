import AfieldClientCore
import AfieldData
import Foundation

nonisolated struct DeviceLogDevice: Sendable, Hashable, Identifiable {
    let id: String
    let name: String
    let platform: String
    let presence: String
    let modeHint: String

    var isOnline: Bool { presence == "online" }
    var isEncrypted: Bool { modeHint == "encrypted" }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? id : trimmed
    }
}

/// Short-lived bridge that lets the diagnostics screens use AfieldClientCore's
/// tunnel and `afield.v1.Logs` before the app-wide auth migration (slice F).
/// The token stays in memory; the identity/trust stores use the core Keychain
/// service so pairing survives future auth migration.
actor DeviceDiagnosticsSession {
    private struct Core {
        let auth: AuthSession
        let control: ControlPlaneClient
        let pool: DeviceTunnelPool
    }

    private let serverURL: URL
    private let accessToken: String
    private let userID: String
    private let displayName: String?
    private var core: Core?

    init(serverURL: URL, accessToken: String, userID: String, displayName: String?) {
        self.serverURL = serverURL
        self.accessToken = accessToken
        self.userID = userID
        self.displayName = displayName
    }

    func listDevices() async throws -> [DeviceLogDevice] {
        let core = try await makeCore()
        let devices = try await core.control.listDevices()
        await core.pool.updateModeHints(devices)
        return devices
            .filter { !$0.isShared }
            .map {
                DeviceLogDevice(
                    id: $0.id,
                    name: $0.name,
                    platform: $0.platform,
                    presence: $0.presence,
                    modeHint: $0.modeHint
                )
            }
            .sorted { lhs, rhs in
                if lhs.isOnline != rhs.isOnline { return lhs.isOnline }
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }
    }

    func logsSource(for deviceID: String) async throws -> LogsClientDeviceLogsSource {
        let core = try await makeCore()
        let client = try await core.pool.logsClient(for: deviceID)
        return LogsClientDeviceLogsSource(client: client)
    }

    private func makeCore() async throws -> Core {
        if let core { return core }
        let keychain = AfieldClientCore.KeychainStore()
        let identity = ClientIdentityStore(store: keychain)
        let trust = TrustStore(store: keychain)
        let auth = AuthSession(store: MemorySecretStore(), identity: identity)
        let user = UserView(
            id: userID.isEmpty ? "unknown" : userID,
            email: "",
            displayName: displayName
        )
        let response = AuthTokenResponse(
            user: user,
            accessToken: accessToken,
            refreshToken: nil,
            expiresIn: Self.accessTokenTTL(accessToken)
        )
        _ = try await auth.completeTokenLogin(serverURL: serverURL.absoluteString, response: response)
        let control = ControlPlaneClient(auth: auth)
        let pool = DeviceTunnelPool(issuer: control, trust: trust, identity: identity)
        await pool.setClientUserName(displayName)
        let created = Core(auth: auth, control: control, pool: pool)
        self.core = created
        return created
    }

    /// Legacy app sessions carry only an access token. Read the JWT expiry so
    /// AuthSession returns it while valid instead of treating it as fresh for
    /// an arbitrary window; without a readable exp fall back to the server's
    /// one-hour default.
    private nonisolated static func accessTokenTTL(_ token: String, now: Date = Date()) -> Int {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return 3600 }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 {
            payload.append("=")
        }
        guard let data = Data(base64Encoded: payload),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = (object["exp"] as? NSNumber)?.doubleValue else { return 3600 }
        let remaining = exp - now.timeIntervalSince1970
        return max(60, Int(remaining))
    }
}
