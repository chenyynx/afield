import AfieldClientCore
import Foundation

/// Maps v1 AAP sessions and device projects onto the v2 dashboard shapes the
/// frozen list/sidebar views consume. All mapping is pure and synchronous so
/// the package tests can cover it from fixtures without a tunnel.
public struct AapDashboardMapper: Sendable {
    public init() {}

    public func mapSession(
        _ session: AAPSession,
        connectorID: V2ConnectorID,
        connectorStatus: V2ConnectorPresence,
        projectID: String?
    ) -> V2SessionMeta {
        let archived = session.isArchived
        return V2SessionMeta(
            id: session.id,
            connectorId: connectorID,
            projectId: projectID,
            runtime: session.agent.id,
            runtimeId: session.agent.id,
            runtimeType: session.agent.id,
            runtimeName: session.agent.title ?? session.agent.id,
            runtimeTypeDisplayName: session.agent.title,
            externalSessionId: session.nativeSessionID,
            title: session.title,
            cwd: session.cwd,
            status: Self.mapStatus(session.status),
            backgroundTasks: nil,
            takeover: true,
            connectorStatus: connectorStatus,
            pinned: session.isPinned,
            pinnedAt: nil,
            archived: archived,
            archivedAt: nil,
            userArchived: archived,
            sourceAvailability: "available",
            sourceAvailabilityReason: nil,
            sourceAvailabilityUpdatedAt: nil,
            sourceObservationOrigin: nil,
            archiveSource: archived ? "user" : nil,
            unread: session.isUnread,
            lastReadSeq: 0,
            latestTurnEndSeq: 0,
            latestTurnId: nil,
            lastSyncedAt: session.updatedAt,
            sourceObservedAt: nil,
            lastActivityAt: session.updatedAt,
            lastItemAt: nil,
            lastItemOrderSeq: nil,
            sortAt: session.updatedAt,
            updatedSeq: 0,
            createdAt: session.createdAt,
            sortKey: session.sortKey,
            hidden: session.isHidden,
            takeoverSupported: false,
            changesSupported: false
        )
    }

    public func mapSummary(
        _ summary: SessionSummary,
        deviceID: V2ConnectorID,
        connectorStatus: V2ConnectorPresence,
        projectID: String?
    ) -> V2SessionMeta {
        let archived = summary.archived ?? false
        let hidden = summary.hidden ?? false
        return V2SessionMeta(
            id: summary.id,
            connectorId: deviceID,
            projectId: projectID,
            runtime: summary.agent,
            runtimeId: summary.agent,
            runtimeType: summary.agent,
            runtimeName: nil,
            runtimeTypeDisplayName: nil,
            externalSessionId: nil,
            title: summary.title,
            cwd: summary.cwd.isEmpty ? nil : summary.cwd,
            status: Self.mapStatus(summary.state),
            backgroundTasks: nil,
            takeover: true,
            connectorStatus: connectorStatus,
            pinned: summary.pinned ?? false,
            pinnedAt: nil,
            archived: archived,
            archivedAt: nil,
            userArchived: archived,
            sourceAvailability: "available",
            sourceAvailabilityReason: nil,
            sourceAvailabilityUpdatedAt: nil,
            sourceObservationOrigin: nil,
            archiveSource: archived ? "user" : nil,
            unread: summary.unread ?? false,
            lastReadSeq: 0,
            latestTurnEndSeq: 0,
            latestTurnId: nil,
            lastSyncedAt: summary.updatedAt,
            sourceObservedAt: nil,
            lastActivityAt: summary.updatedAt,
            lastItemAt: nil,
            lastItemOrderSeq: nil,
            sortAt: summary.updatedAt,
            updatedSeq: 0,
            createdAt: nil,
            sortKey: nil,
            hidden: hidden,
            takeoverSupported: false,
            changesSupported: false
        )
    }

    public func mapMerged(
        _ item: MergedSessionItem,
        connectorStatus: V2ConnectorPresence,
        projectID: String?
    ) -> V2SessionMeta {
        let archived = item.archived
        let cwd = item.cwd.isEmpty ? nil : item.cwd
        return V2SessionMeta(
            id: item.id,
            connectorId: item.deviceID,
            projectId: projectID,
            runtime: item.agent,
            runtimeId: item.agent,
            runtimeType: item.agent,
            runtimeName: nil,
            runtimeTypeDisplayName: nil,
            externalSessionId: nil,
            title: item.title,
            cwd: cwd,
            status: Self.mapStatus(item.state),
            backgroundTasks: nil,
            takeover: true,
            connectorStatus: connectorStatus,
            pinned: item.pinned,
            pinnedAt: nil,
            archived: archived,
            archivedAt: nil,
            userArchived: archived,
            sourceAvailability: "available",
            sourceAvailabilityReason: nil,
            sourceAvailabilityUpdatedAt: nil,
            sourceObservationOrigin: nil,
            archiveSource: archived ? "user" : nil,
            unread: item.unread,
            lastReadSeq: 0,
            latestTurnEndSeq: 0,
            latestTurnId: nil,
            lastSyncedAt: item.updatedAt,
            sourceObservedAt: nil,
            lastActivityAt: item.updatedAt,
            lastItemAt: nil,
            lastItemOrderSeq: nil,
            sortAt: item.updatedAt,
            updatedSeq: 0,
            createdAt: nil,
            sortKey: item.sortKey,
            hidden: item.hidden,
            takeoverSupported: false,
            changesSupported: false
        )
    }

