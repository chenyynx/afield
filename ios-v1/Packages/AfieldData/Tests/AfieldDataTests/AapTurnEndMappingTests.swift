import Foundation
import Testing
@testable import AfieldData

/// Turn-end facts the client derives from the AAP snapshot: the last ENDED
/// turn's id/status (never a running turn), and the durable stop marker an
/// interrupted turn carries on its last main row.
@Suite struct AapTurnEndMappingTests {
    private let mapper = AapSnapshotMapper()

    private func snapshotJSON(status: String = "idle", turns: String = "[]") -> String {
        """
        {
          "session": {
            "id": "test:session",
            "agent": {"id": "claude", "title": "Claude Code", "version": "1.0.0"},
            "title": "Test session",
            "cwd": "/tmp/work",
            "status": "\(status)",
            "created_at": "2026-12-15T00:00:00.000Z",
            "updated_at": "2026-12-15T00:00:10.000Z",
            "capabilities": {},
            "selections": [],
            "commands": [],
            "actions": [],
            "ext": {}
          },
          "load": {"state": "ready"},
          "epoch": "ep_test",
          "turns": \(turns),
          "has_more": false,
          "queued": [],
          "interactions": [],
          "slots": []
        }
        """
    }

    private func map(status: String = "idle", turns: String) throws -> V2SessionSnapshot {
        let source = try AapFixtures.decodeJSON(AapSnapshot.self, from: snapshotJSON(status: status, turns: turns))
        return mapper.map(snapshot: source, context: AapFixtures.context)
    }

    private func turn(_ id: String, seq: Int, status: String, items: String) -> String {
        let ended = status == "running" ? "" : ",\"ended_at\": \"2026-12-15T00:00:0\(seq).500Z\""
        return """
        {
          "id": "\(id)",
          "seq": \(seq),
          "status": "\(status)",
          "started_at": "2026-12-15T00:00:0\(seq).000Z"\(ended),
          "items": \(items)
        }
        """
    }

    private func messageItem(_ id: String, seq: Int, text: String) -> String {
        """
        {"id": "\(id)", "seq": \(seq), "type": "message", "parts": [{"type": "text", "text": "\(text)"}]}
        """
    }

    @Test func latestTurnIdAndStatusNameTheLastEndedTurnNotTheRunningOne() throws {
        let turns = """
        [\(turn("turn-1", seq: 1, status: "completed", items: "[\(messageItem("m1", seq: 0, text: "done"))]")),
         \(turn("turn-2", seq: 2, status: "running", items: "[\(messageItem("m2", seq: 0, text: "working"))]"))]
        """
        let snapshot = try map(status: "running", turns: turns)
        #expect(snapshot.session.status == .running)
        #expect(snapshot.session.latestTurnId == "turn-1")
        #expect(snapshot.session.latestTurnStatus == .completed)
        #expect(snapshot.session.latestTurnEndSeq == 1_000_000)
    }

    @Test func anInterruptedTurnIsTheEndedTurnAndCarriesTheTerminalStatus() throws {
        let turns = """
        [\(turn("turn-1", seq: 1, status: "interrupted", items: "[\(messageItem("m1", seq: 0, text: "partial"))]"))]
        """
        let snapshot = try map(status: "idle", turns: turns)
        #expect(snapshot.session.latestTurnId == "turn-1")
        #expect(snapshot.session.latestTurnStatus == .interrupted)
        #expect(snapshot.state?.status == .idle)
    }

    @Test func anErrorTurnIsTheEndedTurnAndReadsAsTheErrorState() throws {
        let turns = """
        [\(turn("turn-1", seq: 1, status: "error", items: "[\(messageItem("m1", seq: 0, text: "failed"))]"))]
        """
        let snapshot = try map(status: "idle", turns: turns)
        #expect(snapshot.session.latestTurnId == "turn-1")
        #expect(snapshot.session.latestTurnStatus == .error)
        #expect(snapshot.state?.status == .error)
    }

