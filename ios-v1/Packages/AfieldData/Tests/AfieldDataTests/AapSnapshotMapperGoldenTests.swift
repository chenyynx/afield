import Foundation
import Testing
@testable import AfieldData

@Suite struct AapSnapshotMapperGoldenTests {
    private let mapper = AapSnapshotMapper()

    @Test func mapsIdleSnapshotGolden() throws {
        let source = try AapFixtures.snapshot("snapshot_idle.json")
        let snapshot = mapper.map(snapshot: source, context: AapFixtures.context)

        let meta = snapshot.session
        #expect(meta.id == source.session.id)
        #expect(meta.connectorId == AapFixtures.deviceID)
        #expect(meta.projectId == "proj-test")
        #expect(meta.runtime == "claude")
        #expect(meta.runtimeId == "claude")
        #expect(meta.runtimeType == "claude")
        #expect(meta.runtimeName == "Claude Code")
        #expect(meta.runtimeTypeDisplayName == "Claude Code")
        #expect(meta.externalSessionId == source.session.nativeSessionID)
        #expect(meta.title == "请只回复两个字：收到")
        #expect(meta.cwd == "/data/afield-cloud/e2e-ws")
        #expect(meta.status == .idle)
        #expect(meta.connectorStatus == .online)
        #expect(meta.pinned == false)
        #expect(meta.archived == false)
        #expect(meta.userArchived == false)
        #expect(meta.unread == false)
        #expect(meta.sortKey == "F")
        #expect(meta.hidden == false)
        #expect(meta.sourceAvailability == "available")
        #expect(meta.createdAt == "2026-12-14T15:02:00.601Z")
        #expect(meta.lastActivityAt == "2026-12-14T15:02:05.576Z")
        #expect(meta.sortAt == "2026-12-14T15:02:05.576Z")
        #expect(meta.latestTurnId == "cda698b6-1194-48d0-8e4c-2d281f74883b")
        #expect(meta.latestTurnEndSeq == 1_000_002)
        #expect(meta.updatedSeq == 1_000_002)
        #expect(meta.lastItemOrderSeq == 1_000_002)
        #expect(meta.lastItemAt == "2026-12-14T15:02:05.576Z")
        #expect(meta.changesSupported == false)
        #expect(snapshot.serverQueued.isEmpty)

        #expect(snapshot.serverTime == AapFixtures.serverTime)
        #expect(snapshot.eventCursor == "seq:0")
        #expect(snapshot.notices.isEmpty)
        #expect(snapshot.approvals.isEmpty)
        #expect(snapshot.activeAgents.isEmpty)
        #expect(snapshot.timeline.hasMore == false)
        #expect(snapshot.timeline.nextSeq == 1_000_003)

        let items = snapshot.timeline.items
        #expect(items.count == 3)
        #expect(items.map(\.orderSeq) == [1_000_000, 1_000_001, 1_000_002])
        #expect(items.map(\.type) == [.message, .reasoning, .message])
        #expect(items.compactMap(\.role) == [.user, .assistant, .assistant])
        #expect(items.map(\.status) == [.done, .done, .done])
        #expect(items[0].id == "u_cda698b6-1194-48d0-8e4c-2d281f74883b")
        #expect(items[1].id == "th_msg_a341e9c9-d46f-40fb-8766-3b228a57baa5_0")
        #expect(items[2].id == "m_msg_a341e9c9-d46f-40fb-8766-3b228a57baa5_1")
        #expect(items.allSatisfy { $0.sessionId == source.session.id })
        #expect(items.allSatisfy { $0.turnId == "cda698b6-1194-48d0-8e4c-2d281f74883b" })
        #expect(items[0].source["turnId"] == .string("cda698b6-1194-48d0-8e4c-2d281f74883b"))
        #expect(items[0].source["itemType"] == .string("user"))
        #expect(items[0].source["clientMessageId"] == .string("ea7a29b5-85f0-44c8-88d2-71ee3bf3c13b"))
        #expect(items[0].source["ext"]?["afield/author_name"]?.stringValue == "Afield Admin")
        #expect(items[0].createdAt == "2026-12-14T15:02:00.643Z")
        #expect(items[0].updatedAt == "2026-12-14T15:02:05.576Z")
        #expect(items[0].completedAt == "2026-12-14T15:02:05.576Z")
        #expect(items[0].revision == 1)
        #expect(items[0].updatedSeq == 1_000_000)
        #expect(!items[0].contentHash.isEmpty)

        guard case let .message(userContent) = items[0].content else {
            Issue.record("expected user message content")
            return
        }
        #expect(userContent.text == "请只回复两个字：收到")
        #expect(items[0].displayText == "请只回复两个字：收到")
        guard case let .reasoning(reasoningContent) = items[1].content else {
            Issue.record("expected reasoning content")
            return
        }
        #expect(reasoningContent.text.hasPrefix("The user says:"))
        #expect(items[1].displayText == reasoningContent.text)
        guard case let .message(replyContent) = items[2].content else {
            Issue.record("expected assistant message content")
            return
        }
        #expect(replyContent.text == "收到")
        #expect(items[2].displayText == "收到")

        let state = try #require(snapshot.state)
        #expect(state.sessionId == source.session.id)
        #expect(state.runtime == "claude")
        #expect(state.status == .idle)
        #expect((state.selections[.model] ?? nil) == "wb/deepseek-v4.1-flash")
        #expect((state.selections[.effort] ?? nil) == "high")
        #expect((state.selections[.permission] ?? nil) == "bypassPermissions")
        #expect(state.metadata["aap"]?["epoch"]?.stringValue
            == "ep_a690012d-d074-4485-bd39-a946bd228e1d")
        #expect(state.metadata["aap"]?["load"]?.stringValue == "ready")
        #expect(state.metadata["usage"]?["context_used_tokens"]?.intValue == 32454)
        #expect(state.error == nil)
        #expect(state.statusReason == nil)

