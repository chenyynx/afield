import Foundation
import Testing
@testable import AfieldData

/// Mapping coverage for the shapes the Claude adapter M2 batch introduced
/// (protocol `01e03e2`): question answers on the tool item, un-nested
/// subagent slots with real outcomes, per-task stop affordance, ordering
/// keys, interrupted turns and tri-state line statistics.
@Suite struct AapAdapterBatchMappingTests {
    private let mapper = AapSnapshotMapper()

    private func snapshotJSON(
        status: String = "idle",
        turns: String = "[]",
        slots: String = "[]",
        ext: String = "{}"
    ) -> String {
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
            "ext": \(ext)
          },
          "load": {"state": "ready"},
          "epoch": "ep_test",
          "turns": \(turns),
          "has_more": false,
          "queued": [],
          "interactions": [],
          "slots": \(slots)
        }
        """
    }

    private func map(
        status: String = "idle",
        turns: String = "[]",
        slots: String = "[]",
        ext: String = "{}"
    ) throws -> V2SessionSnapshot {
        let source = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(status: status, turns: turns, slots: slots, ext: ext)
        )
        return mapper.map(snapshot: source, context: AapFixtures.context)
    }

    private static let dispatchTurn = """
    [{
      "id": "turn-1",
      "seq": 1,
      "status": "completed",
      "started_at": "2026-12-15T00:00:00.000Z",
      "ended_at": "2026-12-15T00:00:05.000Z",
      "items": [{
        "id": "call-1",
        "seq": 0,
        "type": "tool",
        "title": "Agent",
        "kind": "other",
        "status": "completed",
        "input": {"description": "Explore code", "prompt": "find x"},
        "ext": {"claude/tool": "Agent"}
      }]
    }]
    """

    @Test func questionAnswersStayOnTheToolOutput() throws {
        let turns = """
        [{
          "id": "turn-1",
          "seq": 1,
          "status": "completed",
          "started_at": "2026-12-15T00:00:00.000Z",
          "items": [{
            "id": "q-tool",
            "seq": 0,
            "type": "tool",
            "title": "AskUserQuestion",
            "kind": "other",
            "status": "completed",
            "input": {"questions": [{"question": "Which one?", "options": ["A", "B"]}]},
            "output": {
              "questions": [{"question": "Which one?", "header": "Pick", "options": ["A", "B"]}],
              "answers": {"Which one?": "A"},
              "text": "ok"
            },
            "ext": {"claude/tool": "AskUserQuestion"}
          }]
        }]
        """
        let snapshot = try map(turns: turns)
        let item = try #require(snapshot.timeline.items.first)
        let output = try #require(item.raw["content"]?["output"]?.objectValue)
        #expect(output["answers"]?.objectValue?["Which one?"]?.stringValue == "A")
        #expect(output["questions"]?.arrayValue?.count == 1)
        #expect(output["questions"]?.arrayValue?.first?["question"]?.stringValue == "Which one?")
        #expect(item.status == .done)
    }

    @Test func declinedQuestionKeepsItsRecordWithoutAnswers() throws {
        let turns = """
        [{
          "id": "turn-1",
          "seq": 1,
          "status": "completed",
          "started_at": "2026-12-15T00:00:00.000Z",
          "items": [{
            "id": "q-tool",
            "seq": 0,
            "type": "tool",
            "title": "AskUserQuestion",
            "kind": "other",
            "status": "completed",
            "output": {
              "questions": [{"question": "Which one?"}],
              "declined": true,
              "text": "The user chose not to answer these questions."
            },
            "ext": {"claude/tool": "AskUserQuestion"}
          }]
        }]
        """
        let snapshot = try map(turns: turns)
        let item = try #require(snapshot.timeline.items.first)
        let output = try #require(item.raw["content"]?["output"]?.objectValue)
        #expect(output["declined"]?.boolValue == true)
        #expect(output["answers"] == nil)
        #expect(output["questions"]?.arrayValue?.count == 1)
    }

    @Test func topLevelSubagentLinksItsDispatchCallWithoutNesting() throws {
        let slots = """
        [{
          "id": "sub_call-1",
          "kind": "timeline",
          "role": "subagent",
          "title": "Explore code",
          "status": "running",
          "parent_turn_id": "turn-1",
          "updated_at": "2026-12-15T00:00:02.000Z",
          "ext": {
            "claude/dispatch_item_id": "call-1",
            "claude/subagent_type": "Explore",
            "claude/agent_id": "agent-9"
          }
        }]
        """
        let snapshot = try map(status: "running", turns: Self.dispatchTurn, slots: slots)
        // The dispatch call row is the slot's card: same row id, same
        // position, status and slot identity from the slot (upstream v3's
        // subagent part replaces the generic tool row).
        #expect(snapshot.timeline.items.count == 1)
        let row = try #require(snapshot.timeline.items.first)
        #expect(row.id == "call-1")
        #expect(row.orderSeq == 1_000_000)
        #expect(row.status == .running)
        #expect(row.raw["content"]?["kind"] == .string("agent_call"))
        #expect(row.raw["content"]?["slotId"]?.stringValue == "sub_call-1")
        #expect(row.raw["content"]?["action"]?.stringValue == "invoke")
        #expect(row.raw["content"]?["prompt"]?.stringValue == "find x")
        #expect(row.raw["content"]?["parentItemId"] == nil)
        #expect(row.raw["content"]?["dispatchItemId"]?.stringValue == "call-1")
        let card = try #require(snapshot.activeAgents.first)
        // The sidecar copy shares the row identity, so the capsule counts one.
        #expect(card.id == "call-1")
        #expect(card.orderSeq == 1_000_000)
        #expect(card.raw == row.raw)
    }

    @Test func wireParentItemIDLinksTheDispatchCallAndIsNotAParent() throws {
        // ACP / Antigravity slots state the dispatch tool call as the wire
        // `parent_item_id`; upstream v3 attaches such a slot to the tool item
        // with that id (`web-v3/lib/aap/timeline-adapter.ts:439`). It is the
        // same link Claude spells `claude/dispatch_item_id`, never a nesting
        // parent (a parent id that is an item id would orphan the card).
        let slots = """
        [
          {
            "id": "sub_running",
            "kind": "timeline",
            "role": "subagent",
            "title": "Running",
            "status": "running",
            "parent_turn_id": "turn-1",
            "parent_item_id": "call-1",
            "updated_at": "2026-12-15T00:00:02.000Z"
          },
          {
            "id": "sub_done",
            "kind": "timeline",
            "role": "subagent",
            "title": "Done",
            "status": "completed",
            "summary": "finished",
            "parent_turn_id": "turn-1",
            "parent_item_id": "call-1",
            "updated_at": "2026-12-15T00:00:03.000Z"
          }
        ]
        """
        let snapshot = try map(status: "running", turns: Self.dispatchTurn, slots: slots)
        let card = try #require(snapshot.activeAgents.first { $0.id == "call-1" })
        #expect(card.raw["content"]?["slotId"]?.stringValue == "sub_running")
        #expect(card.raw["content"]?["parentItemId"] == nil)
        #expect(card.raw["content"]?["parentSlotId"] == nil)
        #expect(card.raw["content"]?["dispatchItemId"]?.stringValue == "call-1")
        #expect(card.orderSeq == 1_000_000)
        let settled = try #require(snapshot.timeline.items.first { $0.id == "sub_done" })
        #expect(settled.raw["content"]?["parentItemId"] == nil)
        #expect(settled.raw["content"]?["parentSlotId"] == nil)
        #expect(settled.raw["content"]?["dispatchItemId"]?.stringValue == "call-1")
        #expect(settled.raw["content"]?["summary"]?.stringValue == "finished")
        // Only the first slot on one call takes the call's row; the other
        // keeps the turn-band fallback next to the call.
        #expect(settled.orderSeq == 1_900_000)
    }

    @Test func runningNestedSubagentIsAChildRowOfItsParentCard() throws {
        let slots = """
        [
          {
            "id": "sub_parent",
            "kind": "timeline",
            "role": "subagent",
            "title": "Parent",
            "status": "running",
            "parent_turn_id": "turn-1",
            "updated_at": "2026-12-15T00:00:02.000Z",
            "ext": {"claude/dispatch_item_id": "call-1"}
          },
          {
            "id": "sub_child",
            "kind": "timeline",
            "role": "subagent",
            "title": "Child",
            "status": "running",
            "updated_at": "2026-12-15T00:00:03.000Z",
            "ext": {
              "claude/dispatch_item_id": "call-nested",
              "claude/parent_slot_id": "sub_parent"
            }
          }
        ]
        """
        let snapshot = try map(status: "running", turns: Self.dispatchTurn, slots: slots)
        // Only the top-level parent is a live card; the nested one is not a
        // top-level card of its own.
        #expect(snapshot.activeAgents.map(\.id) == ["call-1"])
        let parent = try #require(snapshot.activeAgents.first)
        #expect(parent.raw["content"]?["slotId"]?.stringValue == "sub_parent")
        #expect(parent.raw["content"]?["parentItemId"] == nil)
        // The running nested slot rides the window as a child row of the
        // parent card: its row id is the nested dispatch tool call the parent
        // panel's on-demand page draws for that call.
        let child = try #require(snapshot.timeline.items.first { $0.id == "call-nested" })
        #expect(child.status == .running)
        #expect(child.raw["content"]?["parentItemId"]?.stringValue == "call-1")
        #expect(child.raw["content"]?["parentSlotId"]?.stringValue == "sub_parent")
        #expect(child.raw["content"]?["dispatchItemId"]?.stringValue == "call-nested")
        #expect(child.raw["content"]?["slotId"]?.stringValue == "sub_child")
        #expect(child.raw["content"]?["agents"]?["sub_child"]?["taskId"]?.stringValue == "sub_child")
        #expect(child.orderSeq == 1_900_000)
    }

    @Test func settledNestedSubagentIsAChildRowOfItsParentCard() throws {
        let slots = """
        [
          {
            "id": "sub_parent",
            "kind": "timeline",
            "role": "subagent",
            "title": "Parent",
            "status": "running",
            "parent_turn_id": "turn-1",
            "updated_at": "2026-12-15T00:00:02.000Z",
            "ext": {"claude/dispatch_item_id": "call-1"}
          },
          {
            "id": "sub_child",
            "kind": "timeline",
            "role": "subagent",
            "title": "Child",
            "status": "completed",
            "summary": "nested done",
            "updated_at": "2026-12-15T00:00:03.000Z",
            "ext": {
              "claude/dispatch_item_id": "call-nested",
              "claude/parent_slot_id": "sub_parent"
            }
          }
        ]
        """
        let snapshot = try map(status: "running", turns: Self.dispatchTurn, slots: slots)
        #expect(snapshot.activeAgents.map(\.id) == ["call-1"])
        let child = try #require(snapshot.timeline.items.first { $0.id == "call-nested" })
        #expect(child.status == .done)
        #expect(child.raw["content"]?["parentItemId"]?.stringValue == "call-1")
        #expect(child.raw["content"]?["parentSlotId"]?.stringValue == "sub_parent")
        #expect(child.raw["content"]?["summary"]?.stringValue == "nested done")
        // The nested slot has no parent turn of its own: its band comes from
        // the top-level card it hangs under.
        #expect(child.orderSeq == 1_900_000)
        #expect(child.raw["content"]?["agents"] == nil)
    }

    @Test func nestedSubagentHangsUnderAFallbackParentCardRow() throws {
        // The parent's dispatch call is not loaded, so the parent card is the
        // slot-id fallback row; the nested child names that row.
        let slots = """
        [
          {
            "id": "sub_parent",
            "kind": "timeline",
            "role": "subagent",
            "title": "Parent",
            "status": "running",
            "parent_turn_id": "turn-1",
            "updated_at": "2026-12-15T00:00:02.000Z",
            "ext": {"claude/dispatch_item_id": "call-1"}
          },
          {
            "id": "sub_child",
            "kind": "timeline",
            "role": "subagent",
            "title": "Child",
            "status": "running",
            "updated_at": "2026-12-15T00:00:03.000Z",
            "ext": {
              "claude/dispatch_item_id": "call-nested",
              "claude/parent_slot_id": "sub_parent"
            }
          }
        ]
        """
        let turns = """
        [{
          "id": "turn-1",
          "seq": 1,
          "status": "running",
          "started_at": "2026-12-15T00:00:00.000Z",
          "items": [{"id": "m-1", "seq": 0, "type": "message", "parts": [{"type": "text", "text": "working"}]}]
        }]
        """
        let snapshot = try map(status: "running", turns: turns, slots: slots)
        #expect(snapshot.activeAgents.map(\.id) == ["sub_parent"])
        let child = try #require(snapshot.timeline.items.first { $0.id == "call-nested" })
        #expect(child.raw["content"]?["parentItemId"]?.stringValue == "sub_parent")
        #expect(child.orderSeq == 1_900_000)
    }

    @Test func deeperNestedSubagentFlattensOntoTheTopLevelCard() throws {
        let slots = """
        [
          {
            "id": "sub_parent",
            "kind": "timeline",
            "role": "subagent",
            "title": "Parent",
            "status": "running",
            "parent_turn_id": "turn-1",
            "updated_at": "2026-12-15T00:00:02.000Z",
            "ext": {"claude/dispatch_item_id": "call-1"}
          },
          {
            "id": "sub_child",
            "kind": "timeline",
            "role": "subagent",
            "title": "Child",
            "status": "running",
            "updated_at": "2026-12-15T00:00:03.000Z",
            "ext": {
              "claude/dispatch_item_id": "call-nested",
              "claude/parent_slot_id": "sub_parent"
            }
          },
          {
            "id": "sub_grandchild",
            "kind": "timeline",
            "role": "subagent",
            "title": "Grandchild",
            "status": "completed",
            "summary": "deep done",
            "updated_at": "2026-12-15T00:00:04.000Z",
            "ext": {
              "claude/dispatch_item_id": "call-deep",
              "claude/parent_slot_id": "sub_child"
            }
          }
        ]
        """
        let snapshot = try map(status: "running", turns: Self.dispatchTurn, slots: slots)
        #expect(snapshot.activeAgents.map(\.id) == ["call-1"])
        let child = try #require(snapshot.timeline.items.first { $0.id == "call-nested" })
        #expect(child.raw["content"]?["parentItemId"]?.stringValue == "call-1")
        // v1 renders one layer: the grandchild hangs under the top-level card
        // too, and keeps its immediate parent slot link for reference.
        let grandchild = try #require(snapshot.timeline.items.first { $0.id == "call-deep" })
        #expect(grandchild.status == .done)
        #expect(grandchild.raw["content"]?["parentItemId"]?.stringValue == "call-1")
        #expect(grandchild.raw["content"]?["parentSlotId"]?.stringValue == "sub_child")
        #expect(grandchild.orderSeq == 1_900_001)
    }

    @Test func settledRowWaitsForItsTurnToLoad() throws {
        let slot = """
        {
          "id": "sub_done",
          "kind": "timeline",
          "role": "subagent",
          "title": "Done",
          "status": "completed",
          "updated_at": "2026-12-15T00:00:04.000Z",
          "ext": {"claude/dispatch_item_id": "call-1"}
        }
        """
        // The dispatch call's turn is not loaded: the row has no place in this
        // window, and parking it after the newest messages would put a finished
        // subagent below the latest reply.
        #expect(try map(turns: "[]", slots: "[\(slot)]").timeline.items.isEmpty)
        // Once the turn is in the window the card replaces its dispatch call
        // at the call's position.
        let loaded = try map(turns: Self.dispatchTurn, slots: "[\(slot)]")
        let placed = try #require(loaded.timeline.items.first { $0.id == "call-1" })
        #expect(placed.status == .done)
        #expect(placed.raw["content"]?["kind"] == .string("agent_call"))
        #expect(placed.raw["content"]?["slotId"]?.stringValue == "sub_done")
        #expect(placed.orderSeq == 1_000_000)
        #expect(loaded.timeline.nextSeq == 1_000_001)
    }

    @Test func runningSlotCarriesTheLiveTaskTheStopControlReads() throws {
        let slots = """
        [{
          "id": "sub_call-1",
          "kind": "timeline",
          "role": "subagent",
          "title": "Explore code",
          "status": "running",
          "parent_turn_id": "turn-1",
          "updated_at": "2026-12-15T00:00:02.000Z",
          "ext": {
            "claude/dispatch_item_id": "call-1",
            "claude/subagent_type": "Explore",
            "claude/agent_id": "agent-9"
          }
        }]
        """
        let snapshot = try map(status: "running", turns: Self.dispatchTurn, slots: slots)
        let card = try #require(snapshot.activeAgents.first)
        let entry = try #require(card.raw["content"]?["agents"]?["sub_call-1"]?.objectValue)
        // The task id is the slot id: that is what `interrupt(slotID:)` takes.
        #expect(entry["taskId"]?.stringValue == "sub_call-1")
        #expect(entry["status"]?.stringValue == "running")
        #expect(entry["subagentType"]?.stringValue == "Explore")
    }

    @Test func finishedSubagentsBecomeSettledTimelineRows() throws {
        let slots = """
        [
          {
            "id": "sub_done",
            "kind": "timeline",
            "role": "subagent",
            "title": "Done",
            "status": "completed",
            "summary": "All done",
            "parent_turn_id": "turn-1",
            "updated_at": "2026-12-15T00:00:04.000Z",
            "ext": {"claude/dispatch_item_id": "call-1"}
          },
          {
            "id": "sub_failed",
            "kind": "timeline",
            "role": "subagent",
            "title": "Failed",
            "status": "failed",
            "summary": "boom",
            "parent_turn_id": "turn-1",
            "updated_at": "2026-12-15T00:00:05.000Z"
          },
          {
            "id": "sub_cancelled",
            "kind": "timeline",
            "role": "subagent",
            "title": "Cancelled",
            "status": "cancelled",
            "parent_turn_id": "turn-1",
            "updated_at": "2026-12-15T00:00:06.000Z"
          }
        ]
        """
        let snapshot = try map(turns: Self.dispatchTurn, slots: slots)
        #expect(snapshot.activeAgents.isEmpty)
        // The slot linked to the dispatch call replaces that row; the two
        // anchorless finished slots settle in the turn's band.
        #expect(snapshot.timeline.items.count == 3)
        let done = try #require(snapshot.timeline.items.first { $0.id == "call-1" })
        let failed = try #require(snapshot.timeline.items.first { $0.id == "sub_failed" })
        let cancelled = try #require(snapshot.timeline.items.first { $0.id == "sub_cancelled" })
        #expect(done.status == .done)
        #expect(failed.status == .failed)
        #expect(cancelled.status == .interrupted)
        #expect(done.raw["content"]?["kind"] == .string("agent_call"))
        #expect(done.raw["content"]?["slotId"]?.stringValue == "sub_done")
        #expect(done.raw["content"]?["summary"]?.stringValue == "All done")
        #expect(failed.raw["content"]?["summary"]?.stringValue == "boom")
        // The linked card sits where the call was dispatched; the fallback
        // rows stay in the dispatch turn's band, after its rows.
        #expect(done.orderSeq == 1_000_000)
        #expect(failed.orderSeq == 1_900_000)
        #expect(cancelled.orderSeq == 1_900_001)
        #expect(snapshot.timeline.items.map(\.orderSeq) == [1_000_000, 1_900_000, 1_900_001])
        #expect([done, failed, cancelled].allSatisfy { $0.revision == 1 })
        // The watermark stays the real items' high sequence: fallback rows
        // carry mapper-invented sequences above the last turn's band.
        #expect(snapshot.timeline.nextSeq == 1_000_001)
    }

    /// Device report 2026-12-17: a turn dispatched subagents mid-turn and
    /// wrote its final reply afterwards, yet the settled cards collected at
    /// the bottom of the turn ("运行了 3 个智能体" below the reply). Upstream
    /// v3 turns the dispatch tool item into the slot's card at its own
    /// position; the row must sit there, take its status from the slot (the
    /// dispatch call succeeds as soon as the agent starts, even when the tool
    /// item itself reads failed), and leave no second row at the turn's end.
    @Test func settledSubagentCardReplacesItsDispatchCallInPlace() throws {
        let turns = """
        [{
          "id": "turn-1",
          "seq": 1,
          "status": "completed",
          "started_at": "2026-12-15T00:00:00.000Z",
          "ended_at": "2026-12-15T00:00:09.000Z",
          "items": [
            {"id": "th-1", "seq": 0, "type": "thinking", "text": "dispatch"},
            {
              "id": "call-1",
              "seq": 1,
              "type": "tool",
              "title": "Explore: Audit push notification chain",
              "kind": "other",
              "status": "failed",
              "input": {"description": "Audit push notification chain", "prompt": "check push", "subagent_type": "Explore"},
              "ext": {"claude/tool": "Agent"}
            },
            {"id": "m-1", "seq": 2, "type": "message", "parts": [{"type": "text", "text": "final reply"}]}
          ]
        }]
        """
        let slots = """
        [{
          "id": "sub_call-1",
          "kind": "timeline",
          "role": "subagent",
          "title": "Audit push notification chain",
          "status": "completed",
          "summary": "found gaps",
          "parent_turn_id": "turn-1",
          "updated_at": "2026-12-15T00:00:08.000Z",
          "ext": {
            "claude/dispatch_item_id": "call-1",
            "claude/subagent_type": "Explore",
            "claude/agent_id": "agent-9"
          }
        }]
        """
        let snapshot = try map(turns: turns, slots: slots)
        #expect(snapshot.timeline.items.map(\.id) == ["th-1", "call-1", "m-1"])
        #expect(snapshot.timeline.items.map(\.orderSeq) == [1_000_000, 1_000_001, 1_000_002])
        let card = try #require(snapshot.timeline.items.first { $0.id == "call-1" })
        // Slot status wins over the dispatch tool item's own status.
        #expect(card.status == .done)
        #expect(card.raw["content"]?["kind"] == .string("agent_call"))
        #expect(card.raw["content"]?["slotId"]?.stringValue == "sub_call-1")
        #expect(card.raw["content"]?["description"]?.stringValue == "Audit push notification chain")
        #expect(card.raw["content"]?["summary"]?.stringValue == "found gaps")
        #expect(card.raw["content"]?["agentType"]?.stringValue == "Explore")
        #expect(card.raw["content"]?["prompt"]?.stringValue == "check push")
        // No settled fallback row at the end of the turn.
        #expect(!snapshot.timeline.items.contains { $0.id == "sub_call-1" })
        #expect(!snapshot.timeline.items.contains { $0.orderSeq >= 1_900_000 })
        // The panel resolves the card row id back to the slot id get_slot takes.
        let slotsValue = try AapFixtures.decodeJSON([AapSlotSummary].self, from: slots)
        let turnsValue = try AapFixtures.decodeJSON([AapTurn].self, from: turns)
        #expect(AapSnapshotMapper.slotID(forCardRowID: "call-1", slots: slotsValue, turns: turnsValue) == "sub_call-1")
        #expect(AapSnapshotMapper.slotID(forCardRowID: "sub_call-1", slots: slotsValue, turns: turnsValue) == "sub_call-1")
    }

    @Test func lineStatisticsCarryTheTriStateVerdict() throws {
        let turns = """
        [{
          "id": "turn-1",
          "seq": 1,
          "status": "completed",
          "started_at": "2026-12-15T00:00:00.000Z",
          "items": [
            {
              "id": "edit-counted",
              "seq": 0,
              "type": "tool",
              "title": "Edit",
              "kind": "edit",
              "status": "completed",
              "ext": {"claude/tool": "Edit", "afield/line_stat": {"kind": "counted", "added": 3, "removed": 1}}
            },
            {
              "id": "write-update",
              "seq": 1,
              "type": "tool",
              "title": "Write",
              "kind": "write",
              "status": "completed",
              "ext": {"claude/tool": "Write", "afield/line_stat": {"kind": "skipped", "reason": "write_update"}}
            },
            {
              "id": "write-unknown",
              "seq": 2,
              "type": "tool",
              "title": "Write",
              "kind": "write",
              "status": "completed",
              "ext": {"claude/tool": "Write", "afield/line_stat": {"kind": "uncounted", "reason": "unknown_write_kind"}}
            },
            {
              "id": "edit-malformed",
              "seq": 3,
              "type": "tool",
              "title": "Edit",
              "kind": "edit",
              "status": "completed",
              "ext": {"claude/tool": "Edit", "afield/line_stat": {"kind": "counted", "added": 4}}
            }
          ]
        }]
        """
        let snapshot = try map(turns: turns)
        let counted = try #require(snapshot.timeline.items.first { $0.id == "edit-counted" })
        #expect(counted.raw["content"]?["lineStat"]?["addedLineCount"]?.intValue == 3)
        #expect(counted.raw["content"]?["lineStat"]?["removedLineCount"]?.intValue == 1)
        // A state without numbers must reach the reader as the verdict it
        // knows: a missing `lineStat` makes the Code page prefix-count the
        // row's pseudo diff and show a guessed number.
        let skipped = try #require(snapshot.timeline.items.first { $0.id == "write-update" })
        #expect(skipped.raw["content"]?["lineStat"]?.objectValue?["skipped"]?.boolValue == true)
        #expect(skipped.raw["content"]?["lineStat"]?.objectValue?["addedLineCount"] == nil)
        #expect(skipped.raw["content"]?["lineStatState"]?["kind"]?.stringValue == "skipped")
        #expect(skipped.raw["content"]?["lineStatState"]?["reason"]?.stringValue == "write_update")
        for id in ["write-unknown", "edit-malformed"] {
            let item = try #require(snapshot.timeline.items.first { $0.id == id })
            #expect(item.raw["content"]?["lineStat"]?.objectValue?["uncounted"]?.boolValue == true)
            #expect(item.raw["content"]?["lineStat"]?.objectValue?["addedLineCount"] == nil)
            #expect(item.raw["content"]?["lineStatState"]?.objectValue != nil)
        }
    }

    @Test func orderingKeysArePromotedIntoSource() throws {
        let turns = """
        [{
          "id": "turn-1",
          "seq": 1,
          "status": "completed",
          "started_at": "2026-12-15T00:00:00.000Z",
          "items": [
            {
              "id": "m_msg_1_1",
              "seq": 0,
              "type": "message",
              "parts": [{"type": "text", "text": "second block"}],
              "ext": {
                "afield/native_message_id": "msg_1",
                "afield/content_block_index": 1,
                "afield/content_block_index_source": "message"
              }
            },
            {
              "id": "th_msg_1_0",
              "seq": 1,
              "type": "thinking",
              "text": "first block",
              "ext": {"afield/native_message_id": "msg_1"}
            },
            {
              "id": "plain_1",
              "seq": 2,
              "type": "message",
              "parts": [{"type": "text", "text": "no hints"}]
            }
          ]
        }]
        """
        let snapshot = try map(turns: turns)
        // Wire order stays untouched: the rows keep their AAP seq order. The
        // hints are promoted into `source` so the Code page groups one
        // assistant message's rows by `nativeMessageId` and orders its blocks
        // by `contentBlockIndex` when the declaration is complete.
        #expect(snapshot.timeline.items.map(\.id) == ["m_msg_1_1", "th_msg_1_0", "plain_1"])
        let message = try #require(snapshot.timeline.items.first)
        #expect(message.source["nativeMessageId"] == .string("msg_1"))
        #expect(message.source["contentBlockIndex"]?.intValue == 1)
        #expect(message.source["contentBlockIndexSource"] == .string("message"))
        #expect(message.source["itemId"] == .string("m_msg_1_1"))
        #expect(message.source["ext"]?["afield/native_message_id"]?.stringValue == "msg_1")
        let thinking = try #require(snapshot.timeline.items.dropFirst().first)
        #expect(thinking.source["nativeMessageId"] == .string("msg_1"))
        #expect(thinking.source["contentBlockIndex"] == nil)
        #expect(thinking.source["contentBlockIndexSource"] == nil)
        #expect(thinking.source["itemId"] == .string("th_msg_1_0"))
        let plain = try #require(snapshot.timeline.items.last)
        #expect(plain.source["nativeMessageId"] == nil)
        #expect(plain.source["contentBlockIndex"] == nil)
        #expect(plain.source["itemId"] == .string("plain_1"))
    }

    @Test func perTaskStopAffordanceBecomesTheSubagentControlCapability() throws {
        let enabled = try map(ext: "{\"afield/per_task_stop_affordance\": true}")
        let allowed = try #require(enabled.effectiveCapabilities.capability(id: "session.subagent_control"))
        #expect(allowed.supported)
        #expect(allowed.available)
        #expect(enabled.effectiveCapabilities.allows("session.subagent_control"))

        let unavailable = try map(ext: "{\"afield/per_task_stop_affordance\": false}")
        let gated = try #require(unavailable.effectiveCapabilities.capability(id: "session.subagent_control"))
        #expect(gated.supported)
        #expect(!gated.available)
        #expect(!unavailable.effectiveCapabilities.allows("session.subagent_control"))

        let undeclared = try map()
        #expect(undeclared.effectiveCapabilities.capability(id: "session.subagent_control") == nil)
    }

    @Test func interruptedTurnKeepsItsTerminalFacts() throws {
        let turns = """
        [{
          "id": "turn-1",
          "seq": 1,
          "status": "interrupted",
          "started_at": "2026-12-15T00:00:00.000Z",
          "ended_at": "2026-12-15T00:00:07.000Z",
          "ext": {"claude/interrupted": true},
          "items": [{
            "id": "m_msg_1_0",
            "seq": 0,
            "type": "message",
            "parts": [{"type": "text", "text": "partial"}]
          }]
        }]
        """
        let snapshot = try map(turns: turns)
        #expect(snapshot.session.status == .idle)
        #expect(snapshot.session.latestTurnId == "turn-1")
        #expect(snapshot.session.latestTurnStatus == .interrupted)
        #expect(snapshot.session.latestTurnEndSeq == 1_000_000)
        let item = try #require(snapshot.timeline.items.first)
        #expect(item.completedAt == "2026-12-15T00:00:07.000Z")
        // The durable stop marker the interrupted notice anchors to rides the
        // turn's last main row (the shape the v2 connector used).
        #expect(item.raw["content"]?["turnInterrupted"]?.boolValue == true)
        #expect(snapshot.state?.error == nil)
    }

    @Test func liveAdapterEmitsTheSettledRowWhenASlotFinishes() throws {
        let running = """
        {
          "id": "sub_1",
          "kind": "timeline",
          "role": "subagent",
          "title": "Explore",
          "status": "running",
          "parent_turn_id": "turn-1",
          "updated_at": "2026-12-15T00:00:02.000Z",
          "ext": {"claude/dispatch_item_id": "call-1"}
        }
        """
        var adapter = AapSessionLiveAdapter()
        _ = adapter.loadSnapshot(
            try AapFixtures.decodeJSON(AapSnapshot.self, from: snapshotJSON(status: "running", turns: Self.dispatchTurn, slots: "[\(running)]")),
            context: AapFixtures.context
        )
        let finished = """
        {
          "id": "sub_1",
          "kind": "timeline",
          "role": "subagent",
          "title": "Explore",
          "status": "completed",
          "summary": "done",
          "parent_turn_id": "turn-1",
          "updated_at": "2026-12-15T00:00:09.000Z",
          "ext": {"claude/dispatch_item_id": "call-1"}
        }
        """
        let event = try AapFixtures.decodeJSON(
            AapWatchEvent.self,
            from: "{\"type\":\"slot_summary_upsert\",\"slot\":\(finished)}"
        )
        let events = adapter.ingest(event, context: AapFixtures.context)
        let active = try #require(events.first { $0.type == "timeline.active_agents" })
        #expect(active.payload["items"]?.arrayValue?.isEmpty == true)
        // The settled state arrives on the dispatch call row itself, which
        // became the slot's card when the slot first appeared.
        let updated = try #require(events.first { $0.type == "timeline.item_updated" })
        let item = try updated.payload["item"]?.decode(as: V2TimelineItem.self)
        #expect(item?.id == "call-1")
        #expect(item?.status == .done)
        #expect(item?.raw["content"]?["slotId"]?.stringValue == "sub_1")
        #expect(item?.raw["content"]?["summary"]?.stringValue == "done")
        // The same row again is not a second creation or another update.
        let again = adapter.ingest(event, context: AapFixtures.context)
        #expect(!again.contains { $0.type == "timeline.item_created" })
        #expect(!again.contains { $0.type == "timeline.item_updated" })
    }

    @Test func slotTimelineRowsCarryTheParentCardID() throws {
        let turns = """
        [{
          "id": "main",
          "seq": 1,
          "status": "completed",
          "started_at": "2026-12-15T00:00:00.000Z",
          "ended_at": "2026-12-15T00:00:05.000Z",
          "items": [
            {"id": "th_1", "seq": 0, "type": "thinking", "text": "plan the search"},
            {"id": "tool-1", "seq": 1, "type": "tool", "title": "Read a.swift", "kind": "read", "status": "completed", "locations": [{"path": "/tmp/a.swift"}]},
            {"id": "m_1", "seq": 2, "type": "message", "parts": [{"type": "text", "text": "done"}]}
          ]
        }]
        """
        let slotTurns = try AapFixtures.decodeJSON([AapTurn].self, from: turns)
        let stamped = mapper.mapTimelineItems(
            sessionID: "test:session", turns: slotTurns,
            sessionUpdatedAt: "2026-12-15T00:00:10.000Z", parentItemID: "call-1"
        )
        #expect(stamped.count == 3)
        for item in stamped {
            #expect(item.raw["content"]?["parentItemId"]?.stringValue == "call-1")
        }
        let plain = mapper.mapTimelineItems(
            sessionID: "test:session", turns: slotTurns,
            sessionUpdatedAt: "2026-12-15T00:00:10.000Z"
        )
        for item in plain {
            #expect(item.raw["content"]?["parentItemId"] == nil)
        }
        // The content hash covers the stamped content, like the interrupted marker.
        #expect(stamped[0].contentHash != plain[0].contentHash)

        // An AAP snapshot's main window never carries subagent child rows:
        // each slot has its own timeline, which the panel reads on demand.
        let snapshot = try map(turns: "[]")
        #expect(snapshot.excludesAgentChildren)
        // Slot rows sit in the upper half of their slot turn's order block so
        // they never tie a main-timeline row of the same turn.
        #expect(stamped[0].orderSeq == plain[0].orderSeq + AapSnapshotMapper.slotChildOrderOffset)
        #expect(stamped[0].orderSeq / AapSnapshotMapper.orderStride == 1)
        #expect(stamped.map(\.orderSeq) == stamped.map(\.orderSeq).sorted())
    }

    @Test func slotCardRowIDIsTheDispatchToolOrTheSlotItself() throws {
        let turns = try AapFixtures.decodeJSON([AapTurn].self, from: """
        [{"id":"turn-1","seq":1,"status":"completed","started_at":"2026-12-15T00:00:00.000Z","items":[{"id":"call-1","seq":0,"type":"tool","title":"Agent","kind":"other","status":"completed"}]}]
        """)
        let withDispatch = AapSlotSummary(
            id: "slot-1", kind: "timeline", role: "subagent", title: "Explore", status: "completed",
            summary: nil, parentTurnID: "turn-1", parentItemID: nil, capabilities: nil,
            updatedAt: "2026-12-15T00:00:09.000Z", ext: ["claude/dispatch_item_id": .string("call-1")]
        )
        #expect(AapSnapshotMapper.cardRowID(for: withDispatch, turns: turns) == "call-1")
        let wireParent = AapSlotSummary(
            id: "slot-2", kind: "timeline", role: "subagent", title: "Explore", status: "completed",
            summary: nil, parentTurnID: "turn-1", parentItemID: "call-1", capabilities: nil,
            updatedAt: "2026-12-15T00:00:09.000Z", ext: nil
        )
        #expect(AapSnapshotMapper.cardRowID(for: wireParent, turns: turns) == "call-1")
        let fallback = AapSlotSummary(
            id: "slot-3", kind: "timeline", role: "subagent", title: "Explore", status: "completed",
            summary: nil, parentTurnID: nil, parentItemID: nil, capabilities: nil,
            updatedAt: "2026-12-15T00:00:09.000Z", ext: nil
        )
        #expect(AapSnapshotMapper.cardRowID(for: fallback, turns: turns) == "slot-3")
    }

    @Test func slotWatchEventsDecodeTheirOwnSnapshot() throws {
        let snapshotJSON = """
        {"type":"slot_snapshot","snapshot":{"kind":"timeline","slot":{"id":"slot-1","kind":"timeline","role":"subagent","title":"Explore","status":"running","parent_turn_id":"turn-1","updated_at":"2026-12-15T00:00:09.000Z"},"epoch":"e1","turns":[],"has_more":false}}
        """
        let event = try AapFixtures.decodeJSON(AapSlotWatchEvent.self, from: snapshotJSON)
        #expect(event.type == "slot_snapshot")
        #expect(event.snapshot?.kind == "timeline")
        #expect(event.snapshot?.slot.parentTurnID == "turn-1")
        #expect(event.snapshot?.hasMore == false)

        let itemJSON = """
        {"type":"item_upsert","turn_id":"main","item":{"id":"m1","seq":0,"type":"message","parts":[{"type":"text","text":"hi"}]}}
        """
        let itemEvent = try AapFixtures.decodeJSON(AapSlotWatchEvent.self, from: itemJSON)
        #expect(itemEvent.item?.id == "m1")
        #expect(itemEvent.turnID == "main")
    }
}
