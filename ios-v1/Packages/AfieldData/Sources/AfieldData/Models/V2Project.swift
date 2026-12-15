import Foundation

/// Project metadata shared by the app and the v1 dashboard mapping.
public struct V2Project: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let userId: String
    public let connectorId: V2ConnectorID
    public let name: String
    public let workspacePath: String
    public let manuallyCreated: Bool
    public let pinned: Bool
    public let pinnedAt: String?
    public let activeSessionCount: Int
    public let sidebarSessionCounts: V2ProjectSessionCounts
    public let lastActivityAt: String?
    public let createdAt: String
    public let updatedAt: String

    public init(
        id: String,
        userId: String,
        connectorId: V2ConnectorID,
        name: String,
        workspacePath: String,
        manuallyCreated: Bool,
        pinned: Bool,
        pinnedAt: String?,
        activeSessionCount: Int,
        sidebarSessionCounts: V2ProjectSessionCounts,
        lastActivityAt: String?,
        createdAt: String,
        updatedAt: String
    ) {
        self.id = id
        self.userId = userId
        self.connectorId = connectorId
        self.name = name
        self.workspacePath = workspacePath
        self.manuallyCreated = manuallyCreated
        self.pinned = pinned
        self.pinnedAt = pinnedAt
        self.activeSessionCount = activeSessionCount
        self.sidebarSessionCounts = sidebarSessionCounts
        self.lastActivityAt = lastActivityAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct V2ProjectSessionCounts: Codable, Hashable, Sendable {
    public let active: Int
    public let archived: Int

    public init(active: Int, archived: Int) {
        self.active = active
        self.archived = archived
    }
}
