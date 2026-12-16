import AfieldClientCore
import Foundation
import UserNotifications
#if os(iOS)
import UIKit
#endif

/// The only switches are the notification master switch and display choices.
/// Background keep-alive has none: while notifications are on, going to the
/// background starts the ladder and the long poll for the whole window
/// (P3 常驻), so turns that begin after the user leaves still notify.
enum NotificationSettings {
    static let enabledKey = "afield.notifications.enabled"
    static let previewKey = "afield.notifications.preview"
    static let sessionSocketKey = "afield.keepalive.sessionSocket"
    static let foregroundKey = "afield.notifications.foreground"

    /// On unless the user turned it off: a fresh install starts with
    /// background notifications working, and the first launch asks the OS for
    /// permission (activate -> requestAuthorization).
    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }
    static var showsPreview: Bool {
        UserDefaults.standard.object(forKey: previewKey) as? Bool ?? true
    }
    /// Keep the viewed session's socket across background (default off: the
    /// background poll delivers notifications without it).
    static var sessionSocketEnabled: Bool {
        UserDefaults.standard.object(forKey: sessionSocketKey) as? Bool ?? false
    }
    /// Foreground banners for sessions other than the one on screen. Off by
    /// default; the visible session never banners in the foreground.
    static var foregroundEnabled: Bool {
        UserDefaults.standard.object(forKey: foregroundKey) as? Bool ?? false
    }
}

