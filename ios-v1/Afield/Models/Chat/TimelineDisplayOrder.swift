import Foundation

/// The displayed order of timeline rows, frozen between rebases.
///
/// `orderSeq` is the server's placement key for rows the client has not shown
/// yet. A row that is already on screen must not move because the server
/// repacked or re-placed it: text sliding under the reader's eye (and the
/// viewport re-anchor that follows) is worse than showing a stale position
/// until the next deliberate rebase.
///
/// `arrange` keeps every displayed id in its old relative order, drops ids the
/// incoming window no longer carries, and slots genuinely new ids next to the
/// row they followed in the incoming (server) order. A trailing run of new ids
/// that starts beyond every kept row's `orderSeq` goes to the display tail
/// instead of anchoring mid-list: the server moves a repacked row's `orderSeq`
/// to the end, and anchoring after its old display slot would drop the new
/// tail above rows the reader already has.
///
/// The only rebase is a new projection `epoch` (session open, an explicit
/// refresh, a reconnect/refetch hydration, a complete `timeline.snapshot` /
/// timeline replace, a disjoint latest page, a recovery rebuild): it seeds the
/// order wholesale from the incoming rows.
nonisolated struct TimelineDisplayOrder {
    /// The displayed ids, in presentation order. Always the order of the last
    /// array `arrange` returned.
    private(set) var ids: [V2TimelineItemID] = []
    /// The projection display epoch this order was seeded from. `nil` until a
    /// caller supplies one (the opening stages rows without an epoch).
    private(set) var epoch: Int?
    /// Incremented once per seeding call, so a caller can tell a rebase from a
    /// merge without duplicating `arrange`'s seed rule.
    private(set) var seedCount = 0
    private var hasSeeded = false

    init() {
        epoch = nil
    }

    /// Reconciles the incoming window with the displayed order.
    ///
    /// - Seed (first call, or `epoch` present and different from the seeded
    ///   one): adopt `incoming` order exactly.
    /// - Merge: keep displayed ids in their old relative order, drop absent
    ///   ids, and place new ids after the element they followed in incoming
    ///   order (or at the head when they had none). A trailing run made only
    ///   of new ids whose first `orderSeq` exceeds every kept row's goes to
    ///   the display tail, in incoming order.
    ///
    /// The merge is O(n) when no id is new and O(n log n) otherwise.
    mutating func arrange(_ incoming: [V2TimelineItem], epoch: Int? = nil) -> [V2TimelineItem] {
        // One value per id: a repeated id keeps its first position and its
        // newest value, so a malformed window can never produce duplicates.
        var itemsByID: [V2TimelineItemID: V2TimelineItem] = [:]
        var incomingIDs: [V2TimelineItemID] = []
        incomingIDs.reserveCapacity(incoming.count)
        for item in incoming {
            if itemsByID.updateValue(item, forKey: item.id) == nil {
                incomingIDs.append(item.id)
            }
        }

        if !hasSeeded || (epoch != nil && epoch != self.epoch) {
            hasSeeded = true
            self.epoch = epoch
            ids = incomingIDs
            seedCount &+= 1
            return incomingIDs.compactMap { itemsByID[$0] }
        }

        var oldIndex: [V2TimelineItemID: Int] = [:]
        oldIndex.reserveCapacity(ids.count)
        for (index, id) in ids.enumerated() where oldIndex[id] == nil {
            oldIndex[id] = index
        }
        let incomingSet = Set(incomingIDs)
        let hasNewRows = incomingIDs.contains { oldIndex[$0] == nil }

        if !hasNewRows {
            var kept: [V2TimelineItemID] = []
            kept.reserveCapacity(ids.count)
            for id in ids where incomingSet.contains(id) { kept.append(id) }
            ids = kept
            return kept.compactMap { itemsByID[$0] }
        }

        // A trailing run of new ids that starts past every kept row's server
        // position belongs at the display tail. Anchoring it after its
        // predecessor would put it above a displayed row whose kept neighbour
        // was repacked to the end (the server moved that neighbour's
        // `orderSeq`, not its display slot).
        var tailRunStart = incomingIDs.count
        while tailRunStart > 0, oldIndex[incomingIDs[tailRunStart - 1]] == nil {
            tailRunStart -= 1
        }
        var promotesTailRun = false
        if tailRunStart < incomingIDs.count,
           let firstTailOrder = itemsByID[incomingIDs[tailRunStart]]?.orderSeq {
            var maxKeptOrder: Int?
            for id in incomingIDs[..<tailRunStart] where oldIndex[id] != nil {
                guard let order = itemsByID[id]?.orderSeq else { continue }
                maxKeptOrder = max(maxKeptOrder ?? order, order)
            }
            promotesTailRun = maxKeptOrder.map { firstTailOrder > $0 } ?? true
        }

        // (anchor, sub) is the placement key: a kept row anchors on its own
        // old index with sub 0; a new row anchors on the kept index of the
        // element it followed in incoming order, with a rising sub for runs
        // of new rows. Ties (a new row directly after its kept anchor) keep
        // the incoming order, which is the order the rows arrived in. A
        // promoted tail run anchors one past the last displayed index so it
        // follows every kept row.
        var placed: [(id: V2TimelineItemID, incomingIndex: Int, anchor: Int, sub: Int)] = []
        placed.reserveCapacity(incomingIDs.count)
        var anchor = -1
        var sub = 0
        var tailSub = 0
        for (incomingIndex, id) in incomingIDs.enumerated() {
            if let index = oldIndex[id] {
                placed.append((id, incomingIndex, index, 0))
                anchor = index
            } else if promotesTailRun, incomingIndex >= tailRunStart {
                placed.append((id, incomingIndex, ids.count, tailSub))
                tailSub += 1
            } else {
                placed.append((id, incomingIndex, anchor, sub))
                sub += 1
            }
        }
        placed.sort { lhs, rhs in
            if lhs.anchor != rhs.anchor { return lhs.anchor < rhs.anchor }
            if lhs.sub != rhs.sub { return lhs.sub < rhs.sub }
            return lhs.incomingIndex < rhs.incomingIndex
        }
        ids = placed.map { $0.id }
        return ids.compactMap { itemsByID[$0] }
    }
}

/// Kill switch for the frozen display order: `defaults write <bundle>
/// afield.timeline.displayOrder -bool NO` restores the old sort-every-update path.
nonisolated enum TimelineDisplayOrderPreference {
    static let defaultsKey = "afield.timeline.displayOrder"

    static var enabled: Bool {
        enabled(in: .standard)
    }

    /// The kill switch against an explicit store. Production reads
    /// `UserDefaults.standard`; tests pass a dedicated suite so flipping the
    /// key cannot race another parallel test's presentation reads.
    static func enabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: defaultsKey) as? Bool ?? true
    }
}
