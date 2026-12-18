import AfieldClientCore
import Foundation
import Testing
@testable import AfieldData

/// M2 #13/#12 residual: the two AAP slot kinds v1 had no surface for — a
/// checklist slot (rendered through the existing todo tool row on the
/// plan-update `slot_ref` item) and a background task's log slot (its output
/// merged into the tool call that started it).
@Suite struct AapSlotAuxTests {
    private let mapper = AapSnapshotMapper()

    private func snapshotJSON(turns: String, slots: String) -> String {
        """
        {
          "session": {
            "id": "test:session",
            "agent": {"id": "claude", "title": "Claude Code", "version": "1.0.0"},
            "title": "Test session",
            "cwd": "/tmp/work",
            "status": "running",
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
          "slots": \(slots)
        }
        """
    }

    @Test func checklistSlotRefBecomesATodoToolRow() throws {
        let turns = """
        [{
          "id": "turn-1",
          "seq": 1,
          "status": "running",
          "started_at": "2026-12-15T00:00:00.000Z",
          "items": [{
            "id": "slotref_plan_default",
            "seq": 0,
            "type": "slot_ref",
            "slot_id": "plan_default",
            "role": "plan",
            "title": "Execution Plan"
          }]
        }]
        """
        let slots = """
        [{
          "id": "plan_default",
          "kind": "checklist",
          "role": "plan",
          "title": "Execution Plan",
          "status": "running",
          "updated_at": "2026-12-15T00:00:05.000Z",
          "ext": {"aap/checklist_done": 1, "aap/checklist_total": 2}
        }]
        """
        let source = try AapFixtures.decodeJSON(AapSnapshot.self, from: snapshotJSON(turns: turns, slots: slots))
        let aux = AapSlotAux(checklists: [
            "plan_default": [
                AAPChecklistEntry(id: "1", text: "Read the code", status: "completed"),
                AAPChecklistEntry(id: "2", text: "Fix it", status: "in_progress"),
            ],
        ])
        let mapped = mapper.map(snapshot: source, context: AapFixtures.context, slotAux: aux)
        let row = try #require(mapped.timeline.items.first { $0.id == "slotref_plan_default" })
        #expect(row.type == .tool)
        #expect(row.status == .running)
        let content = try #require(row.raw["content"]?.objectValue)
        #expect(content["kind"]?.stringValue == "todo")
        #expect(content["toolName"]?.stringValue == "update_plan")
        #expect(content["slotId"]?.stringValue == "plan_default")
        let todos = try #require(content["todos"]?.arrayValue)
        #expect(todos.count == 2)
        #expect(todos[0]["content"]?.stringValue == "Read the code")
        #expect(todos[0]["status"]?.stringValue == "completed")
        #expect(todos[1]["content"]?.stringValue == "Fix it")
        #expect(todos[1]["status"]?.stringValue == "in_progress")
        #expect(content["input"]?["todos"]?.arrayValue?.count == 2)

        // Without fetched entries the row stays the plain slot marker.
        let plain = mapper.map(snapshot: source, context: AapFixtures.context)
        let marker = try #require(plain.timeline.items.first { $0.id == "slotref_plan_default" })
        #expect(marker.type == .marker)
        #expect(marker.raw["content"]?["kind"]?.stringValue == "slot_ref")
    }

    private func backgroundTurn() -> String {
        """
        [{
          "id": "turn-1",
          "seq": 1,
          "status": "running",
          "started_at": "2026-12-15T00:00:00.000Z",
          "items": [{
            "id": "bash-1",
            "seq": 0,
            "type": "tool",
            "title": "Bash",
            "kind": "execute",
            "status": "completed",
            "input": {"command": "sleep 1", "run_in_background": true},
            "output": "Command running in background with ID: task_1",
            "ext": {"claude/tool": "Bash"}
          }]
        }]
        """
    }

    private func logSlots() -> String {
        """
        [{
          "id": "task_1",
          "kind": "log",
          "role": "terminal",
          "title": "Sleep 1",
          "status": "completed",
          "parent_turn_id": "turn-1",
          "parent_item_id": "bash-1",
          "updated_at": "2026-12-15T00:00:09.000Z",
          "ext": {"claude/task_id": "task_1"}
        }]
        """
    }

    @Test func logSlotOutputMergesIntoItsOwningToolRow() throws {
        let source = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(turns: backgroundTurn(), slots: logSlots())
        )
        let aux = AapSlotAux(logs: [
            "task_1": AapLogSlotContent(text: "hello\nworld", exitCode: 0, status: "completed"),
        ])
        let mapped = mapper.map(snapshot: source, context: AapFixtures.context, slotAux: aux)
        let row = try #require(mapped.timeline.items.first { $0.id == "bash-1" })
        let content = try #require(row.raw["content"]?.objectValue)
        #expect(content["output"]?.stringValue == "Command running in background with ID: task_1\n\nhello\nworld\n\nexit code: 0")
        #expect(content["backgroundExitCode"]?.intValue == 0)

