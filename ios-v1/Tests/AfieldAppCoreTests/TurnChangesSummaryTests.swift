import Foundation
import Testing
import AfieldData
@testable import AfieldAppCore

/// Ported from the v2 client suite (TurnChangesSummaryTests) against the
/// AAP-shaped rows the mapper now produces: the band's settlement gate and
/// diff-stat aggregation stay regression-covered after the data-layer switch.
@Suite struct TurnChangesSummaryTests {
    private func item(_ id: String,
                      _ type: String = "tool",
                      status: String = "done",
                      order: Int,
                      turn: String? = nil,
                      content: [String: Any]) throws -> V2TimelineItem {
        try TestFixtures.item(id, type: type, status: status, order: order, turn: turn, content: content)
    }

    @Test func settledTurnSumsCountsAndSkipsWriteUpdates() throws {
        let items = [
            try item("start", "turn.start", order: 1, turn: "t1",
                     content: ["kind": "turn_start"]),
            try item("edit", order: 2, turn: "t1",
                     content: ["kind": "file_change", "path": "/a.swift",
                               "lineStat": ["addedLineCount": 3, "removedLineCount": 1]]),
            try item("write", order: 3, turn: "t1",
                     content: ["kind": "file_change", "path": "/b.swift",
                               "lineStat": ["skipped": true],
                               "changes": [["path": "/b.swift", "action": "update"]]]),
            try item("end", "turn.end", order: 4, turn: "t1",
                     content: ["kind": "turn_end"]),
        ]
        let stat = TurnChangesSummary.stat(in: items, latestTurnId: "t1", isSettled: true)
        #expect(stat == TurnDiffStat(added: 3, removed: 1, fileCount: 2, uncountedFiles: 0,
                                    turnId: "t1"))
    }

    @Test func aRunningTurnPartiallyCountedIsNotShown() throws {
        let items = [
            try item("edit", order: 1, turn: "t1",
                     content: ["kind": "file_change", "path": "/a.swift",
                               "lineStat": ["addedLineCount": 3, "removedLineCount": 1]]),
        ]
        #expect(TurnChangesSummary.stat(in: items, latestTurnId: nil, isSettled: false) == nil)
        #expect(TurnChangesSummary.stat(in: items, latestTurnId: nil, isSettled: true)
                == TurnDiffStat(added: 3, removed: 1, fileCount: 1, uncountedFiles: 0,
                               turnId: "t1"))
    }

    @Test func aDeclaredTurnEndNeedsNoRuntimeState() {
        #expect(TurnSummaryGate.isDeclaredEnded(
            latestTurnId: "t1", newestTurnId: "t1",
            isRunning: false, hasNewerItems: false))
        #expect(!TurnSummaryGate.isDeclaredEnded(
            latestTurnId: "t1", newestTurnId: "t2",
            isRunning: false, hasNewerItems: false))
        #expect(!TurnSummaryGate.isDeclaredEnded(
            latestTurnId: "t1", newestTurnId: "t1",
            isRunning: true, hasNewerItems: false))
        #expect(!TurnSummaryGate.isDeclaredEnded(
            latestTurnId: "t1", newestTurnId: "t1",
            isRunning: false, hasNewerItems: true))
        #expect(!TurnSummaryGate.isDeclaredEnded(
            latestTurnId: nil, newestTurnId: "t1",
            isRunning: false, hasNewerItems: false))
    }

    @Test func aSendHoldsTheBandUntilTheTurnRuns() {
        let idle = TurnSummaryGate.isHeldBySend(submitting: false, awaitingReply: false)
        let sending = TurnSummaryGate.isHeldBySend(submitting: true, awaitingReply: true)
        let acceptedNoEcho = TurnSummaryGate.isHeldBySend(submitting: true, awaitingReply: false)
        let echoedNotRunning = TurnSummaryGate.isHeldBySend(submitting: false, awaitingReply: true)
        #expect(!idle)
        #expect(sending)
        #expect(acceptedNoEcho)
        #expect(echoedNotRunning)
    }

    @Test func settlementGateRequiresATerminalTurnAndNoRuntimeInFlight() {
        #expect(!TurnSummaryGate.isSettled(isRunning: true, hasNewerItems: false,
                                           stateExists: true, latestTurnStatus: .completed))
        #expect(!TurnSummaryGate.isSettled(isRunning: false, hasNewerItems: true,
                                           stateExists: true, latestTurnStatus: .completed))
        #expect(!TurnSummaryGate.isSettled(isRunning: false, hasNewerItems: false,
                                           stateExists: false, latestTurnStatus: .completed))
        // No ended turn yet, or the newest turn still running: not settled.
        #expect(!TurnSummaryGate.isSettled(isRunning: false, hasNewerItems: false,
                                           stateExists: true, latestTurnStatus: nil))
        #expect(!TurnSummaryGate.isSettled(isRunning: false, hasNewerItems: false,
                                           stateExists: true, latestTurnStatus: .running))
        // Every terminal status settles the band; the cue distinguishes them.
        #expect(TurnSummaryGate.isSettled(isRunning: false, hasNewerItems: false,
                                          stateExists: true, latestTurnStatus: .completed))
        #expect(TurnSummaryGate.isSettled(isRunning: false, hasNewerItems: false,
                                          stateExists: true, latestTurnStatus: .interrupted))
        #expect(TurnSummaryGate.isSettled(isRunning: false, hasNewerItems: false,
                                          stateExists: true, latestTurnStatus: .error))
    }

    @Test func aNewerTurnWithNoFileChangesHides() throws {
        let items = [
            try item("old-edit", order: 1, turn: "t1",
                     content: ["kind": "file_change", "path": "/a.swift",
                               "lineStat": ["addedLineCount": 2, "removedLineCount": 0]]),
            try item("new-message", "message", order: 2, turn: "t2",
                     content: ["text": "new turn"]),
        ]
        #expect(TurnChangesSummary.stat(in: items, latestTurnId: "t1", isSettled: true) == nil)
    }

    @Test func uncountedFilesMakeTheTurnIncomplete() throws {
        let items = [
            try item("start", "turn.start", order: 1, turn: "t1",
                     content: ["kind": "turn_start"]),
            try item("edit", order: 2, turn: "t1",
                     content: ["kind": "file_change", "path": "/a.swift",
                               "lineStat": ["addedLineCount": 2, "removedLineCount": 0]]),
            try item("unknown", order: 3, turn: "t1",
                     content: ["kind": "file_change", "path": "/b.swift",
                               "lineStat": ["uncounted": true]]),
            try item("end", "turn.end", order: 4, turn: "t1",
                     content: ["kind": "turn_end"]),
        ]
        let stat = TurnChangesSummary.stat(in: items, latestTurnId: "t1", isSettled: true)
        #expect(stat?.isComplete == false)
        #expect(stat?.uncountedFiles == 1)
        #expect(stat?.added == 2)
    }

    @Test func aConnectorWithoutLineStatShowsNoBand() throws {
        let items = [
            try item("start", "turn.start", order: 1, turn: "t1",
                     content: ["kind": "turn_start"]),
            try item("edit", order: 2, turn: "t1",
                     content: ["kind": "file_change", "path": "/a.swift",
                               "changes": [["path": "/a.swift", "action": "update"]]]),
            try item("end", "turn.end", order: 4, turn: "t1",
                     content: ["kind": "turn_end"]),
        ]
        #expect(TurnChangesSummary.stat(in: items, latestTurnId: "t1", isSettled: true) == nil)
    }

    @Test func rowsWithoutTurnIdsShowNoBand() throws {
        let items = [
            try item("edit", order: 1,
                     content: ["kind": "file_change", "path": "/a.swift",
                               "lineStat": ["addedLineCount": 2, "removedLineCount": 1]]),
        ]
        #expect(TurnChangesSummary.stat(in: items, latestTurnId: nil, isSettled: true) == nil)
    }

    @Test func theNewestTurnWinsOverStaleSessionMetadata() throws {
        let items = [
            try item("old-edit", order: 1, turn: "t1",
                     content: ["kind": "file_change", "path": "/old.swift",
                               "lineStat": ["addedLineCount": 99, "removedLineCount": 0]]),
            try item("new-edit", order: 2, turn: "t2",
                     content: ["kind": "file_change", "path": "/a.swift",
                               "lineStat": ["addedLineCount": 2, "removedLineCount": 1]]),
        ]
        let stat = TurnChangesSummary.stat(in: items, latestTurnId: "t1", isSettled: true)
        #expect(stat == TurnDiffStat(added: 2, removed: 1, fileCount: 1, uncountedFiles: 0,
                                    turnId: "t2"))
        #expect(stat?.turnId == "t2")
    }

    /// The client has no fallback that invents a turn id: a row whose source
    /// lacks `turnId` is not folded into `latestTurnId`'s bucket.
    @Test func aRowWithoutTurnIdNeverJoinsTheLatestTurn() throws {
        let row = try item("edit", order: 1,
                           content: ["kind": "file_change", "path": "/a.swift",
                                     "lineStat": ["addedLineCount": 2, "removedLineCount": 0]])
        #expect(TurnChangesSummary.stat(in: [row], latestTurnId: "t1", isSettled: true) == nil)
    }
}
