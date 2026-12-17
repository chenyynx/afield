import Foundation
import Testing
import AfieldData
@testable import AfieldAppCore

/// Ported from the v2 client suite (TimelineTurnActionsTests): the footer's
/// durable turn-end seal (`latestTurnId` / `latestTurnEndSeq`) decides the
/// latest bucket independently of runtime-state freshness.
@Suite struct TimelineTurnActionsTests {
    private func row(_ id: String, type: String = "message", role: String = "assistant",
                     text: String = "", status: String = "done", turnId: String? = nil,
                     seq: Int = 10) throws -> ChatTimelineRowModel {
        let item = try TestFixtures.item(id, type: type, status: status,
                                         role: role, order: seq, turn: turnId,
                                         content: ["text": text])
        return ChatTimelineRowModel(item)
    }

    @Test func latestTurnSealComparesTheBucketAndTheEndRecord() {
        #expect(TimelineTurnActions.latestTurnSeal(
            bucketTurnID: "turn-a", bucketMaxMainSeq: 10,
            latestTurnId: nil, latestTurnEndSeq: 0) == nil)
        #expect(TimelineTurnActions.latestTurnSeal(
            bucketTurnID: nil, bucketMaxMainSeq: 10,
            latestTurnId: "turn-a", latestTurnEndSeq: 10) == nil)
        #expect(TimelineTurnActions.latestTurnSeal(
            bucketTurnID: "turn-a", bucketMaxMainSeq: 10,
            latestTurnId: "turn-a", latestTurnEndSeq: 5) == true)
        #expect(TimelineTurnActions.latestTurnSeal(
            bucketTurnID: "turn-b", bucketMaxMainSeq: 10,
            latestTurnId: "turn-a", latestTurnEndSeq: 10) == true)
        #expect(TimelineTurnActions.latestTurnSeal(
            bucketTurnID: "turn-b", bucketMaxMainSeq: 11,
            latestTurnId: "turn-a", latestTurnEndSeq: 10) == false)
        // Offline cannot prove a newer turn is open; keep the last known footer.
        #expect(TimelineTurnActions.latestTurnSeal(
            bucketTurnID: "turn-b", bucketMaxMainSeq: 11,
            latestTurnId: "turn-a", latestTurnEndSeq: 10,
            connectorOffline: true) == nil)
        // A runtime state that covers every main row and says idle proves the
        // same thing from the other side: fall back to the state rule.
        #expect(TimelineTurnActions.latestTurnSeal(
            bucketTurnID: "turn-b", bucketMaxMainSeq: 11,
            latestTurnId: "turn-a", latestTurnEndSeq: 10,
            stateCoversMain: true) == nil)
        #expect(TimelineTurnActions.latestTurnSeal(
            bucketTurnID: "turn-b", bucketMaxMainSeq: 11,
            latestTurnId: "turn-a", latestTurnEndSeq: 10,
            stateCoversMain: false) == false)
    }

    @Test func aDeclaredTurnEndSealsOnlyTheMatchingOrOlderBucket() throws {
        let rows = try [
            row("u-a", role: "user", turnId: "turn-a", seq: 10),
            row("r-a", text: "A", turnId: "turn-a", seq: 11),
            row("u-b", role: "user", turnId: "turn-b", seq: 20),
            row("r-b", text: "B", turnId: "turn-b", seq: 21),
        ]
        let groups = TimelineGrouping.groups(rows, interactionTargets: [])

        let matched = TimelineTurnActions.build(
            groups: groups, suppressLatest: true,
            latestTurnId: "turn-b", latestTurnEndSeq: 15)
        #expect(matched["r-a"]?.copyText == "A")
        #expect(matched["r-b"]?.copyText == "B")

        let newer = TimelineTurnActions.build(
            groups: groups, suppressLatest: false,
            latestTurnId: "turn-a", latestTurnEndSeq: 15)
        #expect(newer["r-a"]?.copyText == "A")
        #expect(newer["r-b"] == nil)
    }
}