/// Renders the server's notification records as local banners (P1).
///
/// The server decides *what* deserves a notification and ships a stable
/// `id` per record (`type:session:turn`); this service only displays it once,
/// suppresses banners while the app is in front (the session list already
/// shows the state), and routes a tap back to the session.
final class NotificationService: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = NotificationService()
    /// Posted on the main queue after a tap; `userInfo["sessionId"]`.
    static let openSessionNotification = Notification.Name("afield.notification.openSession")
    /// Posted on the main queue after an encrypted/device-only tap; `userInfo["deviceId"]`.
    static let openDeviceNotification = Notification.Name("afield.notification.openDevice")

    private static let postedKey = "afield.notification.postedIds"
    /// Ids this device delivered and has not withdrawn. A delivered banner
    /// outlives the record: opening the conversation must remove it from the
    /// Notification Center, not only stop a re-post (pp 2026-11-24: a
    /// `completed` posted while another session was open stayed in the center
    /// after the user read that conversation).
    private static let deliveredKey = "afield.notification.deliveredIds"
    private static let postedLimit = 256
    private let center = UNUserNotificationCenter.current()
    private var activated = false
    /// The session on screen, kept current by `AppState.setVisibleSession`.
    private(set) var visibleSessionId: String?
    /// Every record id this device has seen in a projection, with its routing
    /// owner. A session record for the session on screen is consumed by id, so
    /// leaving the app later cannot re-deliver a reply the user already read —
    /// the server read marker is asynchronous and can still call it unread.
    /// Device-only / encrypted records never match a visible session.
    private struct KnownNotificationOwner {
        let sessionId: String?
        let deviceId: String?
    }
    private var knownRecords: [String: KnownNotificationOwner] = [:]
    /// The `serverTime` of the newest notification projection applied. The
    /// catch-up reads and the dashboard websocket race, so a response built
    /// before this one must not reconcile the ledger (it would withdraw
    /// banners a newer projection still holds).
    private var lastAppliedServerTime: String?
    /// Kept current by `AppState.setAppInBackground`. A record the foreground
    /// rules suppress is not posted at all (rather than posted and hidden):
    /// it stays unread on the server, so leaving the app lets the long poll
    /// deliver it instead of the banner being swallowed forever.
    var appInForeground = true
    /// False only when the OS explicitly denies notifications. The background
    /// keep-alive is pointless (and costly) when no banner can ever show.
    private(set) var authorizationGranted = true

    func activate() {
        guard !activated else { return }
        activated = true
        center.delegate = self
        center.getNotificationSettings { [weak self] settings in
            guard let self else { return }
            self.authorizationGranted = settings.authorizationStatus != .denied
            ClientDiagnosticsLog.shared.record(
                kind: "notification.settings",
                detail: [
                    "enabled": NotificationSettings.isEnabled ? "1" : "0",
                    "preview": NotificationSettings.showsPreview ? "1" : "0",
                    "keepAlive": "always",
                    "authorization": String(settings.authorizationStatus.rawValue),
                ],
                dedupe: false)
            self.requestRemoteRegistrationIfAuthorized(settings.authorizationStatus)
        }
        if NotificationSettings.isEnabled {
            requestAuthorization()
        }
    }

    /// Account boundary: delivered and pending notifications belong to the
    /// previous account and must not route into the new one. The dedupe ledger
    /// is cleared with them, so a fresh account is never suppressed by an old
    /// account's ids.
    func reset() {
        center.removeAllDeliveredNotifications()
        center.removeAllPendingNotificationRequests()
        UserDefaults.standard.removeObject(forKey: Self.postedKey)
        UserDefaults.standard.removeObject(forKey: Self.deliveredKey)
        knownRecords.removeAll()
        lastAppliedServerTime = nil
        visibleSessionId = nil
    }

    func requestAuthorization() {
        center.requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, _ in
            // The answer decides whether the background keep-alive ladder is
            // worth its silent audio; dropping it left `authorizationGranted`
            // at its optimistic default for the rest of the install.
            Task { @MainActor in
                self?.authorizationGranted = granted
                if granted {
                    self?.registerForRemoteNotificationsIfEnabled()
                }
            }
        }
    }

    /// Re-read the OS decision (the user can change it in Settings while the
    /// app is away). Called on every foreground; also re-registers for remote
    /// notifications so a rotated APNs token is picked up.
    func refreshAuthorization() {
        center.getNotificationSettings { [weak self] settings in
            guard let self else { return }
            self.authorizationGranted = settings.authorizationStatus != .denied
            self.requestRemoteRegistrationIfAuthorized(settings.authorizationStatus)
        }
    }

    private func requestRemoteRegistrationIfAuthorized(_ status: UNAuthorizationStatus) {
        guard NotificationSettings.isEnabled else { return }
        switch status {
        case .authorized, .provisional, .ephemeral:
            registerForRemoteNotificationsIfEnabled()
        case .denied, .notDetermined:
            break
        @unknown default:
            break
        }
    }

    private func registerForRemoteNotificationsIfEnabled() {
        guard NotificationSettings.isEnabled else { return }
        #if os(iOS)
        Task { @MainActor in
            UIApplication.shared.registerForRemoteNotifications()
        }
        #endif
    }

    // MARK: - Remote push callbacks (AppDelegate bridge)

    /// APNs device token arrived (callback is on the main thread). The token is
    /// persisted for relaunch re-sync and never logged.
    func handleRemoteDeviceToken(_ deviceToken: Data) {
        let hex = PushAPNsBridge.persistToken(from: deviceToken)
        ClientDiagnosticsLog.shared.record(
            kind: "push.token",
            detail: ["bytes": String(deviceToken.count), "hexLength": String(hex.count)],
            dedupe: false)
        NotificationCenter.default.post(name: PushAPNsBridge.tokenDidChangeNotification, object: nil)
    }

    func handleRemoteRegistrationFailure(_ error: Error) {
        ClientDiagnosticsLog.shared.record(
            kind: "push.error",
            detail: [
                "stage": "register",
                "reason": String(error.localizedDescription.prefix(120)),
            ],
            dedupe: true)
    }

    /// Non-tap remote delivery (background fetch). Content is logged only as
    /// presence flags; the banner itself is rendered by the OS from the payload.
    func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) {
        let destination = PushNotificationDestination.parse(userInfo: userInfo)
        ClientDiagnosticsLog.shared.record(
            kind: "notification.remote",
            detail: [
                "parsed": destination == nil ? "0" : "1",
                "encrypted": destination?.encryptedDevice == true ? "1" : "0",
                "hasSession": destination?.sessionID == nil ? "0" : "1",
                "foreground": appInForeground ? "1" : "0",
            ],
            dedupe: false)
    }

    /// Displays every record this device has not shown yet. Called from the
    /// dashboard snapshot path, which is alive in the background only while
    /// the keep-alive ladder holds the process.
    func handle(snapshot: V2DashboardSnapshot) {
        handle(records: snapshot.notifications, serverTime: snapshot.serverTime)
    }

    /// The one display path: dashboard snapshots and the background poll both
    /// feed the same records here. Dedupe is by record id.
    ///
    /// `received` is the server's full notification projection, never a delta;
    /// `nil` is an older server's snapshot without the field, not an empty
    /// projection. After displaying, delivered banners whose record vanished
    /// (read on another device, or aged out of the server's recent window) are
    /// withdrawn so they do not linger in the Notification Center.
    func handle(records received: [V2DashboardNotification]?, serverTime: String) {
        let records = received ?? []
        if !records.isEmpty {
            ClientDiagnosticsLog.shared.record(
                kind: "notification.snapshot",
                detail: [
                    "records": String(records.count),
                    "ids": records.map(\.id).joined(separator: ","),
                    "enabled": NotificationSettings.isEnabled ? "1" : "0",
                ],
                dedupe: false)
        }
        guard NotificationSettings.isEnabled else {
            if !records.isEmpty {
                ClientDiagnosticsLog.shared.record(
                    kind: "notification.skipped",
                    detail: ["reason": "disabled", "records": String(records.count)],
                    dedupe: false)
            }
            return
        }
        guard DeliveredNotificationLedger.shouldApply(
            serverTime: serverTime,
            after: lastAppliedServerTime
        ) else {
            ClientDiagnosticsLog.shared.record(
                kind: "notification.snapshot.skipped",
                detail: [
                    "reason": "stale",
                    "records": String(records.count),
                    "serverTime": serverTime,
                ],
                dedupe: false)
            return
        }
        // Only a response that actually carried the projection advances the
        // ordering watermark; an absent list orders nothing.
        if received != nil, V2Timestamp.seconds(serverTime) != nil {
            lastAppliedServerTime = serverTime
        }
        for record in records {
            knownRecords[record.id] = KnownNotificationOwner(
                sessionId: record.effectiveSessionId,
                deviceId: record.deviceId)
        }
        let foreground = appInForeground
        for record in records {
            if foreground {
                let recordSession = record.effectiveSessionId
                let isVisible = recordSession.flatMap { visible in
                    visibleSessionId.map { $0 == visible }
                } ?? false
                if isVisible {
                    // The reply is on screen. Consume the id: the server's
                    // read marker may not have caught up, and the background
                    // long poll must not deliver this record later.
                    consume(record)
                    continue
                }
                if !NotificationSettings.foregroundEnabled {
                    // Leave the id unposted: the record is still unread on the
                    // server, so the background long poll delivers it if the
                    // user leaves without reading. Dedupe keeps this log line
                    // to one per record.
                    ClientDiagnosticsLog.shared.record(
                        kind: "notification.deferred",
                        sessionID: recordSession,
                        detail: ["id": record.id, "visible": "0"],
                        dedupe: true)
                    continue
                }
            }
            post(record)
        }
        withdrawStaleBanners(against: received.map { $0.map(\.id) })
    }

    /// The session on screen changed. Any record this device already knows for
    /// it is consumed: the user has seen that conversation, so a later
    /// background cannot surface it again, and a banner delivered while the
    /// user was elsewhere is withdrawn.
    func setVisibleSession(_ sessionId: String?) {
        visibleSessionId = sessionId
        consumeVisibleRecords()
    }

    /// The app came back to the foreground. The conversation already on screen
    /// may have received a banner while the app was away; it is stale now.
    func appDidBecomeForeground() {
        consumeVisibleRecords()
    }

    private func consumeVisibleRecords() {
        guard let sessionId = visibleSessionId, appInForeground else { return }
        for (id, owner) in knownRecords where owner.sessionId == sessionId {
            consume(id: id)
        }
    }

    /// Records the id without scheduling anything: what it described is on
    /// screen already.
    private func consume(_ record: V2DashboardNotification) {
        knownRecords[record.id] = KnownNotificationOwner(
            sessionId: record.effectiveSessionId,
            deviceId: record.deviceId)
        consume(id: record.id)
    }

    private func consume(id: String) {
        let withdrawn = withdrawDelivered(id)
        let firstConsume = !isPosted(id)
        if firstConsume { rememberPosted(id) }
        guard withdrawn || firstConsume else { return }
        ClientDiagnosticsLog.shared.record(
            kind: "notification.consumed",
            sessionID: knownRecords[id]?.sessionId,
            detail: [
                "id": id,
                "reason": "visible",
                "withdrawn": withdrawn ? "1" : "0",
            ],
            dedupe: true)
    }

    private func post(_ record: V2DashboardNotification) {
        guard !isPosted(record.id) else { return }

        let sessionId = record.effectiveSessionId
        let deviceId = record.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDeviceId: String? = deviceId?.isEmpty == false ? deviceId : nil
        let content = UNMutableNotificationContent()
        content.title = record.title
        let preview = record.preview ?? ""
        let summary = record.summary ?? String(localized: "回复已完成")
        content.body = NotificationSettings.showsPreview && !preview.isEmpty
            ? preview
            : summary
        content.sound = .default
        content.threadIdentifier = sessionId ?? resolvedDeviceId ?? record.id
        var userInfo: [AnyHashable: Any] = ["encrypted": record.encrypted ? "1" : "0"]
        if let sessionId { userInfo["sessionId"] = sessionId }
        if let resolvedDeviceId { userInfo["deviceId"] = resolvedDeviceId }
        content.userInfo = userInfo
        let request = UNNotificationRequest(
            identifier: record.id,
            content: content,
            trigger: nil
        )
        center.add(request)

        rememberPosted(record.id)
        rememberDelivered(record.id)
        ClientDiagnosticsLog.shared.record(
            kind: "notification.posted",
            sessionID: sessionId,
            detail: [
                "type": record.type,
                "id": record.id,
                "encrypted": record.encrypted ? "1" : "0",
            ],
            dedupe: false)
    }

    private func isPosted(_ id: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: Self.postedKey) ?? []).contains(id)
    }

    private func rememberPosted(_ id: String) {
        let defaults = UserDefaults.standard
        var posted = defaults.stringArray(forKey: Self.postedKey) ?? []
        guard !posted.contains(id) else { return }
        posted.append(id)
        if posted.count > Self.postedLimit {
            posted.removeFirst(posted.count - Self.postedLimit)
        }
        defaults.set(posted, forKey: Self.postedKey)
    }

    private func rememberDelivered(_ id: String) {
        let defaults = UserDefaults.standard
        var delivered = defaults.stringArray(forKey: Self.deliveredKey) ?? []
        guard !delivered.contains(id) else { return }
        delivered.append(id)
        if delivered.count > Self.postedLimit {
            delivered.removeFirst(delivered.count - Self.postedLimit)
        }
        defaults.set(delivered, forKey: Self.deliveredKey)
    }

    /// Drops a delivered banner from the Notification Center. Returns whether
    /// this device had delivered it (so the caller can log the withdrawal
    /// once). Removing an id the system already dismissed is harmless.
    private func withdrawDelivered(_ id: String) -> Bool {
        let defaults = UserDefaults.standard
        var delivered = defaults.stringArray(forKey: Self.deliveredKey) ?? []
        guard delivered.contains(id) else { return false }
        delivered.removeAll { $0 == id }
        defaults.set(delivered, forKey: Self.deliveredKey)
        center.removeDeliveredNotifications(withIdentifiers: [id])
        center.removePendingNotificationRequests(withIdentifiers: [id])
        return true
    }

    /// Withdraws every delivered banner whose record the authoritative
    /// projection no longer holds: another device read the conversation, or
    /// the record aged out of the server's 10-minute recent window. A nil
    /// projection (an older server's snapshot) reconciles nothing.
    private func withdrawStaleBanners(against projection: [String]?) {
        let delivered = UserDefaults.standard.stringArray(forKey: Self.deliveredKey) ?? []
        guard let stale = DeliveredNotificationLedger.staleIDs(
            delivered: delivered,
            projection: projection
        ) else { return }
        for id in stale {
            // The ledger may have been cleaned by a concurrent consume; only
            // log ids this call actually withdrew.
            guard withdrawDelivered(id) else { continue }
            ClientDiagnosticsLog.shared.record(
                kind: "notification.withdrawn",
                sessionID: knownRecords[id]?.sessionId,
                detail: ["id": id, "reason": "record-gone"],
                dedupe: true)
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// Foreground presentation is a strict rule plus a setting:
    /// - the conversation on screen never banners (the reply is already there);
    /// - other sessions banner only when the foreground switch is on
    ///   (default off).
    /// Background presentation never consults this: the OS shows banners and
    /// the turn-end cue must arrive.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let target = Self.routingTarget(from: notification.request.content.userInfo)
        let sessionId = target.sessionId
        let visible = visibleSessionId
        let isVisible = sessionId != nil && sessionId == visible
        let show = NotificationSettings.foregroundEnabled && !isVisible
        ClientDiagnosticsLog.shared.record(
            kind: "notification.foreground",
            detail: [
                "id": notification.request.identifier,
                "visible": isVisible ? "1" : "0",
                "enabled": NotificationSettings.foregroundEnabled ? "1" : "0",
                "encrypted": target.encrypted ? "1" : "0",
                "show": show ? "1" : "0",
            ],
            dedupe: false)
        return show ? [.banner, .list, .sound] : []
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        let target = Self.routingTarget(from: userInfo)
        if let sessionId = target.sessionId {
            NotificationCenter.default.post(
                name: Self.openSessionNotification,
                object: nil,
                userInfo: ["sessionId": sessionId])
        } else if let deviceId = target.deviceId {
            NotificationCenter.default.post(
                name: Self.openDeviceNotification,
                object: nil,
                userInfo: ["deviceId": deviceId])
        }
    }

    /// Resolves remote (`afield.*` / `afield_*`) and local (`sessionId`,
    /// `deviceId`, `encrypted`) payloads into one routing target. Encrypted
    /// notices never expose a session, even from a malformed payload.
    private static func routingTarget(
        from userInfo: [AnyHashable: Any]
    ) -> (sessionId: String?, deviceId: String?, encrypted: Bool) {
        if let destination = PushNotificationDestination.parse(userInfo: userInfo) {
            let sessionId = destination.encryptedDevice ? nil : destination.sessionID
            return (sessionId, destination.deviceID, destination.encryptedDevice)
        }
        let encryptedRaw = userInfo["encrypted"]
        let encrypted: Bool = {
            if let flag = encryptedRaw as? Bool { return flag }
            if let text = encryptedRaw as? String {
                return text == "1" || text.lowercased() == "true"
            }
            return false
        }()
        let rawSession = (userInfo["sessionId"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sessionId = !encrypted && rawSession?.isEmpty == false ? rawSession : nil
        let rawDevice = (userInfo["deviceId"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceId = rawDevice?.isEmpty == false ? rawDevice : nil
        return (sessionId, deviceId, encrypted)
    }
}
