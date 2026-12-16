import AfieldClientCore
import Foundation

/// Reads the server's recent notification projection from the v1 control
/// plane (`GET /push/notifications`), long-polling while the app holds the
/// background keep-alive. The legacy `/api/v2/dashboard/notifications` route
/// does not exist on server-v1 and is intentionally gone.
nonisolated struct V2NotificationAPI {
    let auth: AuthSession

    /// `wait > 0` asks the server to hold until a record outside `known`
    /// appears (server clamps to 0..25 s, polling every ~0.45 s).
    func notifications(
        wait: Int = 0,
        known: [String] = []
    ) async throws -> V2DashboardNotificationsResponse {
        let response = try await auth.pushNotifications(wait: wait, known: known)
        return V2DashboardNotificationsResponse(
            notifications: response.notifications.map(V2DashboardNotification.init(pushRecord:)),
            serverTime: response.serverTime
        )
    }
}

nonisolated extension V2DashboardNotification {
    init(pushRecord record: PushNotificationRecord) {
        self.init(
            id: record.id,
            sessionId: record.sessionID,
            deviceId: record.deviceID,
            encrypted: record.encrypted,
            type: record.type,
            title: record.title,
            preview: record.preview,
            summary: record.summary,
            deepLink: record.deepLink,
            createdAt: record.createdAt
        )
    }
}
