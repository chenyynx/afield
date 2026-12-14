import Foundation

/// Decides whether the open outline panel must rebuild its rows.
///
/// The timeline republishes its array only when rows appear, leave or reorder:
/// a streamed token or a status flip updates the existing row's value in
/// place (`V2TimelineItemModel.update`). Comparing row ids alone therefore
/// froze the panel on its first snapshot — a reply that started streaming
/// while the panel was open kept its first text and status, so the row stayed
/// "（回复进行中）" after the turn ended and search only ever saw the initial
/// text (2026-12-07).
///
/// The signature compares every field the entry builder reads, with one
/// deliberate exception: an arriving row contributes no text. While a row is
/// arriving the outline preview shows "（回复进行中）", not the text, and the
/// merged search corpus is the only consumer — rebuilding every entry on each
/// streaming tick is what made the sheet crawl (2026-11-21). The status flip
/// always reloads and captures the completed text, after which the row is
/// settled and any later text change is compared normally. Tool, reasoning
/// and subagent rows never enter the signature, so their churn never reloads
/// the sheet.
nonisolated enum ConversationOutlineRefresh {
    /// The outline-relevant projection of one timeline row. An equal signature
    /// means the entry builder would produce the same rows and previews, and
    /// no settled text (the search corpus) changed.
    nonisolated struct Row: Equatable {
        let id: V2TimelineItemID
        let orderSeq: Int
        let turnID: V2TurnID?
        let role: V2MessageRole
        let status: V2TimelineItemStatus
        /// Empty while the row is still arriving; see the type comment.
        let settledText: String
        let createdAt: String
        let attachmentCount: Int
    }

    /// Keeps only the rows the outline renders (main-conversation
    /// user/assistant messages) and projects each onto the fields that can
    /// change its entry. Array order is preserved: a reorder of outline rows
    /// changes the signature too.
    static func signature(of items: [V2TimelineItem]) -> [Row] {
        items.compactMap { item in
            guard ConversationOutlineEntryBuilder.isMainConversationMessage(item),
                  let role = item.role
            else { return nil }
            return Row(
                id: item.id,
                orderSeq: item.orderSeq,
                turnID: item.turnId,
                role: role,
                status: item.status,
                settledText: item.status.isActive ? "" : item.displayText,
                createdAt: item.createdAt,
                attachmentCount: ConversationOutlineEntryBuilder.attachmentCount(of: item)
            )
        }
    }

    /// Whether `next` would build a different outline — rows, settled text
    /// (the search corpus), order, arrival state or attachments — than
    /// `previous`.
    static func needsReload(previous: [V2TimelineItem], next: [V2TimelineItem]) -> Bool {
        signature(of: previous) != signature(of: next)
    }
}
