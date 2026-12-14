import Foundation
import Testing
@testable import AfieldData

@Suite struct AAPWireDecodingTests {
    @Test func decodesAgentsFixture() throws {
        let response = try AapFixtures.decode(AapAgentsResponse.self, from: "agents_claude.json")
        #expect(response.agents.count == 1)
        let agent = try #require(response.agents.first)
        #expect(agent.id == "claude")
        #expect(agent.title == "Claude Code")
        #expect(agent.version == "2.1.316")
        #expect(agent.protocolVersion == "0.1")
        #expect(agent.status == "ready")
        #expect(agent.auth.status == "authenticated")
        #expect(agent.capabilities["create_session"]?.supported == true)
        #expect(agent.capabilities["create_session"]?.available == true)
        #expect(agent.ext?["afield/process_status"]?.stringValue == "running")
        #expect(agent.ext?["afield/sleeping"]?.boolValue == false)
    }

    @Test func decodesIdleSnapshotFixture() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        let session = snapshot.session
        #expect(session.id == "claude:9839824f-9c67-4268-9586-738c652878fc")
        #expect(session.agent.id == "claude")
        #expect(session.agent.title == "Claude Code")
        #expect(session.agent.version == "2.1.316")
        #expect(session.nativeSessionID == "9839824f-9c67-4268-9586-738c652878fc")
        #expect(session.title == "请只回复两个字：收到")
        #expect(session.cwd == "/data/afield-cloud/e2e-ws")
        #expect(session.status == "idle")
        #expect(session.turnCount == 1)
        #expect(session.pendingInteractionCount == 0)
        #expect(session.createdAt == "2026-12-14T15:02:00.601Z")
        #expect(session.updatedAt == "2026-12-14T15:02:05.576Z")

        #expect(session.capabilities["send"]?.supported == true)
        #expect(session.capabilities["send"]?.available == true)
        #expect(session.capabilities["steer"]?.supported == true)
        #expect(session.capabilities["steer"]?.available == false)
        #expect(session.capabilities["steer"]?.reason == "no_active_turn")
        #expect(session.capabilities["queue"]?.reason == "session_idle")
        #expect(session.capabilities["delete"]?.supported == false)
        #expect(session.capabilities["delete"]?.available == false)
        #expect(session.capabilities["delete"]?.reason == "not_supported")
        #expect(session.capabilities["input_audio"]?.supported == false)
        #expect(session.capabilities["input_file"]?.supported == true)

        #expect(session.selections.count == 3)
        let model = session.selections[0]
        #expect(model.id == "model")
        #expect(model.role == "model")
        #expect(model.kind == "single")
        #expect(model.placement == "primary")
        #expect(model.value?.stringValue == "wb/deepseek-v4.1-flash")
        #expect(model.options?.count == 63)
        #expect(session.selections[1].role == "effort")
        #expect(session.selections[1].value?.stringValue == "high")
        #expect(session.selections[2].role == "mode")
        #expect(session.selections[2].value?.stringValue == "bypassPermissions")

        #expect(session.commands.count == 203)
        let firstCommand = try #require(session.commands.first)
        #expect(firstCommand.id == "acquisition-channels")
        #expect(firstCommand.name == "acquisition-channels")
        #expect(firstCommand.source == "skill")
        #expect(firstCommand.execution == "turn")
        #expect(firstCommand.args?.mode == "optional")

        #expect(session.actions.count == 1)
        let action = try #require(session.actions.first)
        #expect(action.id == "archive")
        #expect(action.kind == "button")
        #expect(action.disabled == nil)

        let usage = try #require(session.usage)
        #expect(usage.contextUsedTokens == 32454)
        #expect(usage.contextLimitTokens == 1_000_000)
        #expect(usage.inputTokens == 30224)
        #expect(usage.outputTokens == 34)
        #expect(usage.costUSD == 0.121576)

        #expect(session.isPinned == false)
        #expect(session.sortKey == "F")
        #expect(session.isUnread == false)
        #expect(session.isArchived == false)
        #expect(session.isHidden == false)