        let capabilities = snapshot.effectiveCapabilities
        #expect(snapshot.runtimeCapabilities == capabilities)
        #expect(capabilities.revision == 1)
        #expect(capabilities.capabilities.count == 14)
        let send = try #require(capabilities.capability(id: "session.send_message"))
        #expect(send.supported && send.available && send.allowed)
        #expect(send.scope == .session)
        #expect(send.unavailableReason == nil)
        let steer = try #require(capabilities.capability(id: "session.steer"))
        #expect(steer.supported == true)
        #expect(steer.available == false)
        #expect(steer.allowed == false)
        #expect(steer.unavailableReason == "no_active_turn")
        #expect(steer.parameters["attachments"]?.boolValue == true)
        let interrupt = try #require(capabilities.capability(id: "session.interrupt"))
        #expect(interrupt.supported == true)
        #expect(interrupt.available == false)
        #expect(interrupt.unavailableReason == "no_active_turn")
        let commands = try #require(capabilities.capability(id: "session.commands"))
        #expect(commands.supported && commands.available && commands.allowed)
        let deletion = try #require(capabilities.capability(id: "session.delete"))
        #expect(deletion.supported == false)
        #expect(deletion.available == false)
        #expect(deletion.unavailableReason == "not_supported")
        let attachment = try #require(capabilities.capability(id: "runtime.attachment"))
        #expect(attachment.scope == .runtime)
        #expect(attachment.supported && attachment.available && attachment.allowed)
        #expect(attachment.parameters["file"]?.boolValue == true)
        #expect(attachment.parameters["image"]?.boolValue == true)
        #expect(attachment.parameters["audio"]?.boolValue == false)
        let contextUsage = try #require(capabilities.capability(id: "session.context_usage"))
        #expect(contextUsage.supported && contextUsage.available && contextUsage.allowed)
        #expect(capabilities.allows("catalog.model"))
        #expect(capabilities.allows("catalog.permission"))

        let usage = try #require(mapper.mapUsage(source.session))
        #expect(usage.runtime == "claude")
        #expect(usage.totalTokens == 32454)
        #expect(usage.maxTokens == 1_000_000)
        #expect(usage.model == "wb/deepseek-v4.1-flash")
        #expect(usage.percentUsed == 3)
        #expect(usage.remainingPercent == 97)
        #expect(usage.hasBreakdown == false)
        #expect(usage.detail == "summary")
        #expect(usage.measuredAt == "2026-12-14T15:02:05.576Z")

