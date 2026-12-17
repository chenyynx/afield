import Foundation
import Testing
import AfieldData
@testable import AfieldAppCore

/// M2 #16: the Code page consumes the ordering hints the Claude adapter
/// declares on an assistant message's blocks (`nativeMessageId`,
/// `contentBlockIndex`, `contentBlockIndexSource`).
///
/// A message row keeps the block order the model was given when every row of
/// the group declares the same native message, a unique absolute block index,
/// and says the index came from the message itself (`source == "message"`).
/// Anything less keeps the RBT fallback (reasoning → body → tools).
@Suite struct BlockOrderConsumptionTests {
    private func descriptor(_ block: CodeMessageRow.Block) -> String {
        switch block {
        case let .reasoning(id, _, _, _): return "reasoning:\(id)"
        case let .text(id, _): return "text:\(id)"
        case let .attachments(id, _, _): return "attachments:\(id)"
        case .toolCalls: return "toolCalls"
        case let .other(id, _): return "other:\(id)"
        }
    }

    private func source(
        itemID: String,
        native: String?,
        index: Int?,
        origin: String? = "message"
    ) -> [String: Any] {
        var value: [String: Any] = ["itemId": itemID]
        if let native { value["nativeMessageId"] = native }
        if let index {
            value["contentBlockIndex"] = index
            if let origin { value["contentBlockIndexSource"] = origin }
        }
        return value
    }

    private func body(
        _ id: String,
        order: Int,
        text: String,
        native: String?,
        index: Int?,
        origin: String? = "message"
    ) throws -> V2TimelineItem {
        try TestFixtures.item(
            id, type: "message", role: "assistant", order: order, turn: "turn-1",
            source: source(itemID: id, native: native, index: index, origin: origin),
            content: ["kind": "markdown", "format": "markdown", "text": text]
        )
    }

    private func thinking(
        _ id: String,
        order: Int,
        text: String,
        native: String?,
        index: Int?,
        origin: String? = "message"
    ) throws -> V2TimelineItem {
        try TestFixtures.item(
            id, type: "reasoning", status: "done", order: order, turn: "turn-1",
            source: source(itemID: id, native: native, index: index, origin: origin),
            content: ["kind": "reasoning", "text": text, "rawText": text]
        )
    }

    private func tool(
        _ id: String,
        order: Int,
        name: String = "Read",
        native: String?,
        index: Int?,
        origin: String? = "message"
    ) throws -> V2TimelineItem {
        try TestFixtures.item(
            id, type: "tool", order: order, turn: "turn-1",
            source: source(itemID: id, native: native, index: index, origin: origin),
            content: ["kind": "tool_call", "name": name, "toolName": name, "title": name]
        )
    }

    @Test func aMessageKeepsTheToolCallBetweenItsTwoTexts() throws {
        // Wire order is the real content order: text "let me look" → Read → text "done".
        let items = [
            try body("m1", order: 1, text: "let me look", native: "msg_1", index: 0),
            try tool("toolu_1", order: 2, native: "msg_1", index: 1),
            try body("m2", order: 3, text: "done", native: "msg_1", index: 2),
        ]
        let rows = CodeMessageBuilder.rows(for: items, profile: .claudeCode)
        #expect(rows.count == 1)
        #expect(rows[0].blocks.map(descriptor) == ["text:m1", "toolCalls", "text:m2"])
    }

    @Test func declaredOrderReordersARowWhoseWireOrderIsNotContentOrder() throws {
        // A message row whose text arrives before the tool it actually followed
        // in the message content: the declared absolute indexes put the tool
        // back ahead of the trailing text.
        let declared = [
            try body("m_tail", order: 1, text: "after", native: "msg_2", index: 2),
            try tool("toolu_2", order: 2, native: "msg_2", index: 1),
            try body("m_head", order: 3, text: "before", native: "msg_2", index: 0),
        ]
        let rows = CodeMessageBuilder.rows(for: declared, profile: .claudeCode)
        #expect(rows.count == 1)
        #expect(rows[0].blocks.map(descriptor) == ["text:m_head", "toolCalls", "text:m_tail"])
    }

