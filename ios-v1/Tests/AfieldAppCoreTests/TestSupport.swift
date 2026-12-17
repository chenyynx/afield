import Foundation
import Testing
import AfieldData
@testable import AfieldAppCore

/// Builders for the app-core models under test. They assemble the v3/AAP
/// shapes the mappers produce (V2SessionMeta / V2RuntimeState / V2TimelineItem
/// / V2SessionSnapshot) directly instead of decoding legacy v2 wire fixtures.
enum TestFixtures {
    static let sessionID = "session-1"
    static let runtimeID = "claude"
    static let now = "2026-12-17T00:00:00.000Z"

    static func meta(
        id: String = sessionID,
        status: V2RuntimeStatus = .idle,
        latestTurnId: String? = nil,
        latestTurnStatus: V2TurnStatus? = nil,
        latestTurnEndSeq: Int = 0,
        updatedSeq: Int = 0,
        connectorStatus: V2ConnectorPresence = .online
    ) -> V2SessionMeta {
        V2SessionMeta(
            id: id,
            connectorId: "device-1",
            projectId: "project-1",
            runtime: runtimeID,
            runtimeId: runtimeID,
            runtimeType: runtimeID,
            runtimeName: "Claude Code",
            runtimeTypeDisplayName: "Claude Code",
            externalSessionId: "native-1",
            title: "Test session",
            cwd: "/tmp/project",
            status: status,
            backgroundTasks: nil,
            takeover: true,
            connectorStatus: connectorStatus,
            pinned: false,
            pinnedAt: nil,
            archived: false,
            archivedAt: nil,
            userArchived: false,
            sourceAvailability: "available",
            sourceAvailabilityReason: nil,
            sourceAvailabilityUpdatedAt: nil,
            sourceObservationOrigin: nil,
            archiveSource: nil,
            unread: false,
            lastReadSeq: 0,
            latestTurnEndSeq: latestTurnEndSeq,
            latestTurnId: latestTurnId,
            latestTurnStatus: latestTurnStatus,
            lastSyncedAt: nil,
            sourceObservedAt: nil,
            lastActivityAt: nil,
            lastItemAt: nil,
            lastItemOrderSeq: nil,
            sortAt: nil,
            updatedSeq: updatedSeq,
            createdAt: nil,
            sortKey: nil,
            hidden: nil,
            takeoverSupported: false,
            changesSupported: false
        )
    }

    static func state(
        sessionID: String = TestFixtures.sessionID,
        status: V2RuntimeStatus,
        updatedSeq: Int = 0
    ) -> V2RuntimeState {
        V2RuntimeState(
            sessionId: sessionID,
            runtime: runtimeID,
            runtimeId: runtimeID,
            runtimeType: runtimeID,
            externalSessionId: "native-1",
            status: status,
            selections: [:],
            statusReason: nil,
            error: nil,
            metadata: .object([:]),
            updatedSeq: updatedSeq,
            createdAt: now,
            updatedAt: now
        )
    }

    /// One session observation shaped like the AAP projection's output.
    static func sessionData(
        status: V2RuntimeStatus,
        fresh: Bool,
        latestTurnId: String? = nil,
        latestTurnStatus: V2TurnStatus? = nil,
        latestTurnEndSeq: Int = 0,
        stateUpdatedSeq: Int = 0,
        items: [V2TimelineItem] = []
    ) -> V2SessionData {
        let snapshot = V2SessionSnapshot(
            session: meta(
                status: status,
                latestTurnId: latestTurnId,
                latestTurnStatus: latestTurnStatus,
                latestTurnEndSeq: latestTurnEndSeq,
                updatedSeq: stateUpdatedSeq
            ),
            state: state(status: status, updatedSeq: stateUpdatedSeq),
            timeline: V2TimelineSnapshot(items: items, nextSeq: 1, hasMore: false),
            approvals: [],
            notices: [],
            effectiveCapabilities: V2RuntimeCapabilitySnapshot(revision: 0, capabilities: []),
            runtimeCapabilities: V2RuntimeCapabilitySnapshot(revision: 0, capabilities: []),
            catalogs: [:],
            eventCursor: "seq:0",
            serverTime: now
        )
        var data = V2SessionData(snapshot: snapshot)
        data.liveStateIsFresh = fresh
        return data
    }

    /// A timeline row decoded through the same path the transport uses.
    static func item(
        _ id: String,
        type: String = "tool",
        status: String = "done",
        role: String? = nil,
        order: Int,
        turn: String? = nil,
        source: [String: Any] = [:],
        content: [String: Any] = [:]
    ) throws -> V2TimelineItem {
        var value: [String: Any] = [
            "id": id,
            "sessionId": sessionID,
            "orderSeq": order,
            // The AAP mapper stamps updatedSeq = orderSeq on every row; mirror
            // it so footer coverage facts see realistic sequences.
            "updatedSeq": order,
            "revision": 1,
            "type": type,
            "status": status,
            "content": content,
        ]
        if let role { value["role"] = role }
        var mergedSource = source
        if let turn { mergedSource["turnId"] = turn }
        if !mergedSource.isEmpty { value["source"] = mergedSource }
        let data = try JSONSerialization.data(withJSONObject: value)
        return try JSONDecoder().decode(V2TimelineItem.self, from: data)
    }
}
