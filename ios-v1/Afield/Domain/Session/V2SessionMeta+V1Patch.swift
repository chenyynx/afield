import AfieldClientCore
import Foundation

extension V2SessionMeta {
    /// Copies a v1 list row with only the fields the v1 workbench metadata
    /// endpoints / presence changes can update. Seq/timeline fields stay with
    /// the authoritative snapshot stream.
    func v1Patched(
        connectorStatus: V2ConnectorPresence? = nil,
        title: String? = nil,
        pinned: Bool? = nil,
        archived: Bool? = nil,
        unread: Bool? = nil,
        sortKey: String? = nil,
        hidden: Bool? = nil
    ) -> V2SessionMeta {
        let nextArchived = archived ?? self.archived
        return V2SessionMeta(
            id: id,
            connectorId: connectorId,
            projectId: projectId,
            runtime: runtime,
            runtimeId: runtimeId,
            runtimeType: runtimeType,
            runtimeName: runtimeName,
            runtimeTypeDisplayName: runtimeTypeDisplayName,
            externalSessionId: externalSessionId,
            title: title ?? self.title,
            cwd: cwd,
            status: status,
            backgroundTasks: backgroundTasks,
            takeover: takeover,
            connectorStatus: connectorStatus ?? self.connectorStatus,
            pinned: pinned ?? self.pinned,
            pinnedAt: pinnedAt,
            archived: nextArchived,
            archivedAt: archivedAt,
            userArchived: archived.map { _ in nextArchived } ?? userArchived,
            sourceAvailability: sourceAvailability,
            sourceAvailabilityReason: sourceAvailabilityReason,
            sourceAvailabilityUpdatedAt: sourceAvailabilityUpdatedAt,
            sourceObservationOrigin: sourceObservationOrigin,
            archiveSource: archived != nil ? (nextArchived ? "user" : nil) : archiveSource,
            unread: unread ?? self.unread,
            lastReadSeq: lastReadSeq,
            latestTurnEndSeq: latestTurnEndSeq,
            latestTurnId: latestTurnId,
            latestTurnStatus: latestTurnStatus,
            lastSyncedAt: lastSyncedAt,
            sourceObservedAt: sourceObservedAt,
            lastActivityAt: lastActivityAt,
            lastItemAt: lastItemAt,
            lastItemOrderSeq: lastItemOrderSeq,
            sortAt: sortAt,
            updatedSeq: updatedSeq,
            createdAt: createdAt,
            sortKey: sortKey ?? self.sortKey,
            hidden: hidden ?? self.hidden,
            takeoverSupported: takeoverSupported,
            changesSupported: changesSupported
        )
    }

    func applyingWorkbenchMeta(_ meta: WorkbenchSessionMeta) -> V2SessionMeta {
        v1Patched(
            title: meta.title,
            pinned: meta.pinned,
            archived: meta.archived,
            unread: meta.unread,
            sortKey: meta.sortKey,
            hidden: meta.hidden
        )
    }
}