        #expect(snapshot.load.state == "ready")
        #expect(snapshot.load.error == nil)
        #expect(snapshot.epoch == "ep_a690012d-d074-4485-bd39-a946bd228e1d")
        #expect(snapshot.hasMore == false)
        #expect(snapshot.queued.isEmpty)
        #expect(snapshot.interactions.isEmpty)
        #expect(snapshot.slots.isEmpty)

        #expect(snapshot.turns.count == 1)
        let turn = snapshot.turns[0]
        #expect(turn.id == "cda698b6-1194-48d0-8e4c-2d281f74883b")
        #expect(turn.seq == 1)
        #expect(turn.status == "completed")
        #expect(turn.startedAt == "2026-12-14T15:02:00.643Z")
        #expect(turn.endedAt == "2026-12-14T15:02:05.576Z")
        #expect(turn.error == nil)
        #expect(turn.checkpoint?.filesRestorable == true)
        #expect(turn.ext?["claude/user_uuid"]?.stringValue == "cda698b6-1194-48d0-8e4c-2d281f74883b")
        #expect(turn.items.count == 3)

        let userItem = turn.items[0]
        #expect(userItem.seq == 0)
        #expect(userItem.id == "u_cda698b6-1194-48d0-8e4c-2d281f74883b")
        #expect(userItem.type == "user")
        #expect(userItem.ext?["afield/author_name"]?.stringValue == "Afield Admin")
        #expect(userItem.clientMsgID == "ea7a29b5-85f0-44c8-88d2-71ee3bf3c13b")
        guard case let .user(clientMsgID, command, parts) = userItem.payload else {
            Issue.record("expected user payload")
            return
        }
        #expect(clientMsgID == "ea7a29b5-85f0-44c8-88d2-71ee3bf3c13b")
        #expect(command == nil)
        #expect(parts.count == 1)
        guard case let .text(userText) = parts[0] else {
            Issue.record("expected text part")
            return
        }
        #expect(userText == "请只回复两个字：收到")

        let thinkingItem = turn.items[1]
        #expect(thinkingItem.id == "th_msg_a341e9c9-d46f-40fb-8766-3b228a57baa5_0")
        guard case let .thinking(thinkingText, redacted) = thinkingItem.payload else {
            Issue.record("expected thinking payload")
            return
        }
        #expect(thinkingText.hasPrefix("The user says:"))
        #expect(redacted == false)