    @Test func aCodexFailedTurnIsTheEndedTurnAndReadsAsTheErrorState() throws {
        // Non-Claude fixture: the snapshot is what the real Codex adapter emits
        // for a completed turn followed by a failed one (turn.status "error",
        // its running command settled "failed").
        let snapshot = try AapFixtures.snapshot("snapshot_turn_end_codex_error.json")
        let mapped = mapper.map(snapshot: snapshot, context: AapFixtures.context)
        #expect(mapped.session.runtime == "codex")
        #expect(mapped.session.latestTurnId == "turn-2")
        #expect(mapped.session.latestTurnStatus == .error)
        #expect(mapped.state?.status == .error)
        #expect(mapped.session.latestTurnEndSeq == 2_000_002)
        let byID = Dictionary(uniqueKeysWithValues: mapped.timeline.items.map { ($0.id, $0) })
        #expect(byID["cmd-1"]?.status == .failed)
        #expect(byID["msg-1"]?.raw["content"]?["turnInterrupted"] == nil)
        #expect(byID["msg-2"]?.raw["content"]?["turnInterrupted"] == nil)
    }

    @Test func aCodexInterruptedTurnIsTheEndedTurnAndMarksItsLastMainRow() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_turn_end_codex_interrupted.json")
        let mapped = mapper.map(snapshot: snapshot, context: AapFixtures.context)
        #expect(mapped.session.runtime == "codex")
        #expect(mapped.session.latestTurnId == "turn-2")
        #expect(mapped.session.latestTurnStatus == .interrupted)
        #expect(mapped.state?.status == .idle)
        let byID = Dictionary(uniqueKeysWithValues: mapped.timeline.items.map { ($0.id, $0) })
        // The interrupted turn marks exactly its last main row, across adapters.
        #expect(byID["msg-2"]?.raw["content"]?["turnInterrupted"]?.boolValue == true)
        #expect(byID["cmd-1"]?.raw["content"]?["turnInterrupted"] == nil)
        #expect(byID["msg-1"]?.raw["content"]?["turnInterrupted"] == nil)
    }

    @Test func aSessionWithNoEndedTurnHasNoLatestTurn() throws {
        let turns = """
        [\(turn("turn-1", seq: 1, status: "running", items: "[]"))]
        """
        let snapshot = try map(status: "running", turns: turns)
        #expect(snapshot.session.latestTurnId == nil)
        #expect(snapshot.session.latestTurnStatus == nil)
        #expect(snapshot.session.latestTurnEndSeq == 0)

        let empty = try map(turns: "[]")
        #expect(empty.session.latestTurnId == nil)
        #expect(empty.session.latestTurnStatus == nil)
    }

    @Test func anInterruptedTurnMarksOnlyItsLastMainRow() throws {
        let turns = """
        [\(turn("turn-1", seq: 1, status: "completed", items: "[\(messageItem("done", seq: 0, text: "ok"))]")),
         \(turn("turn-2", seq: 2, status: "interrupted", items: "[\(messageItem("first", seq: 0, text: "a")), \(messageItem("last", seq: 1, text: "b"))]"))]
        """
        let snapshot = try map(status: "idle", turns: turns)
        let byID = Dictionary(uniqueKeysWithValues: snapshot.timeline.items.map { ($0.id, $0) })
        // A completed turn never carries the marker.
        #expect(byID["done"]?.raw["content"]?["turnInterrupted"] == nil)
        // The interrupted turn marks exactly its last row; earlier rows stay clean.
        #expect(byID["first"]?.raw["content"]?["turnInterrupted"] == nil)
        #expect(byID["last"]?.raw["content"]?["turnInterrupted"]?.boolValue == true)
        // The content hash moves with the marked content so row caches see the change.
        let unmarked = try map(turns: """
        [\(turn("turn-2", seq: 2, status: "completed", items: "[\(messageItem("last", seq: 0, text: "b"))]"))]
        """)
        let plain = try #require(unmarked.timeline.items.first)
        #expect(byID["last"]?.contentHash != plain.contentHash)
        // Rebuilding the same snapshot is stable.
        let again = try map(status: "idle", turns: turns)
        #expect(again.timeline.items.first { $0.id == "last" }?.raw == byID["last"]?.raw)
    }
}
