import Foundation

/// One server-projected local-notification record from `GET /push/notifications`.
///
/// The projection is short-lived (Redis, ~10 minutes, newest 50) and mirrors
/// the same event that remote push delivers. Encrypted-device records are
/// content-free at the server; decoding also strips any session/agent field
/// defensively so a malformed payload can never leak them into routing.
public struct PushNotificationRecord: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let type: String
    public let deviceID: String
    public let encrypted: Bool
    public let sessionID: String?
    public let agentID: String?
    public let title: String
    public let preview: String?
    public let summary: String?
    public let deepLink: String?
    public let createdAt: String?

    enum CodingKeys: String, CodingKey {
        case id
        case type
        case deviceID = "device_id"
        case encrypted
        case sessionID = "session_id"
        case agentID = "agent_id"
        case title
        case preview
        case summary
        case deepLink = "deep_link"
        case createdAt = "created_at"
    }

    public init(
        id: String,
        type: String,
        deviceID: String,
        encrypted: Bool = false,
        sessionID: String? = nil,
        agentID: String? = nil,
        title: String,
        preview: String? = nil,
        summary: String? = nil,
        deepLink: String? = nil,
        createdAt: String? = nil
    ) {
        self.id = id
        self.type = type
        self.deviceID = deviceID
        self.encrypted = encrypted
        self.sessionID = encrypted ? nil : PushNotificationRecord.normalized(sessionID)
        self.agentID = encrypted ? nil : PushNotificationRecord.normalized(agentID)
        self.title = title
        self.preview = preview
        self.summary = summary
        self.deepLink = deepLink
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(String.self, forKey: .id)
        let deviceID = try container.decode(String.self, forKey: .deviceID)
        let encrypted = try container.decode(Bool.self, forKey: .encrypted)
        let type = try container.decode(String.self, forKey: .type)
        let title = try container.decode(String.self, forKey: .title)
        self.init(
            id: id,
            type: type,
            deviceID: deviceID,
            encrypted: encrypted,
            sessionID: try container.decodeIfPresent(String.self, forKey: .sessionID),
            agentID: try container.decodeIfPresent(String.self, forKey: .agentID),
            title: title,
            preview: try container.decodeIfPresent(String.self, forKey: .preview),
            summary: try container.decodeIfPresent(String.self, forKey: .summary),
            deepLink: try container.decodeIfPresent(String.self, forKey: .deepLink),
            createdAt: try container.decodeIfPresent(String.self, forKey: .createdAt)
        )
    }

    private static func normalized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
    }
}

/// Full newest-first notification projection returned by `GET /push/notifications`.
public struct PushNotificationsResponse: Codable, Sendable, Hashable {
    public let notifications: [PushNotificationRecord]
    public let serverTime: String

    enum CodingKeys: String, CodingKey {
        case notifications
        case serverTime = "server_time"
    }

    public init(notifications: [PushNotificationRecord], serverTime: String) {
        self.notifications = notifications
        self.serverTime = serverTime
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.notifications = try container.decode([PushNotificationRecord].self, forKey: .notifications)
        self.serverTime = try container.decode(String.self, forKey: .serverTime)
    }
}