        let messageItem = turn.items[2]
        #expect(messageItem.id == "m_msg_a341e9c9-d46f-40fb-8766-3b228a57baa5_1")
        guard case let .message(parts) = messageItem.payload else {
            Issue.record("expected message payload")
            return
        }
        #expect(parts.count == 1)
        guard case let .text(reply) = parts[0] else {
            Issue.record("expected text part")
            return
        }
        #expect(reply == "收到")
    }

    @Test func decodesPlanStreamSnapshotFixture() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_plan_stream_snapshot.json")
        #expect(snapshot.session.id == "claude:ec4448da-add1-4882-8cd6-1256d47b04e9")
        #expect(snapshot.session.status == "running")
        #expect(snapshot.session.usage == nil)
        #expect(snapshot.session.selections.map(\.id) == ["model", "effort", "mode"])
        #expect(snapshot.session.selections[2].value?.stringValue == "plan")
        #expect(snapshot.session.capabilities["send"]?.available == false)
        #expect(snapshot.session.capabilities["send"]?.reason == "turn_running")
        #expect(snapshot.session.capabilities["steer"]?.available == true)
        #expect(snapshot.session.capabilities["queue"]?.available == true)
        #expect(snapshot.session.capabilities["interrupt"]?.available == true)
        #expect(snapshot.session.capabilities["fork"]?.available == false)
        #expect(snapshot.session.capabilities["fork"]?.reason == "turn_running")
        let action = try #require(snapshot.session.actions.first)
        #expect(action.disabled == true)
        #expect(action.disabledReason == "turn_running")

        #expect(snapshot.turns.count == 1)
        let turn = snapshot.turns[0]
        #expect(turn.id == "2f35099c-d452-49ba-b4a0-7e27d2b42342")
        #expect(turn.status == "running")
        #expect(turn.startedAt == "2026-12-14T15:06:55.164Z")
        #expect(turn.endedAt == nil)
        #expect(turn.items.count == 1)
        #expect(turn.items[0].type == "user")
        #expect(snapshot.interactions.isEmpty)
        #expect(snapshot.slots.isEmpty)
    }

    @Test func decodesPlanApprovalSnapshotFixture() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_plan_approval.json")
        #expect(snapshot.session.status == "waiting_interaction")
        #expect(snapshot.session.pendingInteractionCount == 1)
        #expect(snapshot.turns.count == 1)

        let turn = snapshot.turns[0]
        #expect(turn.status == "running")
        #expect(turn.items.count == 7)
        #expect(turn.items.map(\.type) == [
            "user", "thinking", "tool", "thinking", "tool", "thinking", "tool",
        ])
        #expect(turn.items.map(\.seq) == [0, 1, 2, 3, 4, 5, 6])

        let toolSearch = turn.items[2]
        #expect(toolSearch.id == "call_00_q4Rnl9gB1sargVyg8IcH1573")
        #expect(toolSearch.title == "ToolSearch")
        #expect(toolSearch.kind == "search")
        #expect(toolSearch.status == "completed")
        #expect(toolSearch.ext?["claude/tool"]?.stringValue == "ToolSearch")
        guard case let .tool(toolSearchTool) = toolSearch.payload else {
            Issue.record("expected tool payload")
            return
        }
        #expect(toolSearchTool.title == "ToolSearch")
        #expect(toolSearchTool.kind == "search")
        #expect(toolSearchTool.status == "completed")
        #expect(toolSearchTool.input?["query"]?.stringValue == "select:ExitPlanMode")
        #expect(toolSearchTool.input?["max_results"]?.intValue == 1)
        #expect(toolSearchTool.output == nil || toolSearchTool.output == .null)
        #expect(toolSearchTool.locations.isEmpty)
        #expect(toolSearchTool.diffs.isEmpty)

        let writeItem = turn.items[4]
        #expect(writeItem.id == "call_00_dib2ubodxVNORVBn2Oti2686")
        #expect(writeItem.title == "Write /home/ubuntu/.claude/plans/exitplanmode-wise-papert.md")
        #expect(writeItem.kind == "write")
        #expect(writeItem.status == "completed")
        guard case let .tool(writeTool) = writeItem.payload else {
            Issue.record("expected tool payload")
            return
        }
        #expect(writeTool.input?["file_path"]?.stringValue == "/home/ubuntu/.claude/plans/exitplanmode-wise-papert.md")
        #expect(writeTool.input?["content"]?.stringValue?.hasPrefix("# 验证空目录：两步计划") == true)
        #expect(writeTool.output?.stringValue?.hasPrefix("File created successfully at:") == true)
        #expect(writeTool.locations.count == 1)
        #expect(writeTool.locations[0].path == "/home/ubuntu/.claude/plans/exitplanmode-wise-papert.md")
        #expect(writeTool.diffs.count == 1)
        #expect(writeTool.diffs[0].path == "/home/ubuntu/.claude/plans/exitplanmode-wise-papert.md")
        #expect(writeTool.diffs[0].oldText == nil)
        #expect(writeTool.diffs[0].newText.hasPrefix("# 验证空目录：两步计划"))

        let exitPlanItem = turn.items[6]
        #expect(exitPlanItem.id == "call_00_KVN9C6yBM2ybCBwwrpwb3292")
        #expect(exitPlanItem.title == "Present plan")
        #expect(exitPlanItem.kind == "other")
        #expect(exitPlanItem.status == "in_progress")
        guard case let .tool(exitPlanTool) = exitPlanItem.payload else {
            Issue.record("expected tool payload")
            return
        }
        #expect(exitPlanTool.title == "Present plan")
        #expect(exitPlanTool.kind == "other")
        #expect(exitPlanTool.status == "in_progress")
        #expect(exitPlanTool.input?.objectValue?.isEmpty == true)

        #expect(snapshot.interactions.count == 1)
        let interaction = snapshot.interactions[0]
        #expect(interaction.id == "int_b289b422-8f29-4b62-a754-a17c3bf2a220")
        #expect(interaction.role == "plan_approval")
        #expect(interaction.blocking == true)
        #expect(interaction.title == "Claude's plan is ready")
        #expect(interaction.summary?.hasPrefix("# 验证空目录：两步计划") == true)
        #expect(interaction.slotID == "plan")
        #expect(interaction.turnID == turn.id)
        #expect(interaction.itemID == "call_00_KVN9C6yBM2ybCBwwrpwb3292")
        #expect(interaction.createdAt == "2026-12-14T15:07:14.904Z")
        #expect(interaction.expiresAt == nil)
        #expect(interaction.actions.count == 3)
        #expect(interaction.actions.map(\.id) == ["approve_accept_edits", "approve", "revise"])
        #expect(interaction.actions.map(\.kind) == ["button", "button", "text_input"])
        #expect(interaction.actions[0].tone == "accent")
        #expect(interaction.actions[1].tone == nil)
        #expect(interaction.actions[2].placeholder == "What should change?")
        #expect(interaction.actions[2].submitLabel == "Send")
        #expect(interaction.actions[2].initialValue == nil)
        #expect(interaction.ext?["claude/tool"]?.stringValue == "ExitPlanMode")
        #expect(interaction.ext?["claude/input"]?["plan"]?.stringValue == interaction.summary)
        #expect(interaction.ext?["claude/input"]?["planFilePath"]?.stringValue
            == "/home/ubuntu/.claude/plans/exitplanmode-wise-papert.md")

        #expect(snapshot.slots.count == 1)
        let slot = snapshot.slots[0]
        #expect(slot.id == "plan")
        #expect(slot.kind == "document")
        #expect(slot.role == "plan")
        #expect(slot.title == "Plan")
        #expect(slot.status == "waiting_interaction")
        #expect(slot.parentTurnID == turn.id)
        #expect(slot.parentItemID == "call_00_KVN9C6yBM2ybCBwwrpwb3292")
        #expect(slot.updatedAt == "2026-12-14T15:07:14.904Z")
        #expect(slot.capabilities == nil)
    }

    @Test func decodesWatchEventTimelineSliceAndSlotSnapshots() throws {
        let eventJSON = """
        {
          "type": "item_upsert",
          "epoch": "ep_test",
          "turn_id": "turn-1",
          "item": {"id": "item-1", "seq": 3, "type": "thinking", "text": "pondering"}
        }
        """
        let event = try AapFixtures.decodeJSON(AapWatchEvent.self, from: eventJSON)
        #expect(event.type == "item_upsert")
        #expect(event.epoch == "ep_test")
        #expect(event.turnID == "turn-1")
        let item = try #require(event.item)
        #expect(item.seq == 3)
        guard case let .thinking(text, redacted) = item.payload else {
            Issue.record("expected thinking payload")
            return
        }
        #expect(text == "pondering")
        #expect(redacted == false)

        let sliceJSON = """
        {
          "epoch": "ep_test",
          "has_more": true,
          "turns": [{
            "id": "turn-0",
            "seq": 0,
            "status": "completed",
            "started_at": "2026-12-15T00:00:00.000Z",
            "ended_at": "2026-12-15T00:00:01.000Z",
            "items": [{"id": "m1", "seq": 0, "type": "message", "parts": [{"type": "text", "text": "hi"}]}]
          }]
        }
        """
        let slice = try AapFixtures.decodeJSON(AapTimelineSlice.self, from: sliceJSON)
        #expect(slice.epoch == "ep_test")
        #expect(slice.hasMore == true)
        #expect(slice.turns.count == 1)
        #expect(slice.turns[0].items.count == 1)

        let slotJSON = """
        {
          "kind": "document",
          "slot": {
            "id": "plan",
            "kind": "document",
            "role": "plan",
            "title": "Plan",
            "status": "ready",
            "updated_at": "2026-12-15T00:00:02.000Z"
          },
          "mime_type": "text/markdown",
          "content": "# Plan body"
        }
        """
        let slotSnapshot = try AapFixtures.decodeJSON(AapSlotSnapshot.self, from: slotJSON)
        #expect(slotSnapshot.kind == "document")
        #expect(slotSnapshot.slot.id == "plan")
        #expect(slotSnapshot.mimeType == "text/markdown")
        #expect(slotSnapshot.content == "# Plan body")
        #expect(slotSnapshot.turns == nil)
    }
}