        // Without the log snapshot the row keeps its own output untouched.
        let plain = mapper.map(snapshot: source, context: AapFixtures.context)
        let plainRow = try #require(plain.timeline.items.first { $0.id == "bash-1" })
        #expect(plainRow.raw["content"]?["output"]?.stringValue == "Command running in background with ID: task_1")
        #expect(plainRow.raw["content"]?["backgroundExitCode"] == nil)
    }

    @Test func logSlotOutputBecomesTheOutputWhenTheToolHadNone() throws {
        let turns = """
        [{
          "id": "turn-1",
          "seq": 1,
          "status": "running",
          "started_at": "2026-12-15T00:00:00.000Z",
          "items": [{
            "id": "bash-1",
            "seq": 0,
            "type": "tool",
            "title": "Bash",
            "kind": "execute",
            "status": "completed",
            "input": {"command": "sleep 1", "run_in_background": true},
            "ext": {"claude/tool": "Bash"}
          }]
        }]
        """
        let source = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(turns: turns, slots: logSlots())
        )
        let aux = AapSlotAux(logs: [
            "task_1": AapLogSlotContent(text: "done", exitCode: 2, status: "failed"),
        ])
        let mapped = mapper.map(snapshot: source, context: AapFixtures.context, slotAux: aux)
        let row = try #require(mapped.timeline.items.first { $0.id == "bash-1" })
        #expect(row.raw["content"]?["output"]?.stringValue == "done\n\nexit code: 2")
    }

    @Test func structuredToolOutputIsNotClobberedByTheLog() throws {
        let turns = """
        [{
          "id": "turn-1",
          "seq": 1,
          "status": "running",
          "started_at": "2026-12-15T00:00:00.000Z",
          "items": [{
            "id": "bash-1",
            "seq": 0,
            "type": "tool",
            "title": "Bash",
            "kind": "execute",
            "status": "completed",
            "input": {"command": "sleep 1", "run_in_background": true},
            "output": {"stdout": "kept"},
            "ext": {"claude/tool": "Bash"}
          }]
        }]
        """
        let source = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(turns: turns, slots: logSlots())
        )
        let aux = AapSlotAux(logs: [
            "task_1": AapLogSlotContent(text: "log text", exitCode: nil, status: "completed"),
        ])
        let mapped = mapper.map(snapshot: source, context: AapFixtures.context, slotAux: aux)
        let row = try #require(mapped.timeline.items.first { $0.id == "bash-1" })
        #expect(row.raw["content"]?["output"]?["stdout"]?.stringValue == "kept")
        #expect(row.raw["content"]?["backgroundLog"]?["text"]?.stringValue == "log text")
    }

    @Test func checklistSlotSummaryUpsertRemapsTheReferencingSlotRefRow() throws {
        let turns = """
        [{
          "id": "turn-1",
          "seq": 1,
          "status": "running",
          "started_at": "2026-12-15T00:00:00.000Z",
          "items": [{
            "id": "slotref_plan_default",
            "seq": 0,
            "type": "slot_ref",
            "slot_id": "plan_default",
            "role": "plan",
            "title": "Execution Plan"
          }]
        }]
        """
        let slots = """
        [{
          "id": "plan_default",
          "kind": "checklist",
          "role": "plan",
          "title": "Execution Plan",
          "status": "running",
          "updated_at": "2026-12-15T00:00:05.000Z"
        }]
        """
        let source = try AapFixtures.decodeJSON(AapSnapshot.self, from: snapshotJSON(turns: turns, slots: slots))
        var adapter = AapSessionLiveAdapter()
        _ = adapter.loadSnapshot(source, context: AapFixtures.context)
        let updatedSlot = """
        {
          "id": "plan_default",
          "kind": "checklist",
          "role": "plan",
          "title": "Execution Plan",
          "status": "completed",
          "updated_at": "2026-12-15T00:00:08.000Z"
        }
        """
        let event = try AapFixtures.decodeJSON(
            AapWatchEvent.self,
            from: "{\"type\":\"slot_summary_upsert\",\"slot\":\(updatedSlot)}"
        )
        let aux = AapSlotAux(checklists: [
            "plan_default": [
                AAPChecklistEntry(id: "1", text: "Read the code", status: "completed"),
                AAPChecklistEntry(id: "2", text: "Fix it", status: "completed"),
            ],
        ])
        let events = adapter.ingest(event, context: AapFixtures.context, slotAux: aux)
        let itemEvent = try #require(events.first { event in
            event.type == "timeline.item_updated"
                && event.payload["item"]?["id"]?.stringValue == "slotref_plan_default"
        })
        let item = try itemEvent.payload["item"]?.decode(as: V2TimelineItem.self)
        #expect(item?.type == .tool)
        #expect(item?.status == .done)
        #expect(item?.raw["content"]?["todos"]?.arrayValue?.count == 2)
    }

    @Test func logSlotSummaryUpsertRemapsItsOwningToolRow() throws {
        let source = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(turns: backgroundTurn(), slots: logSlots())
        )
        var adapter = AapSessionLiveAdapter()
        _ = adapter.loadSnapshot(source, context: AapFixtures.context)
        let updatedSlot = """
        {
          "id": "task_1",
          "kind": "log",
          "role": "terminal",
          "title": "Sleep 1",
          "status": "completed",
          "parent_turn_id": "turn-1",
          "parent_item_id": "bash-1",
          "updated_at": "2026-12-15T00:00:12.000Z"
        }
        """
        let event = try AapFixtures.decodeJSON(
            AapWatchEvent.self,
            from: "{\"type\":\"slot_summary_upsert\",\"slot\":\(updatedSlot)}"
        )
        let aux = AapSlotAux(logs: [
            "task_1": AapLogSlotContent(text: "final output", exitCode: 3, status: "completed"),
        ])
        let events = adapter.ingest(event, context: AapFixtures.context, slotAux: aux)
        let itemEvent = try #require(events.first { event in
            event.type == "timeline.item_updated"
                && event.payload["item"]?["id"]?.stringValue == "bash-1"
        })
        let item = try itemEvent.payload["item"]?.decode(as: V2TimelineItem.self)
        #expect(item?.raw["content"]?["output"]?.stringValue == "Command running in background with ID: task_1\n\nfinal output\n\nexit code: 3")
        #expect(item?.raw["content"]?["backgroundExitCode"]?.intValue == 3)
    }
}