        #expect(snapshot.catalogs["selections"]?.arrayValue?.count == 3)
        #expect(snapshot.catalogs["commands"]?.arrayValue?.count == 203)
        #expect(snapshot.catalogs["actions"]?.arrayValue?.count == 1)
    }

    @Test func mapsPlanStreamSnapshotGolden() throws {
        let source = try AapFixtures.snapshot("snapshot_plan_stream_snapshot.json")
        let snapshot = mapper.map(snapshot: source, context: AapFixtures.context)

        #expect(snapshot.session.status == .running)
        // The only turn is still running: it has not ended, so the session
        // carries no ended-turn id/status yet.
        #expect(snapshot.session.latestTurnId == nil)
        #expect(snapshot.session.latestTurnStatus == nil)
        #expect(snapshot.session.latestTurnEndSeq == 0)
        #expect(snapshot.session.updatedSeq == 1_000_000)
        #expect(snapshot.session.lastItemOrderSeq == 1_000_000)
        let state = try #require(snapshot.state)
        #expect(state.status == .running)
        #expect((state.selections[.permission] ?? nil) == "plan")

        let capabilities = snapshot.effectiveCapabilities
        let send = try #require(capabilities.capability(id: "session.send_message"))
        #expect(send.supported == true)
        #expect(send.available == false)
        #expect(send.allowed == false)
        #expect(send.unavailableReason == "turn_running")
        let steer = try #require(capabilities.capability(id: "session.steer"))
        #expect(steer.available == true)
        #expect(steer.allowed == true)
        #expect(steer.parameters["attachments"]?.boolValue == true)
        #expect(capabilities.allows("session.queue"))
        #expect(capabilities.allows("session.interrupt"))
        let fork = try #require(capabilities.capability(id: "session.fork"))
        #expect(fork.available == false)
        #expect(fork.unavailableReason == "turn_running")
        let contextUsage = try #require(capabilities.capability(id: "session.context_usage"))
        #expect(contextUsage.supported == false)
        #expect(contextUsage.available == false)
        #expect(mapper.mapUsage(source.session) == nil)

        let items = snapshot.timeline.items
        #expect(items.count == 1)
        #expect(items[0].orderSeq == 1_000_000)
        #expect(items[0].type == .message)
        #expect(items[0].role == .user)
        #expect(items[0].status == .done)
        #expect(items[0].createdAt == "2026-12-14T15:06:55.164Z")
        #expect(items[0].updatedAt == "2026-12-14T15:06:55.164Z")
        #expect(items[0].completedAt == nil)
        #expect(items[0].displayText
            == "请用一个两步计划说明如何验证一个空目录，并调用 ExitPlanMode 结束，不要修改任何文件。")
        #expect(snapshot.timeline.nextSeq == 1_000_001)
        #expect(snapshot.notices.isEmpty)
        #expect(snapshot.approvals.isEmpty)
    }

    @Test func mapsPlanApprovalSnapshotGolden() throws {
        let source = try AapFixtures.snapshot("snapshot_plan_approval.json")
        let snapshot = mapper.map(snapshot: source, context: AapFixtures.context)
        let interaction = try #require(source.interactions.first)
        let planText = try #require(interaction.summary)

        #expect(snapshot.session.status == .waitingApproval)
        #expect(snapshot.session.latestTurnId == nil)
        #expect(snapshot.session.latestTurnStatus == nil)
        #expect(snapshot.session.latestTurnEndSeq == 0)
        #expect(snapshot.session.updatedSeq == 1_000_006)
        #expect(snapshot.session.lastItemOrderSeq == 1_000_006)
        let state = try #require(snapshot.state)
        #expect(state.status == .waitingApproval)

        let items = snapshot.timeline.items
        #expect(items.count == 7)
        #expect(items.map(\.orderSeq) == [
            1_000_000, 1_000_001, 1_000_002, 1_000_003, 1_000_004, 1_000_005, 1_000_006,
        ])
        #expect(items.map(\.type) == [
            .message, .reasoning, .tool, .reasoning, .tool, .reasoning, .tool,
        ])
        #expect(items[2].status == .done)
        #expect(items[4].status == .done)
        #expect(items[6].status == .running)
        #expect(items[6].completedAt == nil)
        #expect(snapshot.timeline.nextSeq == 1_000_007)

        guard case let .tool(toolSearch) = items[2].content else {
            Issue.record("expected ToolSearch tool content")
            return
        }
        #expect(toolSearch.name == "ToolSearch")
        #expect(toolSearch.input?["query"]?.stringValue == "select:ExitPlanMode")
        #expect(toolSearch.output == nil)
        #expect(items[2].raw["content"]?["kind"] == .string("tool_call"))
        #expect(items[2].raw["content"]?["title"]?.stringValue == "ToolSearch")
        #expect(items[2].raw["content"]?["aapKind"]?.stringValue == "search")

        guard case let .tool(write) = items[4].content else {
            Issue.record("expected Write tool content")
            return
        }
        #expect(write.name == "Write")
        #expect(write.input?["file_path"]?.stringValue
            == "/home/ubuntu/.claude/plans/exitplanmode-wise-papert.md")
        #expect(write.output?.stringValue?.hasPrefix("File created successfully at:") == true)
        #expect(items[4].raw["content"]?["kind"] == .string("file_change"))
        #expect(items[4].raw["content"]?["title"]?.stringValue
            == "Write /home/ubuntu/.claude/plans/exitplanmode-wise-papert.md")
        let changes = try #require(items[4].raw["content"]?["changes"]?.arrayValue)
        #expect(changes.count == 1)
        #expect(changes[0]["path"]?.stringValue == "/home/ubuntu/.claude/plans/exitplanmode-wise-papert.md")
        #expect(changes[0]["action"]?.stringValue == "add")
        #expect(changes[0]["toolName"]?.stringValue == "Write")
        let diff = try #require(changes[0]["diff"]?.stringValue)
        #expect(diff.hasPrefix("--- a/home/ubuntu/.claude/plans/exitplanmode-wise-papert.md"))
        #expect(diff.contains("+++ b/home/ubuntu/.claude/plans/exitplanmode-wise-papert.md"))
        #expect(diff.contains("+# 验证空目录：两步计划"))
        let locations = try #require(items[4].raw["content"]?["locations"]?.arrayValue)
        #expect(locations.count == 1)
        #expect(locations[0]["path"]?.stringValue == "/home/ubuntu/.claude/plans/exitplanmode-wise-papert.md")

        guard case let .tool(exitPlan) = items[6].content else {
            Issue.record("expected ExitPlanMode tool content")
            return
        }
        #expect(exitPlan.name == "ExitPlanMode")
        #expect(exitPlan.input?.objectValue?.isEmpty == true)
        #expect(exitPlan.output == nil)
        #expect(items[6].raw["content"]?["title"]?.stringValue == "Present plan")
        #expect(items[6].raw["content"]?["kind"] == .string("tool_call"))
        #expect(items[6].status == .running)

        #expect(snapshot.notices.count == 1)
        let notice = snapshot.notices[0]
        #expect(notice.noticeId == interaction.id)
        #expect(notice.type == "interaction")
        #expect(notice.sessionId == source.session.id)
        #expect(notice.title == "Claude's plan is ready")
        #expect(notice.message == planText)
        #expect(notice.severity == "warning")
        #expect(notice.status == .open)
        #expect(notice.interactionType == "approval")
        #expect(notice.blocking == V2RuntimeNoticeBlocking(scope: "session", targetId: source.session.id))
        #expect(notice.responseRequired == true)
        #expect(notice.expiresAt == nil)
        #expect(notice.revision == 1)
        #expect(notice.createdAt == "2026-12-14T15:07:14.904Z")
        #expect(notice.resolvedAt == nil)
        #expect(notice.source["timelineItemId"]?.stringValue == interaction.itemID)
        #expect(notice.source["turnId"]?.stringValue == interaction.turnID)
        #expect(notice.source["slotId"]?.stringValue == "plan")
        #expect(notice.source["toolName"]?.stringValue == "ExitPlanMode")
        #expect(notice.source["aapRole"]?.stringValue == "plan_approval")
        #expect(notice.context["aapRole"]?.stringValue == "plan_approval")
        #expect(notice.context["slotId"]?.stringValue == "plan")
        #expect(notice.context["slotKind"]?.stringValue == "document")
        #expect(notice.context["slotRole"]?.stringValue == "plan")
        #expect(notice.context["turnId"]?.stringValue == interaction.turnID)
        #expect(notice.context["itemId"]?.stringValue == interaction.itemID)
        #expect(notice.context["timelineItemId"]?.stringValue == interaction.itemID)
        #expect(notice.context["plan"]?.stringValue == planText)
        #expect(notice.context["toolName"]?.stringValue == "ExitPlanMode")
        #expect(notice.context["toolInput"]?["plan"]?.stringValue == planText)
        #expect(notice.context["toolInput"]?["planFilePath"]?.stringValue
            == "/home/ubuntu/.claude/plans/exitplanmode-wise-papert.md")
        #expect(notice.metadata["role"]?.stringValue == "plan_approval")
        #expect(notice.metadata["source"]?.stringValue == "aap")
        #expect(notice.metadata["ext"]?["claude/tool"]?.stringValue == "ExitPlanMode")

        #expect(notice.actions.count == 3)
        #expect(notice.actions.map(\.id) == ["approve_accept_edits", "approve", "revise"])
        #expect(notice.actions.map(\.label) == [
            "Approve, auto-accept edits", "Approve, ask before edits", "Keep planning",
        ])
        #expect(notice.actions.compactMap(\.style) == ["primary", "secondary", "secondary"])
        #expect(notice.actions[0].input.required == false)
        #expect(notice.actions[0].input.schema == nil)
        #expect(notice.actions[1].input.required == false)
        #expect(notice.actions[1].input.schema == nil)
        let reviseInput = notice.actions[2].input
        #expect(reviseInput.required == true)
        #expect(reviseInput.schema?["type"]?.stringValue == "object")
        #expect(reviseInput.schema?["required"]?.arrayValue?.count == 1)
        #expect(reviseInput.schema?["required"]?.arrayValue?.first == .string("text"))
        #expect(reviseInput.schema?["properties"]?["text"]?["type"]?.stringValue == "string")
        #expect(reviseInput.schema?["properties"]?["text"]?["title"]?.stringValue == "Keep planning")
        #expect(reviseInput.schema?["properties"]?["text"]?["description"]?.stringValue == "What should change?")

        #expect(snapshot.approvals.count == 1)
        let approval = snapshot.approvals[0]
        #expect(approval.id == interaction.id)
        #expect(approval.sessionId == source.session.id)
        #expect(approval.turnId == interaction.turnID)
        #expect(approval.status == "open")
        #expect(approval.kind == "plan_approval")
        #expect(approval.targetItemId == interaction.itemID)
        #expect(approval.title == "Claude's plan is ready")
        #expect(approval.description == planText)
        #expect(approval.choices == ["approve_accept_edits", "approve", "revise"])
        #expect(approval.payload["id"]?.stringValue == interaction.id)
        #expect(approval.payload["plan"]?.stringValue == planText)
        #expect(approval.payload["slotText"]?.stringValue == planText)
        #expect(approval.source["slotId"]?.stringValue == "plan")
        #expect(approval.createdAt == interaction.createdAt)
        #expect(approval.resolvedAt == nil)
        #expect(approval.updatedSeq == 0)

        #expect(snapshot.activeAgents.isEmpty)
    }

    @Test func mapWithSlotDocumentsOverridesPlanText() throws {
        let source = try AapFixtures.snapshot("snapshot_plan_approval.json")
        let override = "# Document slot content from get_slot\n\nOverride body."
        let snapshot = mapper.map(
            snapshot: source,
            context: AapFixtures.context,
            slotDocuments: ["plan": override]
        )
        let notice = try #require(snapshot.notices.first)
        #expect(notice.message == override)
        #expect(notice.context["plan"]?.stringValue == override)
        let approval = try #require(snapshot.approvals.first)
        #expect(approval.description == override)
        #expect(approval.payload["slotText"]?.stringValue == override)
        #expect(approval.payload["plan"]?.stringValue == override)
    }
}
