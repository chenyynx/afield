import Foundation
import AfieldData

nonisolated enum V2RealtimeScope: Hashable {
    case dashboard
    case session(V2SessionID)
    case phone
    /// Change hints for one Wiki vault folder on one connector.
    case wiki(connectorId: String, root: String)
}

nonisolated struct V2WebSocketTicketRequest: Encodable, Hashable {
    let clientId: String
    let scope: V2WebSocketTicketScope
}

nonisolated struct V2WebSocketTicketScope: Encodable, Hashable {
    let sessionId: V2SessionID?
    let dashboard: Bool
    let phone: Bool
    /// Sent only for the wiki scope: existing scopes keep their exact body.
    let wiki: Bool?
    let connectorId: String?
    let root: String?

    init(scope: V2RealtimeScope) {
        switch scope {
        case .dashboard:
            sessionId = nil
            dashboard = true
            phone = false
            wiki = nil
            connectorId = nil
            root = nil
        case let .session(sessionId):
            self.sessionId = sessionId
            dashboard = false
            phone = false
            wiki = nil
            connectorId = nil
            root = nil
        case .phone:
            sessionId = nil
            dashboard = false
            phone = true
            wiki = nil
            connectorId = nil
            root = nil
        case let .wiki(connectorId, root):
            sessionId = nil
            dashboard = false
            phone = false
            wiki = true
            self.connectorId = connectorId
            self.root = root
        }
    }
}

nonisolated struct V2WebSocketTicket: Decodable, Hashable {
    let ticket: String
    let expiresAt: String
    let serverTime: String
}

nonisolated struct V2SessionEvent: Decodable, Identifiable, Hashable, Sendable {
    let protocolVersion: String
    let eventId: String
    let sequence: Int
    let cursor: String
    let type: String
    let sessionId: V2SessionID
    let emittedAt: String
    let payload: JSONValue
    /// Client receipt time, excluded from the wire contract. Used to order refresh barriers.
    var receivedAt: Date = Date()

    enum CodingKeys: String, CodingKey {
        case protocolVersion, eventId, sequence, cursor, type, sessionId, emittedAt, payload
    }

    var id: String { eventId }

    var isLiveProjection: Bool {
        ["session.meta.updated", "runtime.state.updated", "runtime.capability.updated", "runtime.catalog.updated"].contains(type)
    }
}

nonisolated struct V2EventRecoveryResponse: Decodable, Hashable, Sendable {
    let events: [V2SessionEvent]
    let nextCursor: String
    let snapshotRequired: Bool
    let serverTime: String
}

/// One Wiki vault change hint. Hints are not data: the phone always re-scans
/// the vault, so only the fact that something changed matters.
nonisolated struct V2WikiChangeEvent: Decodable, Hashable, Sendable {
    let type: String
    let kind: String?
    let paths: [String]?
    let count: Int?
    let at: String?
}

/// One server-decided local-notification record. v1 `/push/notifications`
/// projects the same event remote push delivers; legacy dashboard snapshots
/// used camelCase fields without `deviceId`/`encrypted`, so decoding accepts
/// both spellings and keeps encrypted records content-free.
nonisolated struct V2DashboardNotification: Decodable, Hashable, Identifiable {
    let id: String
    let sessionId: String?
    let deviceId: String?
    let encrypted: Bool
    let type: String
    let title: String
    let preview: String?
    let summary: String?
    let deepLink: String?
    let createdAt: String?

    /// Encrypted records never expose a session for routing or banner tap-back.
    var effectiveSessionId: String? {
        guard !encrypted, let sessionId, !sessionId.isEmpty else { return nil }
        return sessionId
    }

    enum CodingKeys: String, CodingKey {
        case id
        case type
        case title
        case preview
        case summary
        case encrypted
        case sessionId
        case sessionIdSnake = "session_id"
        case deviceId
        case deviceIdSnake = "device_id"
        case deepLink
        case deepLinkSnake = "deep_link"
        case createdAt
        case createdAtSnake = "created_at"
    }

    init(
        id: String,
        sessionId: String? = nil,
        deviceId: String? = nil,
        encrypted: Bool = false,
        type: String,
        title: String,
        preview: String? = nil,
        summary: String? = nil,
        deepLink: String? = nil,
        createdAt: String? = nil
    ) {
        self.id = id
        self.encrypted = encrypted
        self.sessionId = encrypted ? nil : sessionId
        self.deviceId = deviceId
        self.type = type
        self.title = title
        self.preview = preview
        self.summary = summary
        self.deepLink = deepLink
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(String.self, forKey: .id)
        let encrypted = try container.decodeIfPresent(Bool.self, forKey: .encrypted) ?? false
        let sessionCamel = try container.decodeIfPresent(String.self, forKey: .sessionId)
        let sessionSnake = try container.decodeIfPresent(String.self, forKey: .sessionIdSnake)
        let deviceCamel = try container.decodeIfPresent(String.self, forKey: .deviceId)
        let deviceSnake = try container.decodeIfPresent(String.self, forKey: .deviceIdSnake)
        let deepLinkCamel = try container.decodeIfPresent(String.self, forKey: .deepLink)
        let deepLinkSnake = try container.decodeIfPresent(String.self, forKey: .deepLinkSnake)
        let createdCamel = try container.decodeIfPresent(String.self, forKey: .createdAt)
        let createdSnake = try container.decodeIfPresent(String.self, forKey: .createdAtSnake)
        self.init(
            id: id,
            sessionId: sessionCamel ?? sessionSnake,
            deviceId: deviceCamel ?? deviceSnake,
            encrypted: encrypted,
            type: try container.decodeIfPresent(String.self, forKey: .type) ?? "activity",
            title: try container.decodeIfPresent(String.self, forKey: .title) ?? "Afield",
            preview: try container.decodeIfPresent(String.self, forKey: .preview),
            summary: try container.decodeIfPresent(String.self, forKey: .summary),
            deepLink: deepLinkCamel ?? deepLinkSnake,
            createdAt: createdCamel ?? createdSnake
        )
    }
}

nonisolated struct V2DashboardNotificationsResponse: Decodable, Hashable {
    let notifications: [V2DashboardNotification]
    /// Present on servers that moved the background keep-alive decision here.
    let sessions: [V2SessionMeta]?
    let serverTime: String

    enum CodingKeys: String, CodingKey {
        case notifications
        case sessions
        case serverTime
        case serverTimeSnake = "server_time"
    }

    init(notifications: [V2DashboardNotification], sessions: [V2SessionMeta]? = nil, serverTime: String) {
        self.notifications = notifications
        self.sessions = sessions
        self.serverTime = serverTime
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let notifications = try container.decodeIfPresent([V2DashboardNotification].self, forKey: .notifications) ?? []
        let sessions = try container.decodeIfPresent([V2SessionMeta].self, forKey: .sessions)
        let serverTimeCamel = try container.decodeIfPresent(String.self, forKey: .serverTime)
        let serverTimeSnake = try container.decodeIfPresent(String.self, forKey: .serverTimeSnake)
        self.init(
            notifications: notifications,
            sessions: sessions,
            serverTime: serverTimeCamel ?? serverTimeSnake ?? ""
        )
    }
}

nonisolated struct V2DashboardSnapshot: Decodable, Hashable {
    let type: String
    let connectors: [V2Connector]
    let projects: [V2Project]
    let sessionPages: V2DashboardSessionPages
    let sessions: [V2SessionMeta]
    /// Optional so a build talking to an older server still decodes.
    let notifications: [V2DashboardNotification]?
    let serverTime: String
}
