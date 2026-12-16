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
    /// Persisted intent to delete a server push token that survived a failed or
    /// offline unregister (or sign-out). Cleared only after a successful DELETE
    /// or a successful PUT re-registration.
    static let pendingUnregisterDefaultsKey = "afield.push.pendingUnregister"
    static let tokenDidChangeNotification = Notification.Name("afield.push.apnsTokenDidChange")
    /// JPush registration id is device/AppKey-scoped (not account-scoped), so
    /// it survives sign-out and account switches.
    static let jpushRegistrationDefaultsKey = "afield.push.jpushRegistrationID"
    static let jpushRegistrationDidChangeNotification = Notification.Name("afield.push.jpushRegistrationDidChange")

    /// Lowercase hex of an APNs device token (never logged).
    static func hexToken(from data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// Persists the token only when its hex actually changed; returns the hex
    /// and whether callers should log/sync.
    @discardableResult
    static func persistTokenIfChanged(
        from data: Data,
        defaults: UserDefaults = .standard
    ) -> (hex: String, changed: Bool) {
        let hex = hexToken(from: data)
        let previous = storedTokenHex(defaults: defaults)
        guard previous != hex else { return (hex, false) }
        defaults.set(hex, forKey: tokenDefaultsKey)
        return (hex, true)
    }

    static func storedTokenHex(defaults: UserDefaults = .standard) -> String? {
        guard let raw = defaults.string(forKey: tokenDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            !raw.isEmpty
        else { return nil }
        return raw
    }

    static func isPendingUnregister(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: pendingUnregisterDefaultsKey)
    }

    static func setPendingUnregister(_ pending: Bool, defaults: UserDefaults = .standard) {
        if pending {
            defaults.set(true, forKey: pendingUnregisterDefaultsKey)
        } else {
            defaults.removeObject(forKey: pendingUnregisterDefaultsKey)
        }
    }

    /// Persists the JPush registration id only when it changed; returns the
    /// trimmed id and whether callers should log/sync.
    @discardableResult
    static func persistJPushRegistrationIDIfChanged(
        _ registrationID: String,
        defaults: UserDefaults = .standard
    ) -> (id: String, changed: Bool) {
        let trimmed = registrationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", false) }
        let previous = storedJPushRegistrationID(defaults: defaults)
        guard previous != trimmed else { return (trimmed, false) }
        defaults.set(trimmed, forKey: jpushRegistrationDefaultsKey)
        return (trimmed, true)
    }

    static func storedJPushRegistrationID(defaults: UserDefaults = .standard) -> String? {
        guard let raw = defaults.string(forKey: jpushRegistrationDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty
        else { return nil }
        return raw
    }
}

/// Owns remote-push registration for the signed-in v1 session.
///
/// The server's `ios_route` selects the token kind: direct APNs (hex device
/// token) or JPush (`registrationID` from the JPush SDK adapter). When the
/// JPush SDK is linked and configured the adapter's registration id is
/// uploaded; otherwise a JPush route is reported unsupported without faking
/// a token.
///
/// All sync/unregister work runs through one serialized operation chain so a
/// rapid off→on toggle cannot let an in-flight DELETE land after a new PUT.
@MainActor @Observable
final class PushRegistrationController {
    private let auth: AuthSession
    private let coordinator: PushCoordinator
    private let defaults: UserDefaults
    private var tokenObserver: NSObjectProtocol?
    private var jpushObserver: NSObjectProtocol?
    private var workerTask: Task<Void, Never>?
    private var queuedSyncReason: String?
    private var queuedUnregisterReason: String?
    private var operationsSuspendedForSignOut = false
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
        jpushObserver = NotificationCenter.default.addObserver(
            forName: PushAPNsBridge.jpushRegistrationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.jpushRegistrationDidChange()
            }
        }
    }

    /// Signed-in restore/login/foreground entry point.
    func syncRegistration(reason: String) {
        guard NotificationSettings.isEnabled else {
            ensureUnregistered(reason: reason)
            return
        }
        queuedSyncReason = reason
        startWorkerIfNeeded()
    }

    /// APNs delivered a (new) device token; re-sync only while enabled.
    func remoteTokenDidChange() {
        guard NotificationSettings.isEnabled else { return }
        syncRegistration(reason: "token")
    }

    /// JPush SDK produced a (new) registration id; re-sync only while enabled.
    func jpushRegistrationDidChange() {
        guard NotificationSettings.isEnabled else { return }
        syncRegistration(reason: "jpush")
    }

    /// User turned notifications off in Settings, or the unregister needs to
    /// be retried. The intent is persisted before the DELETE so an offline or
    /// interrupted attempt retries on the next foreground/signed-in sync.
    func unregister(reason: String) {
        PushAPNsBridge.setPendingUnregister(true, defaults: defaults)
        queuedUnregisterReason = reason
        startWorkerIfNeeded()
    }

    /// Foreground re-check while notifications are off: hits the server when
    /// a token may still be registered or a previous unregister persists.
    func ensureUnregistered(reason: String) {
        guard state.registeredToken != nil
            || PushAPNsBridge.isPendingUnregister(defaults: defaults)
        else { return }
        unregister(reason: reason)
    }

    /// Persist the sign-out unregister intent synchronously before AppState
    /// clears authenticated state, so a crash or failed DELETE still retries.
    func noteSignOutUnregisterIntent() {
        PushAPNsBridge.setPendingUnregister(true, defaults: defaults)
    }

    /// Account boundary: clear in-memory state and make the next signed-in
    /// sync rerun the coordinator's upload decision. A persisted unregister
    /// intent is intentionally kept until a DELETE/PUT resolves it.
    func resetLocalState() {
        queuedSyncReason = nil
        queuedUnregisterReason = nil
        pendingCoordinatorReset = true
        state = PushSyncState()
        lastSyncedAt = nil
        NotificationService.shared.updateRemotePushRegistration(
            route: .disabled,
            registeredTokenPresent: false)
    }

    /// Sign-out path: DELETE the token while the refresh/access token is still
    /// valid, before `AuthSession.signOut()` clears credentials.
    func unregisterForSignOut() async {
        operationsSuspendedForSignOut = true
        queuedSyncReason = nil
        queuedUnregisterReason = nil
        if let worker = workerTask {
            await worker.value
            workerTask = nil
        }
        PushAPNsBridge.setPendingUnregister(true, defaults: defaults)
        let snapshot = await auth.snapshot()
        guard snapshot.isSignedIn, let clientID = try? await auth.clientID() else {
            resetLocalState()
            operationsSuspendedForSignOut = false
            return
        }
        pendingCoordinatorReset = false
        await coordinator.unregister(clientID: clientID)
        let newState = await coordinator.state
        if newState.lastError == nil {
            PushAPNsBridge.setPendingUnregister(false, defaults: defaults)
        }
        apply(newState, reason: "signout")
        resetLocalState()
        operationsSuspendedForSignOut = false
    }

    private func startWorkerIfNeeded() {
        guard workerTask == nil else { return }
        workerTask = Task { @MainActor [weak self] in
            await self?.drainOperations()
            self?.workerTask = nil
        }
    }

    private func drainOperations() async {
        while !Task.isCancelled {
            if operationsSuspendedForSignOut {
                queuedSyncReason = nil
                queuedUnregisterReason = nil
                return
            }
            if let reason = queuedUnregisterReason {
                queuedUnregisterReason = nil
                await performUnregister(reason: reason)
                // If notifications were re-enabled while the DELETE was in
                // flight, the new registration must run after that DELETE.
                if queuedUnregisterReason == nil,
                   queuedSyncReason == nil,
                   NotificationSettings.isEnabled {
                    queuedSyncReason = "afterUnregister"
                }
                continue
            }
            if let reason = queuedSyncReason {
                queuedSyncReason = nil
                if NotificationSettings.isEnabled {
                    await performSync(reason: reason)
                }
                continue
            }
            return
        }
    }

    private func performSync(reason: String) async {
        guard NotificationSettings.isEnabled else { return }
        let snapshot = await auth.snapshot()
        guard snapshot.isSignedIn, let clientID = try? await auth.clientID() else { return }
        if pendingCoordinatorReset {
            await coordinator.resetSyncState()
            pendingCoordinatorReset = false
        }
        if PushAPNsBridge.isPendingUnregister(defaults: defaults) {
            await coordinator.unregister(clientID: clientID)
            let cleanupState = await coordinator.state
            if cleanupState.lastError == nil {
                PushAPNsBridge.setPendingUnregister(false, defaults: defaults)
            } else {
                // The stale DELETE failed; clear the in-memory token so the
                // re-registration below issues a real PUT (and can clear the
                // pending intent only on success).
                await coordinator.resetSyncState()
            }
        }
        if let storedHex = PushAPNsBridge.storedTokenHex(defaults: defaults) {
            await coordinator.setAPNsHexToken(storedHex)
        }
        let jpushAvailable = JPushAdapter.shared.isSDKLinked
            && JPushAdapter.shared.configuredAppKey != nil
        await coordinator.setJPushAdapterAvailable(jpushAvailable)
        if let jpushID = PushAPNsBridge.storedJPushRegistrationID(defaults: defaults) {
            await coordinator.setJPushRegistrationID(jpushID)
        }
        let newState = await coordinator.syncRegistration(clientID: clientID, enabledByUser: true)
        if newState.lastError == nil, newState.registeredToken != nil {
            // A completed PUT re-registration resolves any persisted intent.
            PushAPNsBridge.setPendingUnregister(false, defaults: defaults)
        }
        apply(newState, reason: reason)
    }

    private func performUnregister(reason: String) async {
        PushAPNsBridge.setPendingUnregister(true, defaults: defaults)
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
        if newState.lastError == nil {
            PushAPNsBridge.setPendingUnregister(false, defaults: defaults)
        }
        apply(newState, reason: reason)
    }

    /// Diagnostics never include the token value, only route/status/counts.
    private func apply(_ newState: PushSyncState, reason: String) {
        state = newState
        lastSyncedAt = Date()
        if newState.activeRoute != .apns, newState.registeredToken != nil {
            // The stale server token survived a failed DELETE; retry later.
            PushAPNsBridge.setPendingUnregister(true, defaults: defaults)
        }
        NotificationService.shared.updateRemotePushRegistration(
            route: newState.activeRoute,
            registeredTokenPresent: newState.registeredToken != nil)
        var detail: [String: String] = [
            "reason": reason,
            "route": newState.activeRoute.rawValue,
            "registered": newState.registeredToken == nil ? "0" : "1",
            "liveActivity": newState.liveActivityPushEnabled ? "1" : "0",
            "unsupported": newState.routeUnsupported ? "1" : "0",
            "pendingUnregister": PushAPNsBridge.isPendingUnregister(defaults: defaults) ? "1" : "0",
            "remoteActive": NotificationService.shared.remotePushActive ? "1" : "0",
            "jpushSDK": JPushAdapter.shared.isSDKLinked ? "1" : "0",
            "jpushRegistered": PushAPNsBridge.storedJPushRegistrationID(defaults: defaults) == nil ? "0" : "1",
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