    @Test func derivedMissingOrDuplicateIndexesKeepRBT() throws {
        // The same out-of-order wire rows: with an index from anywhere other
        // than the message itself, a missing index or a repeated one, the row
        // keeps the RBT fallback instead of trusting the declaration.
        func descriptors(_ items: [V2TimelineItem]) -> [String] {
            CodeMessageBuilder.rows(for: items, profile: .claudeCode).first?.blocks.map(descriptor) ?? []
        }
        let legacy = [
            try body("m_tail", order: 1, text: "after", native: "msg_2", index: 2, origin: "legacy"),
            try tool("toolu_2", order: 2, native: "msg_2", index: 1, origin: "legacy"),
            try body("m_head", order: 3, text: "before", native: "msg_2", index: 0, origin: "legacy"),
        ]
        #expect(descriptors(legacy) == ["text:m_tail", "text:m_head", "toolCalls"])

        let missing = [
            try body("m_tail", order: 1, text: "after", native: "msg_2", index: 2),
            try tool("toolu_2", order: 2, native: "msg_2", index: nil),
            try body("m_head", order: 3, text: "before", native: "msg_2", index: 0),
        ]
        #expect(descriptors(missing) == ["text:m_tail", "text:m_head", "toolCalls"])

        let duplicate = [
            try body("m_tail", order: 1, text: "after", native: "msg_2", index: 2),
            try tool("toolu_2", order: 2, native: "msg_2", index: 2),
            try body("m_head", order: 3, text: "before", native: "msg_2", index: 0),
        ]
        #expect(descriptors(duplicate) == ["text:m_tail", "text:m_head", "toolCalls"])
    }

    @Test func rbtOrderedMessagesRenderIdenticallyThroughTheDeclaredPath() throws {
        // [thinking, text, tool] already is RBT: the declared path must keep
        // the same blocks and ids as the fallback it replaces.
        func items(origin: String) throws -> [V2TimelineItem] {
            [
                try thinking("th_1", order: 1, text: "think", native: "msg_3", index: 0, origin: origin),
                try body("m_1", order: 2, text: "answer", native: "msg_3", index: 1, origin: origin),
                try tool("toolu_3", order: 3, native: "msg_3", index: 2, origin: origin),
            ]
        }
        let declared = CodeMessageBuilder.rows(for: try items(origin: "message"), profile: .claudeCode)
        let rbt = CodeMessageBuilder.rows(for: try items(origin: "legacy"), profile: .claudeCode)
        #expect(declared.count == 1)
        #expect(rbt.count == 1)
        #expect(declared[0].blocks.map(descriptor) == ["reasoning:th_1", "text:m_1", "toolCalls"])
        #expect(declared[0].blocks.map(descriptor) == rbt[0].blocks.map(descriptor))
    }

    @Test func consecutiveRunsStillMergeInTheDeclaredPath() throws {
        // One message row holding a lead-in text, two consecutive thinking
        // blocks (merged into one reasoning block), two consecutive tool calls
        // (one toolCalls block) and a trailing text.
        let items = [
            try body("m_1", order: 1, text: "lead", native: "msg_4", index: 0),
            try thinking("th_1", order: 2, text: "one", native: "msg_4", index: 1),
            try thinking("th_2", order: 3, text: "two", native: "msg_4", index: 2),
            try tool("toolu_4", order: 4, native: "msg_4", index: 3),
            try tool("toolu_5", order: 5, name: "Grep", native: "msg_4", index: 4),
            try body("m_4", order: 6, text: "done", native: "msg_4", index: 5),
        ]
        let rows = CodeMessageBuilder.rows(for: items, profile: .claudeCode)
        #expect(rows.count == 1)
        #expect(rows[0].blocks.map(descriptor) == ["text:m_1", "reasoning:th_1", "toolCalls", "text:m_4"])
        if case let .reasoning(_, text, _, sourceIDs) = rows[0].blocks[1] {
            #expect(text == "one\n\ntwo")
            #expect(sourceIDs == ["th_1", "th_2"])
        } else {
            Issue.record("expected one merged reasoning block")
        }
    }

    @Test func groupKeyPrefersTheNativeMessageIdThenTheItemId() throws {
        let nativeItem = try body("m_1", order: 1, text: "x", native: "msg_1", index: 0)
        #expect(CodeMessageBuilder.groupKey(for: nativeItem) == "msg_1")

        let legacyItem = try TestFixtures.item(
            "m_legacy", type: "message", role: "assistant", order: 1,
            content: ["text": "x"]
        )
        #expect(CodeMessageBuilder.groupKey(for: legacyItem) == nil)

        let itemIDOnly = try TestFixtures.item(
            "m_item", type: "message", role: "assistant", order: 1,
            source: ["itemId": "native-item-1"],
            content: ["text": "x"]
        )
        #expect(CodeMessageBuilder.groupKey(for: itemIDOnly) == "native-item-1")
    }

    @Test func chatGroupingFoldsConsecutiveBodyRowsOfOneMessage() throws {
        let items = [
            try body("m_1", order: 1, text: "one", native: "msg_1", index: 0),
            try body("m_2", order: 2, text: "two", native: "msg_1", index: 1),
            try tool("toolu_1", order: 3, native: "msg_1", index: 2),
            try body("m_3", order: 4, text: "three", native: "msg_1", index: 3),
        ]
        let units = TimelineChatGrouping.units(items: items, profile: .claudeCode, interactionTargets: [])
        #expect(units.map(\.rowIDs) == [["m_1", "m_2"], ["toolu_1"], ["m_3"]])
    }
}
