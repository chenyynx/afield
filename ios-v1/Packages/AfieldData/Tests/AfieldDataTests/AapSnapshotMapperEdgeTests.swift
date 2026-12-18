import Foundation
import Testing
@testable import AfieldData

@Suite struct AapSnapshotMapperEdgeTests {
    private let mapper = AapSnapshotMapper()

    private func snapshotJSON(
        status: String = "idle",
        interactions: String = "[]",
        slots: String = "[]",
        turns: String = "[]",
        capabilities: String = "{}",
        selections: String = "[]",
        commands: String = "[]",
        actions: String = "[]",
        usage: String? = nil,
        ext: String = "{}",
        load: String = "{\"state\": \"ready\"}"
    ) -> String {
        let usageField = usage.map { ",\"usage\":\($0)" } ?? ""
        return """
        {
          "session": {
            "id": "test:session",
            "agent": {"id": "claude", "title": "Claude Code", "version": "1.0.0"},
            "title": "Test session",
            "cwd": "/tmp/work",
            "status": "\(status)",
            "created_at": "2026-12-15T00:00:00.000Z",
            "updated_at": "2026-12-15T00:00:10.000Z",
            "capabilities": \(capabilities),
            "selections": \(selections),
            "commands": \(commands),
            "actions": \(actions),
            "ext": \(ext)\(usageField)
          },
          "load": \(load),
          "epoch": "ep_test",
          "turns": \(turns),
          "has_more": false,
          "queued": [],
          "interactions": \(interactions),
          "slots": \(slots)
        }
        """
    }

    @Test func mapsPermissionInteractionWithToolContext() throws {
        let interactions = """
        [{
          "id": "int_perm",
          "role": "permission",
          "blocking": true,
          "title": "Claude wants to use Bash",
          "summary": "Run a listing",
          "turn_id": "turn-1",
          "item_id": "call-1",
          "actions": [
            {"id": "allow", "kind": "button", "label": "Allow", "tone": "accent"},
            {"id": "deny", "kind": "button", "label": "Deny", "tone": "danger"},
            {"id": "deny_feedback", "kind": "text_input", "label": "Deny with feedback",
             "placeholder": "Tell Claude what to do instead", "initial_value": "try again",
             "submit_label": "Send"}
          ],
          "created_at": "2026-12-15T00:00:01.000Z",
          "ext": {"claude/tool": "Bash", "claude/input": {"command": "ls -la", "description": "list"}}
        }]
        """
        let source = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(status: "waiting_interaction", interactions: interactions)
        )
        let snapshot = mapper.map(snapshot: source, context: AapFixtures.context)
        #expect(snapshot.session.status == .waitingApproval)
        let state = try #require(snapshot.state)
        #expect(state.status == .waitingApproval)

        #expect(snapshot.notices.count == 1)
        let notice = snapshot.notices[0]
        #expect(notice.noticeId == "int_perm")
        #expect(notice.type == "interaction")
        #expect(notice.interactionType == "approval")
        #expect(notice.severity == "warning")
        #expect(notice.title == "Claude wants to use Bash")
        #expect(notice.message == "Run a listing")
        #expect(notice.status == .open)
        #expect(notice.blocking == V2RuntimeNoticeBlocking(scope: "session", targetId: "test:session"))
        #expect(notice.responseRequired == true)
        #expect(notice.revision == 1)
        #expect(notice.source["timelineItemId"]?.stringValue == "call-1")
        #expect(notice.source["toolName"]?.stringValue == "Bash")
        #expect(notice.context["aapRole"]?.stringValue == "permission")
        #expect(notice.context["toolName"]?.stringValue == "Bash")
        #expect(notice.context["command"]?.stringValue == "ls -la")
        #expect(notice.context["toolInput"]?["description"]?.stringValue == "list")

