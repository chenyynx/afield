import Foundation

/// Position lookups over a timeline window whose displayed order may differ
/// from the server's `(orderSeq, id)` order.
///
/// The presentation freezes displayed positions (`TimelineDisplayOrder`), so
/// the first/last array element is NOT necessarily the oldest/newest row by
/// transcript position. Every consumer that means "newest" or "oldest" must
/// ask here instead of reading an array edge. With the display-order freeze
/// off the window is `(orderSeq, id)`-sorted, so these answers match the array
/// edges and the rollback path is unchanged.
///
/// `orderSeq` is the placement key, never approximated from `updatedSeq` (see
/// `V2TimelineItem`); ties on `orderSeq` break on `id`, the same key the
/// projection uses. The server's history cursor is not this key: it pages by
/// `order_seq < before_order_seq`.
nonisolated enum TimelineRowOrder {
    typealias Key = (Int, V2TimelineItemID)

    static func key(of item: V2TimelineItem) -> Key {
        (item.orderSeq, item.id)
    }

    @MainActor
    static func key(of row: ChatTimelineRowModel) -> Key {
        (row.snapshot.orderSeq, row.snapshot.id)
    }

    /// The newest row (largest `(orderSeq, id)`) satisfying `predicate`.
    static func newest(
        _ items: [V2TimelineItem],
        where predicate: (V2TimelineItem) -> Bool = { _ in true }
    ) -> V2TimelineItem? {
        var best: V2TimelineItem?
        var bestKey: Key?
        for item in items where predicate(item) {
            let candidate = key(of: item)
            if let bestKey, candidate <= bestKey { continue }
            best = item
            bestKey = candidate
        }
        return best
    }

    /// The oldest row (smallest `(orderSeq, id)`) satisfying `predicate`.
    static func oldest(
        _ items: [V2TimelineItem],
        where predicate: (V2TimelineItem) -> Bool = { _ in true }
    ) -> V2TimelineItem? {
        var best: V2TimelineItem?
        var bestKey: Key?
        for item in items where predicate(item) {
            let candidate = key(of: item)
            if let bestKey, candidate >= bestKey { continue }
            best = item
            bestKey = candidate
        }
        return best
    }

    @MainActor
    static func newest(
        _ rows: [ChatTimelineRowModel],
        where predicate: (ChatTimelineRowModel) -> Bool = { _ in true }
    ) -> ChatTimelineRowModel? {
        var best: ChatTimelineRowModel?
        var bestKey: Key?
        for row in rows where predicate(row) {
            let candidate = key(of: row)
            if let bestKey, candidate <= bestKey { continue }
            best = row
            bestKey = candidate
        }
        return best
    }

    @MainActor
    static func oldest(
        _ rows: [ChatTimelineRowModel],
        where predicate: (ChatTimelineRowModel) -> Bool = { _ in true }
    ) -> ChatTimelineRowModel? {
        var best: ChatTimelineRowModel?
        var bestKey: Key?
        for row in rows where predicate(row) {
            let candidate = key(of: row)
            if let bestKey, candidate >= bestKey { continue }
            best = row
            bestKey = candidate
        }
        return best
    }

    /// The window in descending transcript order (newest first), for scans
    /// that walk back from the live edge and `break` at a boundary. An array
    /// that is already ascending takes the O(n) reverse path; only a frozen
    /// display order that genuinely diverged pays for the sort.
    static func newestFirst(_ items: [V2TimelineItem]) -> [V2TimelineItem] {
        guard items.count > 1 else { return items }
        if isAscending(items) { return Array(items.reversed()) }
        return items.sorted { key(of: $0) > key(of: $1) }
    }

    @MainActor
    static func newestFirst(_ rows: [ChatTimelineRowModel]) -> [ChatTimelineRowModel] {
        guard rows.count > 1 else { return rows }
        if isAscending(rows) { return Array(rows.reversed()) }
        return rows.sorted { key(of: $0) > key(of: $1) }
    }

    private static func isAscending(_ items: [V2TimelineItem]) -> Bool {
        var previous = key(of: items[0])
        for item in items.dropFirst() {
            let next = key(of: item)
            if next < previous { return false }
            previous = next
        }
        return true
    }

    @MainActor
    private static func isAscending(_ rows: [ChatTimelineRowModel]) -> Bool {
        var previous = key(of: rows[0])
        for row in rows.dropFirst() {
            let next = key(of: row)
            if next < previous { return false }
            previous = next
        }
        return true
    }
}
