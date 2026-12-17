import Foundation

public enum V2ConnectorPresence: String, Codable, Hashable, Sendable {
    case online
    case offline
    case unknown

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: value) ?? .unknown
    }
}

/// Session metadata shared by the app and the AAP snapshot mapper.
public struct V2SessionMeta: Codable, Identifiable, Hashable, Sendable {
    public let id: V2SessionID
    public let connectorId: V2ConnectorID
    public var projectId: String? = nil
    public let runtime: V2RuntimeID
    public var runtimeId: V2RuntimeID? = nil
    public var runtimeType: String? = nil
    public var runtimeName: String? = nil
    public var runtimeTypeDisplayName: String? = nil
    public let externalSessionId: String?
    public let title: String?
    public let cwd: String?
    public var status: V2RuntimeStatus
    /// Live background agents/commands; a turn that ends above zero is not final.
    public var backgroundTasks: Int? = nil
    public let takeover: Bool
    public let connectorStatus: V2ConnectorPresence
    public let pinned: Bool
    public let pinnedAt: String?
    public let archived: Bool
    public let archivedAt: String?
    public let userArchived: Bool
    public let sourceAvailability: String
    public let sourceAvailabilityReason: String?
    public let sourceAvailabilityUpdatedAt: String?
    public let sourceObservationOrigin: String?
    public let archiveSource: String?
    public var unread: Bool
    public var lastReadSeq: Int
    public let latestTurnEndSeq: Int
    /// The Runtime turn id of the last ended turn. Optional and additive:
    /// older servers omit it and the footer falls back to the runtime-state
    /// rule; a matching row `source.turnId` is the durable turn boundary.
    public var latestTurnId: V2TurnID? = nil
    /// The status of that last ended turn (`completed` / `interrupted` /
    /// `error`). Additive and optional: absent when the session has no ended
    /// turn (or the producer is older). The turn-end cue uses it so a stopped
    /// or failed turn settles the page without announcing a normal completion.
    public var latestTurnStatus: V2TurnStatus? = nil
    public let lastSyncedAt: String?
    public let sourceObservedAt: String?
    public let lastActivityAt: String?
    public let lastItemAt: String?
    public let lastItemOrderSeq: Int?
    public let sortAt: String?
    public let updatedSeq: Int
    public var createdAt: String? = nil
    /// AAP `ext["afield/sort_key"]` (additive; the v2 wire model had no field).
    public var sortKey: String? = nil
    /// AAP `ext["afield/hidden"]` (additive; the v2 wire model had no field).
    public var hidden: Bool? = nil
    /// Whether the legacy v2 takeover toggle applies. AAP sessions are driven
    /// directly (no cross-device takeover switch), so the mapper emits false
    /// to hide that legacy control while still keeping `takeover == true` for
    /// the composer/writability gates. Absent means true (legacy sessions).
    public var takeoverSupported: Bool? = nil
    /// Whether the workspace Changes entry (branch diff / change scopes) has a
    /// data source for this session. AAP sessions read changes from the
    /// connector over the v1 device tunnel (`get_changes` /
    /// `get_change_scopes`, M2 #10) and never fall back to the legacy
    /// `/api/v2` changes endpoints. Absent means true (legacy sessions).
    public var changesSupported: Bool? = nil

    public var effectiveRuntimeId: V2RuntimeID { runtimeId ?? runtime }

    public init(
        id: V2SessionID,
        connectorId: V2ConnectorID,
        projectId: String? = nil,
        runtime: V2RuntimeID,
        runtimeId: V2RuntimeID? = nil,
        runtimeType: String? = nil,
        runtimeName: String? = nil,
        runtimeTypeDisplayName: String? = nil,
        externalSessionId: String?,
        title: String?,
        cwd: String?,
        status: V2RuntimeStatus,
        backgroundTasks: Int? = nil,
        takeover: Bool,
        connectorStatus: V2ConnectorPresence,
        pinned: Bool,
        pinnedAt: String?,
        archived: Bool,
        archivedAt: String?,
        userArchived: Bool,
        sourceAvailability: String,
        sourceAvailabilityReason: String?,
        sourceAvailabilityUpdatedAt: String?,
        sourceObservationOrigin: String?,
        archiveSource: String?,
        unread: Bool,
        lastReadSeq: Int,
        latestTurnEndSeq: Int,
        latestTurnId: V2TurnID? = nil,
        latestTurnStatus: V2TurnStatus? = nil,
        lastSyncedAt: String?,
        sourceObservedAt: String?,
        lastActivityAt: String?,
        lastItemAt: String?,
        lastItemOrderSeq: Int?,
        sortAt: String?,
        updatedSeq: Int,
        createdAt: String? = nil,
        sortKey: String? = nil,
        hidden: Bool? = nil,
        takeoverSupported: Bool? = nil,
        changesSupported: Bool? = nil
    ) {
        self.id = id
        self.connectorId = connectorId
        self.projectId = projectId
        self.runtime = runtime
        self.runtimeId = runtimeId
        self.runtimeType = runtimeType
        self.runtimeName = runtimeName
        self.runtimeTypeDisplayName = runtimeTypeDisplayName
        self.externalSessionId = externalSessionId
        self.title = title
        self.cwd = cwd
        self.status = status
        self.backgroundTasks = backgroundTasks
        self.takeover = takeover
        self.connectorStatus = connectorStatus
        self.pinned = pinned
        self.pinnedAt = pinnedAt
        self.archived = archived
        self.archivedAt = archivedAt
        self.userArchived = userArchived
        self.sourceAvailability = sourceAvailability
        self.sourceAvailabilityReason = sourceAvailabilityReason
        self.sourceAvailabilityUpdatedAt = sourceAvailabilityUpdatedAt
        self.sourceObservationOrigin = sourceObservationOrigin
        self.archiveSource = archiveSource
        self.unread = unread
        self.lastReadSeq = lastReadSeq
        self.latestTurnEndSeq = latestTurnEndSeq
        self.latestTurnId = latestTurnId
        self.latestTurnStatus = latestTurnStatus
        self.lastSyncedAt = lastSyncedAt
        self.sourceObservedAt = sourceObservedAt
        self.lastActivityAt = lastActivityAt
        self.lastItemAt = lastItemAt
        self.lastItemOrderSeq = lastItemOrderSeq
        self.sortAt = sortAt
        self.updatedSeq = updatedSeq
        self.createdAt = createdAt
        self.sortKey = sortKey
        self.hidden = hidden
        self.takeoverSupported = takeoverSupported
        self.changesSupported = changesSupported
    }
}
