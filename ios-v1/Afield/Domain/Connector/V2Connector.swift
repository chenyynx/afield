import Foundation

nonisolated struct V2ConnectorSummary: Codable, Hashable {
    let runtimes: [String]?
    let activeSessions: Int?
    let pendingApprovals: Int?

    init(runtimes: [String]? = nil, activeSessions: Int? = nil, pendingApprovals: Int? = nil) {
        self.runtimes = runtimes
        self.activeSessions = activeSessions
        self.pendingApprovals = pendingApprovals
    }
}

nonisolated struct V2Connector: Codable, Identifiable, Hashable {
    let id: V2ConnectorID
    let userId: String
    let name: String
    let connectorKind: String
    let deviceOs: String?
    let status: V2ConnectorPresence
    let lastSeenAt: String?
    let createdAt: String
    let updatedAt: String
    /// v1 `afield.v1.Control` device fields. Optional so rows persisted before
    /// the v1 device directory (GRDB library / JSON archive) still decode.
    let color: String?
    let connectorVersion: String?
    let modeHint: String?
    let e2ePublicKeyHint: String?
    let ownership: String?
    let shareId: String?
    let shareRole: String?
    let sharedAt: String?
    let ownerUserId: String?
    let ownerDisplayName: String?
    let summary: V2ConnectorSummary?

    init(
        id: V2ConnectorID,
        userId: String,
        name: String,
        connectorKind: String,
        deviceOs: String?,
        status: V2ConnectorPresence,
        lastSeenAt: String?,
        createdAt: String,
        updatedAt: String,
        color: String? = nil,
        connectorVersion: String? = nil,
        modeHint: String? = nil,
        e2ePublicKeyHint: String? = nil,
        ownership: String? = nil,
        shareId: String? = nil,
        shareRole: String? = nil,
        sharedAt: String? = nil,
        ownerUserId: String? = nil,
        ownerDisplayName: String? = nil,
        summary: V2ConnectorSummary? = nil
    ) {
        self.id = id
        self.userId = userId
        self.name = name
        self.connectorKind = connectorKind
        self.deviceOs = deviceOs
        self.status = status
        self.lastSeenAt = lastSeenAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.color = color
        self.connectorVersion = connectorVersion
        self.modeHint = modeHint
        self.e2ePublicKeyHint = e2ePublicKeyHint
        self.ownership = ownership
        self.shareId = shareId
        self.shareRole = shareRole
        self.sharedAt = sharedAt
        self.ownerUserId = ownerUserId
        self.ownerDisplayName = ownerDisplayName
        self.summary = summary
    }

    nonisolated var isShared: Bool { ownership == "shared" }
    nonisolated var isEncrypted: Bool { modeHint == "encrypted" }
    nonisolated var isOwner: Bool { !isShared }
}

/// What the frozen views may expose for one device. The v1 Control directory
/// backs presence and owner rename/delete/color now; the legacy v2 runtime,
/// file, project and session surfaces depend on `/api/v2` endpoints that
/// F3/D-E rewire, so they stay off until then (capability-driven gating).
nonisolated struct V2ConnectorCapabilities: Hashable {
    let canManageDevice: Bool
    let canRotateCredential: Bool
    let managesAgentRuntimes: Bool
    let readsWorkspaceFiles: Bool
    let managesProjects: Bool
    let createsSessions: Bool
}

extension V2Connector {
    nonisolated var capabilities: V2ConnectorCapabilities {
        V2ConnectorCapabilities(
            canManageDevice: isOwner,
            // v1 devices authenticate through the device login flow and are
            // revoked by deleting the device; there is no connector-token rotation.
            canRotateCredential: false,
            // v1 agent inventory/settings (`afield.v1.Agents`), project CRUD
            // and new-session preparation are wired; workspace file previews
            // remain on the legacy service until the v1 file slice lands.
            managesAgentRuntimes: isOwner,
            readsWorkspaceFiles: false,
            managesProjects: isOwner,
            createsSessions: isOwner
        )
    }
}

nonisolated struct V2ConnectorListResponse: Decodable, Hashable {
    let connectors: [V2Connector]
    let serverTime: String
}

nonisolated struct V2ConnectorResponse: Decodable, Hashable {
    let connector: V2Connector
    let serverTime: String
}

nonisolated struct V2ConnectorCreateRequest: Encodable, Hashable {
    let name: String
}

nonisolated struct V2ConnectorCreateResponse: Decodable, Hashable {
    let connector: V2Connector
    let connectorToken: String
    let tokenPrefix: String
}

nonisolated struct V2ConnectorUpdateRequest: Encodable, Hashable {
    let name: String
}

nonisolated struct V2ConnectorRevokeResponse: Decodable, Hashable, Identifiable {
    let connector: V2Connector
    let connectorToken: String
    let tokenPrefix: String
    let serverTime: String

    var id: V2ConnectorID { connector.id }
}

nonisolated enum V2ConnectorSessionArchiveScope: String, Encodable, Hashable {
    case active
    case archived
    case all
}

nonisolated struct V2ConnectorSessionArchiveRequest: Encodable, Hashable {
    let archived: Bool
    let scope: V2ConnectorSessionArchiveScope
}

nonisolated struct V2ConnectorSessionArchiveResponse: Decodable, Hashable {
    let sessions: [V2SessionMeta]
    let affected: Int
    let serverTime: String
}
