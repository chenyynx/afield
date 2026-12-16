import AfieldClientCore
import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

/// Keys and pure helpers shared by the AppDelegate/NotificationService bridge
/// and the registration controller. Kept `nonisolated` so the notification
/// delegate callbacks can persist an APNs token without cross-actor hops.
nonisolated enum PushAPNsBridge {
    static let tokenDefaultsKey = "afield.push.apnsTokenHex"
    static let tokenDidChangeNotification = Notification.Name("afield.push.apnsTokenDidChange")

    /// Lowercase hex of an APNs device token (never logged).
    static func hexToken(from data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    static func persistToken(from data: Data, defaults: UserDefaults = .standard) -> String {
        let hex = hexToken(from: data)
        defaults.set(hex, forKey: tokenDefaultsKey)
        return hex
    }

    static func storedTokenHex(defaults: UserDefaults = .standard) -> String? {
        guard let raw = defaults.string(forKey: tokenDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            !raw.isEmpty
        else { return nil }
        return raw
    }
}

/// Owns APNs remote-push registration for the signed-in v1 session.
///
/// The server's `ios_route` selects the token kind: this build implements the
/// APNs direct route only. When the server reports `ios_route == "jpush"` no
/// token is uploaded or faked; `state.routeUnsupported` surfaces that honestly
/// for diagnostics and the settings page.
@MainActor @Observable
final class PushRegistrationController {
    private let auth: AuthSession
    private let coordinator: PushCoordinator
    private let defaults: UserDefaults
    private var tokenObserver: NSObjectProtocol?
    private var syncTask: Task<Void, Never>?
    private var pendingSyncReason: String?
    /// Clears the coordinator's remembered upload on the next sync so an
    /// account switch cannot skip `PUT /push/token` for the new account.
    private var pendingCoordinatorReset = false

    private(set) var state = PushSyncState()
    private(set) var lastSyncedAt: Date?

    init(auth: AuthSession, defaults: UserDefaults = .standard) {
        self.auth = auth
        self.defaults = defaults
        #if os(iOS)
        let rawName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = rawName.isEmpty ? "iOS" : String(rawName.prefix(64))
        #else
        let label = "iOS"
        #endif
        coordinator = PushCoordinator(
            registrar: AuthSessionPushRegistrar(auth: auth),
            fallbackRoute: .apns,
            deviceLabel: label
        )
        tokenObserver = NotificationCenter.default.addObserver(
            forName: PushAPNsBridge.tokenDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.remoteTokenDidChange()
            }
        }
    }

    /// Signed-in restore/login/foreground entry point. Calls are coalesced
    /// while one sync loop is running; a later request reruns it once.
    func syncRegistration(reason: String) {
        guard NotificationSettings.isEnabled else {
            ensureUnregistered(reason: reason)
            return
        }
        if syncTask != nil {
            pendingSyncReason = reason
            return
        }
        syncTask = Task { @MainActor [weak self] in
            var nextReason = reason
            while let self, !Task.isCancelled {
                await self.performSync(reason: nextReason)
                guard let pending = self.pendingSyncReason else { break }
                self.pendingSyncReason = nil
                nextReason = pending
            }
            self?.syncTask = nil
        }
    }

    /// APNs delivered a (new) device token; re-sync only while enabled.
    func remoteTokenDidChange() {
        guard NotificationSettings.isEnabled else { return }
        syncRegistration(reason: "token")
    }

    /// User turned notifications off in Settings.
    func unregister(reason: String) {
        pendingSyncReason = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let task = self.syncTask {
                await task.value
                self.syncTask = nil
            }
            await self.performUnregister(reason: reason)
        }
    }

    /// Foreground re-check while notifications are off: only hits the server
    /// when this controller still believes a token is registered.
    func ensureUnregistered(reason: String) {
        guard state.registeredToken != nil else { return }
        unregister(reason: reason)
    }

    /// Account boundary: clear in-memory state and make the next signed-in
    /// sync rerun the coordinator's upload decision.
    func resetLocalState() {
        pendingSyncReason = nil
        pendingCoordinatorReset = true
        state = PushSyncState()
        lastSyncedAt = nil
    }

    /// Sign-out path: DELETE the token while the refresh/access token is still
    /// valid, before `AuthSession.signOut()` clears credentials.
    func unregisterForSignOut() async {
        pendingSyncReason = nil
        if let task = syncTask {
            await task.value
            syncTask = nil
        }
        let snapshot = await auth.snapshot()
        guard snapshot.isSignedIn, let clientID = try? await auth.clientID() else {
            resetLocalState()
            return
        }
        pendingCoordinatorReset = false
        await coordinator.unregister(clientID: clientID)
        let newState = await coordinator.state
        apply(newState, reason: "signout")
        resetLocalState()
    }

    private func performSync(reason: String) async {
        guard NotificationSettings.isEnabled else { return }
        let snapshot = await auth.snapshot()
        guard snapshot.isSignedIn, let clientID = try? await auth.clientID() else { return }
        if pendingCoordinatorReset {
            await coordinator.resetSyncState()
            pendingCoordinatorReset = false
        }
        if let storedHex = PushAPNsBridge.storedTokenHex(defaults: defaults) {
            await coordinator.setAPNsHexToken(storedHex)
        }
        let newState = await coordinator.syncRegistration(clientID: clientID, enabledByUser: true)
        apply(newState, reason: reason)
    }

    private func performUnregister(reason: String) async {
        let snapshot = await auth.snapshot()
        guard snapshot.isSignedIn, let clientID = try? await auth.clientID() else {
            resetLocalState()
            return
        }
        if pendingCoordinatorReset {
            await coordinator.resetSyncState()
            pendingCoordinatorReset = false
        }
        await coordinator.unregister(clientID: clientID)
        let newState = await coordinator.state
        apply(newState, reason: reason)
    }

    /// Diagnostics never include the token value, only route/status/counts.
    private func apply(_ newState: PushSyncState, reason: String) {
        state = newState
        lastSyncedAt = Date()
        var detail: [String: String] = [
            "reason": reason,
            "route": newState.activeRoute.rawValue,
            "registered": newState.registeredToken == nil ? "0" : "1",
            "liveActivity": newState.liveActivityPushEnabled ? "1" : "0",
            "unsupported": newState.routeUnsupported ? "1" : "0",
        ]
        ClientDiagnosticsLog.shared.record(kind: "push.route", detail: detail, dedupe: true)
        if let error = newState.lastError, !error.isEmpty {
            detail["error"] = String(error.prefix(120))
            ClientDiagnosticsLog.shared.record(kind: "push.error", detail: detail, dedupe: true)
        } else if newState.routeUnsupported {
            ClientDiagnosticsLog.shared.record(kind: "push.unsupported", detail: detail, dedupe: true)
        } else if newState.registeredToken != nil {
            ClientDiagnosticsLog.shared.record(kind: "push.registered", detail: detail, dedupe: true)
        }
    }
}