        #expect(notice.actions.count == 3)
        #expect(notice.actions.map(\.id) == ["allow", "deny", "deny_feedback"])
        #expect(notice.actions.compactMap(\.style) == ["primary", "danger", "secondary"])
        #expect(notice.actions[0].input.required == false)
        #expect(notice.actions[0].input.schema == nil)
        #expect(notice.actions[1].input.required == false)
        let feedback = notice.actions[2].input
        #expect(feedback.required == true)
        #expect(feedback.schema?["type"]?.stringValue == "object")
        #expect(feedback.schema?["properties"]?["text"]?["type"]?.stringValue == "string")
        #expect(feedback.schema?["properties"]?["text"]?["title"]?.stringValue == "Deny with feedback")
        #expect(feedback.schema?["properties"]?["text"]?["description"]?.stringValue
            == "Tell Claude what to do instead")
        #expect(feedback.schema?["properties"]?["text"]?["default"]?.stringValue == "try again")

        #expect(snapshot.approvals.count == 1)
        let approval = snapshot.approvals[0]
        #expect(approval.id == "int_perm")
        #expect(approval.kind == "permission")
        #expect(approval.description == "Run a listing")
        #expect(approval.choices == ["allow", "deny", "deny_feedback"])
        #expect(approval.targetItemId == "call-1")
        #expect(approval.turnId == "turn-1")
    }

    @Test func mapsQuestionInteractionToInputRequestForm() throws {
        let interactions = """
        [{
          "id": "int_question",
          "role": "question",
          "blocking": true,
          "title": "Claude has questions",
          "turn_id": "turn-1",
          "actions": [
            {
              "id": "submit",
              "kind": "form",
              "label": "Answer",
              "submit_label": "Submit",
              "fields": [
                {
                  "id": "q0",
                  "label": "Choose one",
                  "description": "Header one",
                  "required": true,
                  "input": {
                    "type": "single_select",
                    "options": [
                      {"value": "a", "label": "Option A"},
                      {"value": "b", "label": "Option B", "description": "B desc"}
                    ],
                    "allow_custom": true
                  }
                },
                {
                  "id": "q1",
                  "label": "Choose many",
                  "required": true,
                  "input": {
                    "type": "multi_select",
                    "options": [
                      {"value": "x", "label": "X"},
                      {"value": "y", "label": "Y"}
                    ]
                  }
                },
                {
                  "id": "q2",
                  "label": "Notes",
                  "required": false,
                  "input": {"type": "text", "placeholder": "type here", "secret": true}
                }
              ]
            },
            {"id": "decline", "kind": "button", "label": "Skip"}
          ],
          "created_at": "2026-12-15T00:00:01.000Z"
        }]
        """
        let source = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(status: "waiting_interaction", interactions: interactions)
        )
        let snapshot = mapper.map(snapshot: source, context: AapFixtures.context)
        // A question-only wait is `waiting`, not `waitingApproval`.
        #expect(snapshot.session.status == .waiting)

        #expect(snapshot.notices.count == 1)
        let notice = snapshot.notices[0]
        #expect(notice.interactionType == "input_request")
        #expect(notice.severity == "info")
        #expect(notice.title == "Claude has questions")
        #expect(notice.message == nil)
        #expect(notice.responseRequired == true)
        #expect(notice.actions.count == 2)
        #expect(notice.actions.map(\.id) == ["submit", "decline"])
        #expect(notice.actions.compactMap(\.style) == ["secondary", "secondary"])

        let submit = notice.actions[0].input
        #expect(submit.required == true)
        #expect(submit.schema == nil)
        let uiSchema = try #require(submit.uiSchema)
        #expect(uiSchema["component"]?.stringValue == "inputRequest")
        #expect(uiSchema["version"]?.intValue == 1)
        #expect(uiSchema["allowSkip"]?.boolValue == true)
        let questions = try #require(uiSchema["questions"]?.arrayValue)
        #expect(questions.count == 3)

        #expect(questions[0]["id"]?.stringValue == "q0")
        #expect(questions[0]["prompt"]?.stringValue == "Choose one")
        #expect(questions[0]["header"]?.stringValue == "Header one")
        #expect(questions[0]["multiple"]?.boolValue == false)
        #expect(questions[0]["allowCustom"]?.boolValue == true)
        #expect(questions[0]["required"]?.boolValue == true)
        #expect(questions[0]["secret"] == nil)
        let firstOptions = try #require(questions[0]["options"]?.arrayValue)
        #expect(firstOptions.count == 2)
        #expect(firstOptions[0]["id"]?.stringValue == "a")
        #expect(firstOptions[0]["label"]?.stringValue == "Option A")
        #expect(firstOptions[0]["description"] == nil)
        #expect(firstOptions[1]["id"]?.stringValue == "b")
        #expect(firstOptions[1]["label"]?.stringValue == "Option B")
        #expect(firstOptions[1]["description"]?.stringValue == "B desc")

        #expect(questions[1]["id"]?.stringValue == "q1")
        #expect(questions[1]["prompt"]?.stringValue == "Choose many")
        #expect(questions[1]["multiple"]?.boolValue == true)
        #expect(questions[1]["allowCustom"]?.boolValue == false)
        #expect(questions[1]["options"]?.arrayValue?.count == 2)

        #expect(questions[2]["id"]?.stringValue == "q2")
        #expect(questions[2]["prompt"]?.stringValue == "Notes")
        #expect(questions[2]["multiple"]?.boolValue == false)
        #expect(questions[2]["allowCustom"]?.boolValue == true)
        #expect(questions[2]["required"]?.boolValue == false)
        #expect(questions[2]["secret"]?.boolValue == true)
        #expect(questions[2]["options"]?.arrayValue?.isEmpty == true)

        #expect(snapshot.approvals.isEmpty)
    }

    @Test func mapsExternalActionOpenURL() throws {
        let interactions = """
        [{
          "id": "int_external",
          "role": "external_action",
          "blocking": true,
          "title": "Authorize MCP server",
          "summary": "Open the authorization page",
          "actions": [
            {"id": "accept", "kind": "open_url", "label": "Open & Authorize",
             "url": "https://example.test/auth", "confirm_label": "Done"},
            {"id": "decline", "kind": "button", "label": "Cancel", "tone": "danger"}
          ],
          "created_at": "2026-12-15T00:00:01.000Z"
        }]
        """
        let source = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(status: "waiting_interaction", interactions: interactions)
        )
        let snapshot = mapper.map(snapshot: source, context: AapFixtures.context)
        #expect(snapshot.session.status == .waiting)
        let notice = try #require(snapshot.notices.first)
        #expect(notice.interactionType == "confirmation")
        #expect(notice.severity == "info")
        #expect(notice.actions.count == 2)
        let open = notice.actions[0].input
        #expect(open.required == false)
        #expect(open.schema == nil)
        #expect(open.uiSchema?["component"]?.stringValue == "open_url")
        #expect(open.uiSchema?["url"]?.stringValue == "https://example.test/auth")
        #expect(open.uiSchema?["confirmLabel"]?.stringValue == "Done")
        #expect(snapshot.approvals.isEmpty)
    }

    @Test func mapsSubagentSlotsToActiveAgentCards() throws {
        let turns = """
        [{
          "id": "turn-1",
          "seq": 1,
          "status": "running",
          "started_at": "2026-12-15T00:00:00.000Z",
          "items": [{
            "id": "call-1",
            "seq": 0,
            "type": "tool",
            "title": "Agent",
            "kind": "other",
            "status": "in_progress",
            "input": {"description": "Explore code", "prompt": "find x"},
            "ext": {"claude/tool": "Agent"}
          }]
        }]
        """
        let slots = """
        [
          {
            "id": "sub_1",
            "kind": "timeline",
            "role": "subagent",
            "title": "Explore code",
            "status": "running",
            "summary": "working",
            "parent_turn_id": "turn-1",
            "parent_item_id": "call-1",
            "capabilities": {"interrupt": {"supported": true, "available": true}},
            "updated_at": "2026-12-15T00:00:02.000Z",
            "ext": {"claude/agent_id": "agent-9", "claude/subagent_type": "Explore"}
          },
          {
            "id": "sub_2",
            "kind": "timeline",
            "role": "subagent",
            "title": "Done",
            "status": "completed",
            "updated_at": "2026-12-15T00:00:03.000Z"
          },
          {
            "id": "sub_3",
            "kind": "timeline",
            "role": "subagent",
            "title": "Done in turn",
            "status": "completed",
            "parent_turn_id": "turn-1",
            "updated_at": "2026-12-15T00:00:03.500Z"
          },
          {
            "id": "plan",
            "kind": "document",
            "role": "plan",
            "title": "Plan",
            "status": "waiting_interaction",
            "updated_at": "2026-12-15T00:00:04.000Z"
          }
        ]
        """
        let source = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(status: "running", slots: slots, turns: turns)
        )
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = mapper.map(snapshot: source, context: AapFixtures.context, now: now)

        // The running slot linked to `call-1` replaces that dispatch call as
        // its card; a completed slot that names its turn but not its call
        // settles in that turn's band; one that names nothing has no place in
        // this window yet and must not be parked after the newest messages.
        #expect(snapshot.timeline.items.count == 2)
        #expect(snapshot.timeline.items[0].id == "call-1")
        #expect(snapshot.timeline.items[0].orderSeq == 1_000_000)
        #expect(snapshot.timeline.items[0].status == .running)
        #expect(snapshot.timeline.items[0].raw["content"]?["kind"] == .string("agent_call"))
        #expect(snapshot.timeline.items[0].raw["content"]?["slotId"]?.stringValue == "sub_1")
        #expect(snapshot.timeline.items[1].id == "sub_3")
        #expect(snapshot.timeline.items[1].status == .done)
        #expect(snapshot.timeline.items[1].orderSeq == 1_900_000)
        #expect(!snapshot.timeline.items.contains { $0.id == "sub_2" })

        #expect(snapshot.activeAgents.count == 1)
        let item = snapshot.activeAgents[0]
        // The card row keeps the dispatch call's identity so the timeline row
        // and the sidecar copy are one card, not two.
        #expect(item.id == "call-1")
        #expect(item.sessionId == "test:session")
        #expect(item.type == .tool)
        #expect(item.status == .running)
        #expect(item.role == .assistant)
        #expect(item.orderSeq == 1_000_000)
        #expect(item.turnId == "turn-1")
        #expect(item.raw == snapshot.timeline.items[0].raw)
        #expect(item.raw["content"]?["kind"] == .string("agent_call"))
        #expect(item.raw["content"]?["name"]?.stringValue == "Explore code")
        #expect(item.raw["content"]?["description"]?.stringValue == "Explore code")
        #expect(item.raw["content"]?["summary"]?.stringValue == "working")
        #expect(item.raw["content"]?["agentType"]?.stringValue == "Explore")
        #expect(item.raw["content"]?["agentId"]?.stringValue == "agent-9")
        // A running card never names a parent: the client drops nested cards
        // from its live sidecar, so the subagent would vanish while it works.
        // The wire `parent_item_id` is the dispatch tool call, a link only.
        #expect(item.raw["content"]?["parentItemId"] == nil)
        #expect(item.raw["content"]?["parentSlotId"] == nil)
        #expect(item.raw["content"]?["dispatchItemId"]?.stringValue == "call-1")
        // The live-task map is what the stop control reads.
        #expect(item.raw["content"]?["agents"]?["sub_1"]?["taskId"]?.stringValue == "sub_1")
        #expect(item.raw["content"]?["agents"]?["sub_1"]?["status"]?.stringValue == "running")
        #expect(item.raw["content"]?["slotId"]?.stringValue == "sub_1")
        #expect(item.raw["content"]?["slotKind"]?.stringValue == "timeline")
        #expect(item.raw["content"]?["slotRole"]?.stringValue == "subagent")
        #expect(item.raw["content"]?["capabilities"]?["interrupt"]?["supported"]?.boolValue == true)
        #expect(item.source["turnId"]?.stringValue == "turn-1")
        #expect(item.source["itemType"]?.stringValue == "slot_summary")

        let cards = mapper.mapActiveAgentCards(
            sessionID: "test:session",
            slots: source.slots,
            turns: source.turns,
            sessionUpdatedAt: source.session.updatedAt,
            confirmedAt: now
        )
        #expect(cards.count == 1)
        #expect(cards[0].confirmedAt == now)
        #expect(cards[0].item.id == "call-1")
        #expect(cards[0].item.raw == item.raw)
    }

    @Test func sortsTurnsAndItemsAndMapsNonMessageItems() throws {
        let turns = """
        [
          {
            "id": "turn-2",
            "seq": 2,
            "status": "running",
            "started_at": "2026-12-15T00:00:02.000Z",
            "items": [
              {"id": "item-2-1", "seq": 1, "type": "notice", "kind": "error", "title": "Error", "detail": "boom"},
              {"id": "item-2-0", "seq": 0, "type": "custom:widget", "title": "Widget", "data": {"x": 1}}
            ]
          },
          {
            "id": "turn-1",
            "seq": 1,
            "status": "completed",
            "started_at": "2026-12-15T00:00:00.000Z",
            "ended_at": "2026-12-15T00:00:01.000Z",
            "items": [
              {"id": "item-1-2", "seq": 2, "type": "slot_ref", "slot_id": "plan", "role": "plan", "title": "Plan"},
              {"id": "item-1-0", "seq": 0, "type": "notice", "kind": "compaction", "title": "Context compacted", "detail": "Summary"},
              {"id": "item-1-1", "seq": 1, "type": "future_kind", "title": "Future", "payload": {"a": 1}}
            ]
          }
        ]
        """
        let source = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(status: "running", turns: turns)
        )
        let snapshot = mapper.map(snapshot: source, context: AapFixtures.context)
        let items = snapshot.timeline.items
        #expect(items.count == 5)
        #expect(items.map(\.id) == [
            "item-1-0", "item-1-1", "item-1-2", "item-2-0", "item-2-1",
        ])
        #expect(items.map(\.orderSeq) == [1_000_000, 1_000_001, 1_000_002, 2_000_000, 2_000_001])

        // turn-2 is still running: the ended turn is turn-1 (the last terminal one).
        #expect(snapshot.session.latestTurnId == "turn-1")
        #expect(snapshot.session.latestTurnStatus == .completed)
        #expect(snapshot.session.latestTurnEndSeq == 1_000_002)
        #expect(snapshot.session.updatedSeq == 2_000_001)
        #expect(snapshot.session.lastItemOrderSeq == 2_000_001)
        #expect(snapshot.session.status == .running)

        // Compaction notice -> compact marker row.
        let compaction = items[0]
        #expect(compaction.type == .marker)
        #expect(compaction.status == .done)
        #expect(compaction.raw["content"]?["kind"] == .string("compact"))
        guard case let .marker(compactionMarker) = compaction.content else {
            Issue.record("expected marker content")
            return
        }
        #expect(compactionMarker.title == "Context compacted")
        #expect(compactionMarker.raw["detail"]?.stringValue == "Summary")

        // Unknown item type stays visible as an unknown row with raw payload.
        let unknown = items[1]
        #expect(unknown.type == .unknown)
        #expect(unknown.status == .done)
        #expect(unknown.raw["content"]?["kind"]?.stringValue == "future_kind")
        guard case let .unknown(rawContent) = unknown.content else {
            Issue.record("expected unknown content")
            return
        }
        #expect(rawContent["raw"]?["payload"]?["a"]?.intValue == 1)

        // slot_ref -> slot marker row.
        let slotRef = items[2]
        #expect(slotRef.type == .marker)
        #expect(slotRef.raw["content"]?["kind"] == .string("slot_ref"))
        #expect(slotRef.raw["content"]?["slotId"]?.stringValue == "plan")
        #expect(slotRef.raw["content"]?["role"]?.stringValue == "plan")
        #expect(slotRef.raw["content"]?["variant"]?.stringValue == "slot")

        // custom:* item -> unknown row carrying data.
        let custom = items[3]
        #expect(custom.type == .unknown)
        #expect(custom.raw["content"]?["kind"]?.stringValue == "custom:widget")
        #expect(custom.raw["content"]?["title"]?.stringValue == "Widget")
        #expect(custom.raw["content"]?["data"]?["x"]?.intValue == 1)

        // Error notice -> failed marker row.
        let errorNotice = items[4]
        #expect(errorNotice.type == .marker)
        #expect(errorNotice.status == .failed)
        #expect(errorNotice.raw["content"]?["kind"] == .string("error"))
        #expect(errorNotice.raw["content"]?["noticeKind"]?.stringValue == "error")
        #expect(errorNotice.raw["content"]?["detail"]?.stringValue == "boom")

        // Completed turn items carry completedAt; running turn items do not.
        #expect(items[0].completedAt == "2026-12-15T00:00:01.000Z")
        #expect(items[3].completedAt == nil)
        #expect(items[0].createdAt == "2026-12-15T00:00:00.000Z")
        #expect(items[3].createdAt == "2026-12-15T00:00:02.000Z")
    }

    @Test func mapsSessionExtAndPartialCapabilities() throws {
        let capabilities = """
        {
          "steer": {"supported": true, "available": true},
          "input_audio": {"supported": true, "available": true},
          "input_file": {"supported": false, "available": false},
          "input_image": {"supported": false, "available": false},
          "rename": {"supported": true, "available": true},
          "delete": {"supported": false, "available": false, "reason": "not_supported"}
        }
        """
        let ext = """
        {"afield/pinned": true, "afield/sort_key": "A", "afield/unread": true,
         "afield/archived": true, "afield/hidden": true}
        """
        let usage = """
        {"cost_usd": 0.5}
        """
        let source = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(capabilities: capabilities, usage: usage, ext: ext)
        )
        let snapshot = mapper.map(snapshot: source, context: AapFixtures.context)
        let meta = snapshot.session
        #expect(meta.pinned == true)
        #expect(meta.sortKey == "A")
        #expect(meta.unread == true)
        #expect(meta.archived == true)
        #expect(meta.userArchived == true)
        #expect(meta.archiveSource == "user")
        #expect(meta.hidden == true)
        #expect(meta.pinnedAt == nil)
        #expect(meta.archivedAt == nil)

        #expect(mapper.mapUsage(source.session) == nil)
        let state = try #require(snapshot.state)
        if case let .number(cost)? = state.metadata["usage"]?["cost_usd"] {
            #expect(cost == 0.5)
        } else {
            Issue.record("expected numeric cost_usd in usage metadata")
        }
        #expect(state.metadata["aap"]?["epoch"]?.stringValue == "ep_test")
        #expect(state.selections.isEmpty)

        let capabilitySnapshot = snapshot.effectiveCapabilities
        let steer = try #require(capabilitySnapshot.capability(id: "session.steer"))
        #expect(steer.supported && steer.available && steer.allowed)
        #expect(steer.parameters["attachments"]?.boolValue == false)
        let attachment = try #require(capabilitySnapshot.capability(id: "runtime.attachment"))
        #expect(attachment.supported && attachment.available && attachment.allowed)
        #expect(attachment.parameters["audio"]?.boolValue == true)
        #expect(attachment.parameters["file"]?.boolValue == false)
        #expect(attachment.parameters["image"]?.boolValue == false)
        let rename = try #require(capabilitySnapshot.capability(id: "session.rename"))
        #expect(rename.supported && rename.available && rename.allowed)
        let deletion = try #require(capabilitySnapshot.capability(id: "session.delete"))
        #expect(deletion.supported == false)
        #expect(deletion.available == false)
        #expect(deletion.unavailableReason == "not_supported")
        let contextUsage = try #require(capabilitySnapshot.capability(id: "session.context_usage"))
        #expect(contextUsage.supported == false)
        #expect(contextUsage.available == false)
        #expect(contextUsage.allowed == false)
        #expect(capabilitySnapshot.capability(id: "session.send_message") == nil)
        #expect(capabilitySnapshot.capability(id: "session.queue") == nil)
        #expect(capabilitySnapshot.capability(id: "session.commands") == nil)
        #expect(capabilitySnapshot.capability(id: "catalog.model") == nil)
        #expect(capabilitySnapshot.capability(id: "catalog.permission") == nil)
    }

    @Test func idleSessionWithRunningTurnMapsToRunning() throws {
        let turns = """
        [{
          "id": "turn-1",
          "seq": 1,
          "status": "running",
          "started_at": "2026-12-15T00:00:00.000Z",
          "items": []
        }]
        """
        let source = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(status: "idle", turns: turns)
        )
        let snapshot = mapper.map(snapshot: source, context: AapFixtures.context)
        #expect(snapshot.session.status == .running)
        #expect(snapshot.state?.status == .running)
        #expect(snapshot.session.latestTurnId == nil)
        #expect(snapshot.session.latestTurnStatus == nil)
        #expect(snapshot.session.latestTurnEndSeq == 0)
        #expect(snapshot.session.updatedSeq == 0)
        #expect(snapshot.timeline.items.isEmpty)
        #expect(snapshot.timeline.nextSeq == 1)
    }

    @Test func mapsMessagePartsAndAttachments() throws {
        let turns = """
        [{
          "id": "turn-1",
          "seq": 1,
          "status": "completed",
          "started_at": "2026-12-15T00:00:00.000Z",
          "ended_at": "2026-12-15T00:00:01.000Z",
          "items": [{
            "id": "u_1",
            "seq": 0,
            "type": "user",
            "client_msg_id": "client-1",
            "command": {"id": "cmd-1", "name": "review", "args": "--fast"},
            "parts": [
              {"type": "text", "text": "look at this"},
              {"type": "file_ref", "path": "/tmp/a.txt", "label": "a.txt", "start_line": 2, "end_line": 5},
              {"type": "attachment", "path": "/tmp/pic.png", "media_type": "image/png", "name": "pic.png", "size_bytes": 1234},
              {"type": "snippet", "text": "let x = 1", "language": "swift", "source_path": "/tmp/b.swift"}
            ]
          }]
        }]
        """
        let source = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(status: "idle", turns: turns)
        )
        let snapshot = mapper.map(snapshot: source, context: AapFixtures.context)
        let item = try #require(snapshot.timeline.items.first)
        guard case let .message(content) = item.content else {
            Issue.record("expected message content")
            return
        }
        #expect(content.text == "look at this\n\nlet x = 1")
        #expect(content.format == "markdown")
        #expect(content.attachments.count == 2)
        #expect(content.attachments[0].name == "a.txt")
        #expect(content.attachments[1].name == "pic.png")
        #expect(content.attachments[1].mediaType == "image/png")
        #expect(content.attachments[1].size == 1234)
        #expect(item.raw["content"]?["command"]?["name"]?.stringValue == "review")
        #expect(item.raw["content"]?["command"]?["args"]?.stringValue == "--fast")
        #expect(item.source["clientMessageId"]?.stringValue == "client-1")
        #expect(item.displayText == "look at this\n\nlet x = 1")
    }

    @Test func mapsContextUsageBreakdownOntoTheV2UsageModel() throws {
        let selections = """
        [{"id": "model", "kind": "single", "role": "model", "label": "Model", "value": "smart"}]
        """
        let source = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(status: "idle", selections: selections)
        )
        let decoded = try AapFixtures.decodeJSON(AapContextUsage.self, from: """
        {
          "detail": "full",
          "model": "claude-sonnet-5-5",
          "total_tokens": 58000,
          "max_tokens": 200000,
          "percentage": 29,
          "source": "runtime",
          "measured_at": "2026-12-16T00:00:05.000Z",
          "categories": [
            {"id": "system_prompt", "name": "System prompt", "tokens": 1500, "kind": "used"},
            {"id": "free_space", "name": "Free space", "tokens": 142000, "kind": "free"}
          ],
          "mcp_tools": [{"name": "mcp__linear__create_issue", "server_name": "linear", "tokens": 900}],
          "memory_files": [{"path": "/tmp/CLAUDE.md", "type": "Project", "tokens": 320}],
          "agents": [{"agent_type": "reviewer", "source": "projectSettings", "tokens": 120}],
          "skills": [{"name": "commit", "source": "userSettings", "plugin_name": "core", "tokens": 140}]
        }
        """)
        let usage = mapper.mapContextUsage(decoded, session: source.session)
        #expect(usage.runtime == "claude")
        #expect(usage.model == "claude-sonnet-5-5")
        #expect(usage.totalTokens == 58000)
        #expect(usage.maxTokens == 200000)
        #expect(usage.percentage == 29)
        #expect(usage.detail == "full")
        #expect(usage.source == "runtime")
        #expect(usage.measuredAt == "2026-12-16T00:00:05.000Z")
        #expect(usage.hasBreakdown)
        #expect(usage.visibleCategories.map(\.name) == ["System prompt", "Free space"])
        #expect(usage.categories.last?.isFreeOrBuffer == true)
        #expect(usage.mcpTools.first?.serverName == "linear")
        #expect(usage.mcpTools.first?.tokens == 900)
        #expect(usage.memoryFiles.first?.path == "/tmp/CLAUDE.md")
        #expect(usage.agents.first?.agentType == "reviewer")
        #expect(usage.skills.first?.pluginName == "core")
        #expect(usage.skills.first?.tokens == 140)

        let minimal = try AapFixtures.decodeJSON(AapContextUsage.self, from: """
        {"total_tokens": 1234, "max_tokens": 0}
        """)
        let fallback = mapper.mapContextUsage(minimal, session: source.session)
        #expect(fallback.model == "smart")
        #expect(fallback.maxTokens == nil)
        #expect(fallback.detail == "summary")
        #expect(fallback.source == "runtime")
        #expect(fallback.measuredAt == source.session.updatedAt)
        #expect(fallback.categories.isEmpty)
    }

    @Test func runningSessionHeaderWithoutRunningTurnDoesNotClaimRunning() throws {
        // The watch stream around a send can deliver session headers
        // idle → running → idle before the turn_upsert carrying the running
        // turn. A bare running header must not flip the runtime state while
        // no turn is running.
        let source = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(status: "running", turns: "[]")
        )
        let snapshot = mapper.map(snapshot: source, context: AapFixtures.context)
        #expect(snapshot.session.status == .idle)
        #expect(snapshot.state?.status == .idle)
    }

    @Test func failedLoadAndErrorEndingTurnReadAsError() throws {
        // A history that could not be read wins over the session's own status
        // (v3 `timeline-adapter.ts` `mapAapSnapshotToControl`).
        let failedLoad = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(
                status: "idle",
                load: "{\"state\": \"failed\", \"error\": {\"code\": \"load_failed\", \"message\": \"history unreadable\", \"retryable\": true}}"
            )
        )
        let failed = mapper.map(snapshot: failedLoad, context: AapFixtures.context)
        #expect(failed.state?.status == .error)
        #expect(failed.state?.error?.message == "history unreadable")

        // Adapters reset session.status to idle once a turn stops; the failure
        // stays on the last turn and still reads as error.
        let errorTurn = """
        [{
          "id": "turn-1", "seq": 1, "status": "error",
          "started_at": "2026-12-15T00:00:00.000Z",
          "error": {"code": "runtime_error", "message": "boom", "retryable": false},
          "items": [{
            "id": "m_err_0", "seq": 0, "type": "message",
            "parts": [{"type": "text", "text": "failed"}]
          }]
        }]
        """
        let idleWithErrorTurn = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(status: "idle", turns: errorTurn)
        )
        let idleMapped = mapper.map(snapshot: idleWithErrorTurn, context: AapFixtures.context)
        #expect(idleMapped.state?.status == .error)
        #expect(idleMapped.state?.error?.message == "boom")

        // A running or waiting session keeps its own status over the last turn.
        let runningTurn = """
        [{
          "id": "turn-2", "seq": 2, "status": "running",
          "started_at": "2026-12-15T00:00:00.000Z",
          "items": [{
            "id": "m_run_0", "seq": 0, "type": "message",
            "parts": [{"type": "text", "text": "working"}]
          }]
        }]
        """
        let running = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(status: "running", turns: runningTurn)
        )
        #expect(mapper.map(snapshot: running, context: AapFixtures.context).state?.status == .running)
        let waiting = try AapFixtures.decodeJSON(
            AapSnapshot.self,
            from: snapshotJSON(status: "waiting_interaction", turns: errorTurn)
        )
        #expect(mapper.map(snapshot: waiting, context: AapFixtures.context).state?.status == .waiting)
    }
}
