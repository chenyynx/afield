import Foundation
import Testing
import AfieldData
@testable import AfieldAppCore

/// M2 #12/#13 residual: an AAP subagent's rows live in its slot timeline (the
/// main snapshot never carries child rows); `childrenPage` stamps each with
/// `content.parentItemId = <card row id>`, and the SubAgent panel's lineage
/// filter / content-loaded rule read them like the legacy child rows.
@Suite struct SubAgentChildrenTests {
    private func agentCard(_ id: String = "call-1", slotID: String = "slot-1") throws -> V2TimelineItem {
        try TestFixtures.item(
            id, type: "tool", order: 1, turn: "turn-1",
            source: ["slotId": slotID, "itemType": "slot_summary"],
            content: [
                "kind": "agent_call",
                "action": "invoke",
                "title": "Explore",
                "name": "Explore",
                "description": "Explore",
                "slotId": slotID,
                "slotKind": "timeline",
                "slotRole": "subagent",
                "dispatchItemId": id,
                "prompt": "find the call sites",
                "agents": [slotID: ["taskId": slotID, "status": "completed"]],
            ]
        )
    }

    private func toolChild(_ id: String, parent: String, order: Int) throws -> V2TimelineItem {
        try TestFixtures.item(
            id, type: "tool", order: order, turn: "slot-turn",
            content: [
                "kind": "tool_call", "name": "Read", "toolName": "Read", "title": "Read",
                "parentItemId": parent,
            ]
        )
    }

    private func messageChild(_ id: String, parent: String, order: Int, text: String) throws -> V2TimelineItem {
        try TestFixtures.item(
            id, type: "message", role: "assistant", order: order, turn: "slot-turn",
            content: ["text": text, "parentItemId": parent]
        )
    }

    @Test func stampedSlotRowsAreTheCardsActivityRows() throws {
        let cardItem = try agentCard()
        let card = try #require(SubAgentProgress.card(cardItem))
        #expect(card.id == "call-1")
        let rows = [
            try toolChild("slot-tool", parent: "call-1", order: 1_000_002),
            try messageChild("slot-msg", parent: "call-1", order: 1_000_003, text: "found it"),
            try toolChild("other-child", parent: "call-2", order: 1_000_004),
        ]
        // A stamped slot row joins its card's activity; another card's child
        // row and an unstamped parent row never do.
        let activity = SubAgentProgress.activityRows(of: card, in: rows)
        #expect(activity.map(\.id) == ["slot-tool", "slot-msg"])
        let mainRow = try TestFixtures.item(
            "main", type: "message", role: "assistant", order: 5, content: ["text": "hi"]
        )
        #expect(SubAgentProgress.activityRows(of: card, in: [mainRow]).isEmpty)

        // A main-only window settles "loaded" from the stamped rows alone.
        #expect(SubAgentProgress.isContentLoaded(
            card, in: rows, windowExcludesAgentChildren: true, lineage: [card.id]))
        #expect(!SubAgentProgress.isContentLoaded(
            card, in: [rows[2]], windowExcludesAgentChildren: true, lineage: [card.id]))
    }
}