    public func mapProject(
        _ record: ProjectsListResponseProjectRecord,
        connectorID: V2ConnectorID,
        accountID: String,
        sessions: [V2SessionMeta]
    ) -> V2Project {
        Self.project(
            id: record.id,
            connectorID: connectorID,
            accountID: accountID,
            name: record.name,
            cwd: record.cwd,
            manuallyCreated: record.manual,
            pinned: record.pinned,
            createdAt: record.createdAt,
            updatedAt: record.updatedAt,
            sessions: sessions
        )
    }

    public func mapProject(
        _ record: ProjectRecord,
        connectorID: V2ConnectorID,
        accountID: String,
        sessions: [V2SessionMeta]
    ) -> V2Project {
        Self.project(
            id: record.id,
            connectorID: connectorID,
            accountID: accountID,
            name: record.name,
            cwd: record.cwd,
            manuallyCreated: record.manual,
            pinned: record.pinned,
            createdAt: record.createdAt,
            updatedAt: record.updatedAt,
            sessions: sessions
        )
    }

    /// Resolves the persistent project that owns a session cwd, folding agent
    /// worktrees back onto their repository (the connector already created the
    /// project for that canonical cwd). Archived records are ignored.
    public static func projectID(
        forCwd cwd: String?,
        projects: [ProjectsListResponseProjectRecord],
        deviceOS: String?
    ) -> String? {
        guard let cwd else { return nil }
        let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let folded = SidebarTree.projectCwdOf(trimmed)
        let active = projects.filter { !$0.archived && !$0.cwd.isEmpty }
        let candidates = [trimmed, folded].compactMap { ProjectWorkspacePath.key($0, deviceOS: deviceOS) }
        for candidate in candidates {
            if let match = active.first(where: {
                ProjectWorkspacePath.key($0.cwd, deviceOS: deviceOS) == candidate
            }) {
                return match.id
            }
        }
        return nil
    }

    public static func projectID(
        forCwd cwd: String?,
        projects: [V2Project],
        deviceOS: String?
    ) -> String? {
        guard let cwd else { return nil }
        let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let folded = SidebarTree.projectCwdOf(trimmed)
        let candidates = [trimmed, folded].compactMap { ProjectWorkspacePath.key($0, deviceOS: deviceOS) }
        for candidate in candidates {
            if let match = projects.first(where: {
                ProjectWorkspacePath.key($0.workspacePath, deviceOS: deviceOS) == candidate
            }) {
                return match.id
            }
        }
        return nil
    }

    private static func project(
        id: String,
        connectorID: V2ConnectorID,
        accountID: String,
        name: String,
        cwd: String,
        manuallyCreated: Bool,
        pinned: Bool,
        createdAt: String,
        updatedAt: String,
        sessions: [V2SessionMeta]
    ) -> V2Project {
        let owned = sessions.filter { $0.projectId == id && $0.hidden != true }
        let active = owned.filter { !$0.archived }
        let archived = owned.filter(\.archived)
        let lastActivityAt = owned.compactMap { session -> String? in
            [session.sortAt, session.lastActivityAt, session.createdAt]
                .compactMap { $0 }
                .first { !$0.isEmpty }
        }.max()
        return V2Project(
            id: id,
            userId: accountID,
            connectorId: connectorID,
            name: name,
            workspacePath: cwd,
            manuallyCreated: manuallyCreated,
            pinned: pinned,
            pinnedAt: nil,
            activeSessionCount: active.count,
            sidebarSessionCounts: V2ProjectSessionCounts(active: active.count, archived: archived.count),
            lastActivityAt: lastActivityAt,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    private static func mapStatus(_ raw: String) -> V2RuntimeStatus {
        switch raw {
        case "idle": return .idle
        case "running": return .running
        case "waiting", "waiting_interaction": return .waiting
        case "error": return .error
        case "pending": return .pending
        default: return .unknown
        }
    }
}
