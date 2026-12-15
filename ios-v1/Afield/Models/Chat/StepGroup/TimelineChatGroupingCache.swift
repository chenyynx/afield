import Foundation
import AfieldData

/// Incremental front end for `TimelineChatGrouping.units`.
///
/// A stream tick replaces only the tail of the wire rows, yet the chat profile
/// re-grouped the whole timeline on every refresh — `adapter.group` was
/// 3.8 ms of the 7.1 ms `adapter.refresh` on the 2026-11-08 device probe. The
/// cache keeps the previous input, one cheap fingerprint per row and the units
/// they produced. When the input differs only in a suffix it reuses the
/// prefix's units and re-groups from the unit that contains the first changed
/// row (and, for an Agent card whose join looks ahead, the step run that can
/// merge with or split from it); anything it cannot prove safe falls back to a
/// full rebuild.
///
/// The contract is equivalence: for every input the returned units must equal
/// `TimelineChatGrouping.units` field for field, with the same
/// `preserveInputOrder` mode. `TimelineChatGroupingCacheTests` compares the two
/// over random sequences and mutations; that test is the guard against a
/// fingerprint that misses a grouping input.
nonisolated struct TimelineChatGroupingCache {
    /// Every `V2TimelineItem` field the grouping and a step unit's payload
    /// read. `raw` is deliberately not compared: the wire tree is large and
    /// `contentHash`/`revision`/`updatedSeq` already move whenever the payload
    /// does — with one protocol exception, the deferred summary row, which is
    /// why `contentDeferred` is in the fingerprint.
    private nonisolated struct RowFingerprint: Hashable {
        let id: String
        let orderSeq: Int
        let type: V2TimelineItemType
        let role: V2MessageRole?
        let turnID: V2TurnID?
        let status: V2TimelineItemStatus
        let revision: Int
        let updatedSeq: Int
        let contentHash: String
        let displayText: String
        let contentKind: String?
        let parentItemID: String?
        let nativeMessageID: String?
        let sourceItemID: String?
        /// The deferred window's summary rows keep the complete row's
        /// `revision`/`updatedSeq`/`contentHash` on purpose
        /// (`server/…/timeline_store.py` `build_stub_content`), so they are
        /// the one wire shape where the payload changes while every other
        /// fingerprinted field stays equal. Without this flag the full row
        /// that replaces a stub after a tap looks like "same input" and the
        /// cached step payload (Write verb, Edit diff stat, truncated
        /// command) stays stale forever.
        let contentDeferred: Bool

        init(_ item: V2TimelineItem) {
            id = item.id
            orderSeq = item.orderSeq
            type = item.type
            role = item.role
            turnID = item.turnId
            status = item.status
            revision = item.revision
            updatedSeq = item.updatedSeq
            contentHash = item.contentHash
            displayText = item.displayText
            contentKind = item.raw["content"]?["kind"]?.stringValue
            parentItemID = TimelineText.first(item.raw["content"]?["parentItemId"])
            nativeMessageID = TimelineText.first(item.source["nativeMessageId"])
            sourceItemID = TimelineText.first(item.source["itemId"])
            contentDeferred = item.isDeferred
        }
    }

    private var profile: CodeRuntimeProfile?
    private var cwd: String?
    private var interactionTargets: Set<String> = []
    /// The subset of `interactionTargets` that still needs a standalone row
    /// (non-blocking, inline cards). Session-blocking cards are docked, so
    /// their rows merge into the running step group (pp 2026-11-16).
    private var standaloneTargets: Set<String> = []
    private var rows: [V2TimelineItem] = []
    private var fingerprints: [RowFingerprint] = []
    private var units: [TimelineChatUnit] = []
    /// row id → index of the unit that renders it. Sub-agent children and the
    /// loser of a duplicate id are absent, exactly as in the grouping pass.
    private var rowUnitIndex: [String: Int] = [:]
    private var hasInput = false
    /// How many leading units of the last returned array were carried over
    /// unchanged from the previous call: `unitIndex` on an incremental merge,
    /// the whole array when the input was identical, `0` after a rebuild.
    ///
    /// The prefix is literally the previous array's prefix, so a caller that
    /// built per-unit values last time may reuse them — this is what lets the
    /// adapter skip `CodeMessageBuilder.rows` for unchanged messages.
    private(set) var reusableUnitCount = 0

    /// Ids of the last input, kept only while that input had no duplicate
    /// ids; the frozen-prefix path updates it in place.
    private var inputIDs: Set<String> = []
    /// Whether the last input arrived already in wire order — the sorted
    /// path's proof that `rows` is the input itself and a caller's frozen
    /// prefix indexes it directly. Preserve mode tracks its own flag.
    private var inputWasSorted = false
    /// Whether the last call grouped in the caller's input order. The mode is
    /// part of the grouping function, so a mode change is never a reusable
    /// prefix: the stored units came from the other order.
    private var inputPreservedOrder = false
    private var inputHadDuplicates = false
    /// How many leading rows the last call took from the frozen-prefix hint
    /// without fingerprinting them; `0` when it scanned the whole input.
    /// Diagnostics and tests only.
    private(set) var lastFrozenRows = 0

    /// Whether a previous call fed this cache. A cache handed to a new
    /// adapter (`TimelineChatGroupingCacheStore`) is "seeded" when true.
    var hasPriorInput: Bool { hasInput }

    /// Row count of the previous call's input (diagnostics and tests).
    var priorRowCount: Int { rows.count }

    /// - Parameter frozenPrefix: the caller's promise that
    ///   `items[0..<frozenPrefix]` is exactly the previous call's
    ///   `items[0..<frozenPrefix]` (same values, same order). The adapter
    ///   proves it with `TimelineRowPrefixTracker`. Those rows are not
    ///   fingerprinted, sort-checked or id-checked again, so a stream tick on
    ///   a 3,000-row window only pays for its changed tail. The result is the
    ///   same as without the hint; a hint the cache cannot use (the previous
    ///   input was unsorted or had duplicates) falls back to the full scan.
    /// - Parameter preserveInputOrder: group `items` in the order given (the
    ///   presentation's frozen display order) instead of sorting by `orderSeq`.
    ///   The frozen-prefix promise is about *input positions*, not wire order,
    ///   so in this mode the prefix is reusable without a wire-order proof:
    ///   the cache only has to prove the prefix rows did not change, and the
    ///   previous call grouped the same mode over the same order. Switching
    ///   the mode is a rebuild — the stored units came from the other order.
    mutating func units(items: [V2TimelineItem],
                        profile: CodeRuntimeProfile,
                        interactionTargets: Set<String>,
                        standaloneTargets: Set<String>? = nil,
                        cwd: String? = nil,
                        frozenPrefix: Int = 0,
                        preserveInputOrder: Bool = false) -> [TimelineChatUnit] {
        let standalone = standaloneTargets ?? interactionTargets
        let inputsMatch = hasInput
            && self.profile == profile
            && self.cwd == cwd
            && self.interactionTargets == interactionTargets
            && self.standaloneTargets == standalone
            && self.inputPreservedOrder == preserveInputOrder
        let frozen = min(frozenPrefix, items.count, rows.count)
        if inputsMatch, frozen > 0, !inputHadDuplicates,
           preserveInputOrder || inputWasSorted,
           let result = frozenPrefixUnits(items: items, frozen: frozen,
                                          profile: profile,
                                          interactionTargets: interactionTargets,
                                          standaloneTargets: standalone, cwd: cwd,
                                          preserveInputOrder: preserveInputOrder) {
            return result
        }
        lastFrozenRows = 0
        // The repository keeps the window in wire order. A stream tick appends
        // or rewrites the tail, so the input is already sorted in the common
        // case; a monotonic scan is cheaper than sorting ~1,700 rows on every
        // refresh. In preserve mode the caller's order *is* the grouping order:
        // no sort and no check, because wire order is not the truth there.
        var alreadySorted = true
        if !preserveInputOrder, items.count > 1 {
            for index in 1..<items.count where TimelineChatGrouping.wireOrder(items[index], items[index - 1]) {
                alreadySorted = false
                break
            }
        }
        let ordered: [V2TimelineItem]
        if preserveInputOrder || alreadySorted {
            ordered = items
        } else {
            ordered = items.sorted(by: TimelineChatGrouping.wireOrder)
        }
        var fingerprints: [RowFingerprint] = []
        fingerprints.reserveCapacity(ordered.count)
        var seen = Set<String>()
        seen.reserveCapacity(ordered.count)
        var hasDuplicates = false
        for item in ordered {
            fingerprints.append(RowFingerprint(item))
            if !seen.insert(item.id).inserted { hasDuplicates = true }
        }
        // Preserve mode never checked wire order, so it must not claim it.
        inputWasSorted = preserveInputOrder ? false : alreadySorted
        inputPreservedOrder = preserveInputOrder
        inputHadDuplicates = hasDuplicates
        inputIDs = hasDuplicates ? [] : seen
        // Duplicate ids keep the first occurrence. Reusing a prefix would hide
        // whether the prefix already consumed the id, so duplicates rebuild.
        guard inputsMatch, !hasDuplicates else {
            return rebuild(ordered, fingerprints: fingerprints,
                           profile: profile, interactionTargets: interactionTargets,
                           standaloneTargets: standalone, cwd: cwd,
                           preserveInputOrder: preserveInputOrder)
        }
        let old = self.fingerprints
        let common = min(old.count, fingerprints.count)
        var firstDiff = 0
        while firstDiff < common, old[firstDiff] == fingerprints[firstDiff] {
            firstDiff += 1
        }
        return merge(ordered: ordered, fingerprints: fingerprints, firstDiff: firstDiff,
                     profile: profile, interactionTargets: interactionTargets,
                     standaloneTargets: standalone, cwd: cwd,
                     preserveInputOrder: preserveInputOrder)
    }

    /// The frozen-prefix path: only `items[frozen...]` is fingerprinted and
    /// checked. Returns nil when the tail breaks an assumption the prefix
    /// relies on (out of wire order, a duplicate id); the caller then runs
    /// the full scan, which handles both. In preserve mode there is no wire
    /// order to hold: the prefix promise is positional, and the mode is part
    /// of `inputsMatch`, so the previous units were built from this same order.
    private mutating func frozenPrefixUnits(items: [V2TimelineItem],
                                            frozen: Int,
                                            profile: CodeRuntimeProfile,
                                            interactionTargets: Set<String>,
                                            standaloneTargets: Set<String>,
                                            cwd: String?,
                                            preserveInputOrder: Bool) -> [TimelineChatUnit]? {
        // Sorted mode: the previous input was sorted, so its first `frozen`
        // rows (equal to these) are; only the tail and its boundary need the
        // order check. Preserve mode: the caller's order is authoritative and
        // the prefix is proven by position, so no wire-order gate applies.
        if !preserveInputOrder {
            let checkFrom = max(frozen, 1)
            if checkFrom < items.count {
                for index in checkFrom..<items.count
                where TimelineChatGrouping.wireOrder(items[index], items[index - 1]) {
                    return nil
                }
            }
        }
        // Id set: drop the previous tail's ids, add the new tail's. The
        // previous input had no duplicates, so every dropped id belonged to
        // the tail alone. Mutated in place (moved out first) so the
        // 3,000-entry set is never copied.
        var ids = Set<String>()
        swap(&ids, &inputIDs)
        for index in frozen..<rows.count { ids.remove(rows[index].id) }
        for index in frozen..<items.count where !ids.insert(items[index].id).inserted {
            // A duplicate: the full scan rebuilds and resets the id set.
            return nil
        }
        var tail: [RowFingerprint] = []
        tail.reserveCapacity(items.count - frozen)
        for index in frozen..<items.count { tail.append(RowFingerprint(items[index])) }
        var firstDiff = frozen
        while firstDiff - frozen < tail.count, firstDiff < fingerprints.count,
              fingerprints[firstDiff] == tail[firstDiff - frozen] {
            firstDiff += 1
        }
        var nextFingerprints: [RowFingerprint] = []
        swap(&nextFingerprints, &self.fingerprints)
        nextFingerprints.removeSubrange(frozen...)
        nextFingerprints.append(contentsOf: tail)
        inputIDs = ids
        // `inputWasSorted` only means "the stored rows are in the caller's
        // input order, so a positional prefix indexes them directly" in the
        // sorted path; preserve mode is tracked separately.
        inputWasSorted = !preserveInputOrder
        inputPreservedOrder = preserveInputOrder
        inputHadDuplicates = false
        lastFrozenRows = frozen
        return merge(ordered: items, fingerprints: nextFingerprints, firstDiff: firstDiff,
                     profile: profile, interactionTargets: interactionTargets,
                     standaloneTargets: standaloneTargets, cwd: cwd,
                     preserveInputOrder: preserveInputOrder)
    }

    /// Re-groups from the unit that holds the first changed row. `self.rows`
    /// and `self.fingerprints` must still describe the previous input (the
    /// frozen path has moved `fingerprints` out; it only reads `rows`).
    ///
    /// `ordered` is the current call's row array in its grouping order — wire
    /// order by default, the caller's (display) order in preserve mode.
    private mutating func merge(ordered: [V2TimelineItem],
                                fingerprints: [RowFingerprint],
                                firstDiff: Int,
                                profile: CodeRuntimeProfile,
                                interactionTargets: Set<String>,
                                standaloneTargets standalone: Set<String>,
                                cwd: String?,
                                preserveInputOrder: Bool) -> [TimelineChatUnit] {
        if firstDiff == rows.count, firstDiff == fingerprints.count {
            // Same input, new array: keep the units, refresh the stored copy.
            self.rows = ordered
            self.fingerprints = fingerprints
            reusableUnitCount = units.count
            return self.units
        }
        // The changed row can merge into the unit before it (a new tool row
        // extends a step group, a new body row extends a message), so rebuild
        // from the unit that renders the first unchanged predecessor. An
        // Agent card can need one more unit: its join is a lookahead, so a row
        // arriving after a cached card can retroactively merge that card's
        // unit into the step run before it. Without a predecessor (change at
        // the head) or a boundary row that still exists in the new input,
        // rebuild everything.
        guard firstDiff > 0,
              let unitIndex = unitIndex(beforeOldRow: firstDiff) else {
            return rebuild(ordered, fingerprints: fingerprints,
                           profile: profile, interactionTargets: interactionTargets,
                           standaloneTargets: standalone, cwd: cwd,
                           preserveInputOrder: preserveInputOrder)
        }
        let regroupUnit = unitToRegroup(from: unitIndex, firstDiff: firstDiff,
                                        in: ordered, standalone: standalone)
        guard let boundaryID = units[regroupUnit].rowIDs.first,
              let start = ordered.firstIndex(where: { $0.id == boundaryID }) else {
            return rebuild(ordered, fingerprints: fingerprints,
                           profile: profile, interactionTargets: interactionTargets,
                           standaloneTargets: standalone, cwd: cwd,
                           preserveInputOrder: preserveInputOrder)
        }
        // The grouping pass carries the declared turn across rows and flushes
        // on a change; a suffix pass cannot rediscover the turns that were
        // declared before `start`, so seed the cursor. Without it the first
        // turn declaration inside the tail looks like the initial one and the
        // step/message it should close stays merged (the differential test
        // caught exactly that: `msg(m4)` gained the next turn's rows).
        // `turnContext` scans the same array the group will scan, so in
        // preserve mode it reads the frozen display order, not wire order.
        let tailUnits = TimelineChatGrouping.units(
            items: Array(ordered[start...]),
            profile: profile,
            interactionTargets: interactionTargets,
            standaloneTargets: standalone,
            cwd: cwd,
            startingTurnID: TimelineChatGrouping.turnContext(
                before: start, in: ordered, standaloneTargets: standalone),
            preserveInputOrder: preserveInputOrder)
        // Only the replaced tail moves in the row→unit index. Rebuilding the
        // whole index here walked all ~1,700 rows on every stream tick.
        // Moved out, not copied: a `var` copy of the stored dictionary
        // duplicated all ~3,000 entries on the first mutation.
        let removedUnits = units[regroupUnit...]
        var nextRowUnitIndex: [String: Int] = [:]
        swap(&nextRowUnitIndex, &rowUnitIndex)
        for (offset, unit) in removedUnits.enumerated() {
            let removedIndex = regroupUnit + offset
            for rowID in unit.rowIDs where nextRowUnitIndex[rowID] == removedIndex {
                nextRowUnitIndex.removeValue(forKey: rowID)
            }
        }
        let merged = Array(units[0..<regroupUnit]) + tailUnits
        for (offset, unit) in tailUnits.enumerated() {
            let newIndex = regroupUnit + offset
            for rowID in unit.rowIDs where nextRowUnitIndex[rowID] == nil {
                nextRowUnitIndex[rowID] = newIndex
            }
        }
        self.rows = ordered
        self.fingerprints = fingerprints
        self.units = merged
        self.rowUnitIndex = nextRowUnitIndex
        reusableUnitCount = regroupUnit
        return merged
    }

    /// The unit the suffix re-grouping has to start at.
    ///
    /// The default is the unit that renders the row before the first change:
    /// a changed or appended step row extends the run in front of it. An Agent
    /// card needs one more look back. Whether the card joins the open run is
    /// decided by a lookahead (`nextDeclared` in `TimelineChatGrouping.units`),
    /// so a row arriving after a cached card can retroactively merge the card's
    /// unit into the step run before it (2026-12-07: `[r1, t1]`,
    /// `[r1, t1, card]`, `[r1, t1, card, r2]` left the cache with two units
    /// where the full pass keeps one).
    ///
    /// Only the last processed declaring row before `firstDiff` can flip:
    /// every earlier card has a declaring row at or before that one between it
    /// and the change, so its lookahead is unchanged. A *processed* declaring
    /// row in between pins that last row's lookahead too; a skipped one (a
    /// sub-agent child or a standalone interaction row) does not, because the
    /// lookahead skips it as well.
    private func unitToRegroup(from unitIndex: Int,
                               firstDiff: Int,
                               in sorted: [V2TimelineItem],
                               standalone: Set<String>) -> Int {
        guard let probe = lastProcessedDeclaringRow(before: firstDiff, in: sorted,
                                                    standalone: standalone),
              SubAgentProgress.isAgentCall(sorted[probe]),
              !hasDeclaredTurn(in: (probe + 1)..<firstDiff, of: sorted,
                               standalone: standalone),
              let cardUnit = rowUnitIndex[sorted[probe].id] else {
            return unitIndex
        }
        // The card's unit carries the run from its first row. When the card
        // starts that unit, a join stops the flush at the card, so the step
        // run in front of it becomes part of the same unit and must be
        // re-grouped from its head. A message or standalone unit before the
        // card still closes on its own, so only a step group is pulled in.
        if units[cardUnit].rowIDs.first == sorted[probe].id,
           cardUnit > 0,
           case .stepGroup = units[cardUnit - 1] {
            return min(unitIndex, cardUnit - 1)
        }
        return min(unitIndex, cardUnit)
    }

    /// Index of the last row before `index` the grouping's turn block reads.
    /// Sub-agent children and standalone interaction targets are skipped
    /// before it, exactly as in `TimelineChatGrouping.units`.
    private func lastProcessedDeclaringRow(before index: Int,
                                           in sorted: [V2TimelineItem],
                                           standalone: Set<String>) -> Int? {
        var probe = index - 1
        while probe >= 0 {
            let item = sorted[probe]
            let itemIndex = probe
            probe -= 1
            if TimelineChatGrouping.isSubAgentChildRow(item) { continue }
            if standalone.contains(item.id) { continue }
            if item.turnId != nil { return itemIndex }
        }
        return nil
    }

    /// Whether any row the grouping pass reads in `range` declares a turn.
    /// The card lookahead skips what the main loop `continue`s past (sub-agent
    /// children, standalone interaction rows), so a skipped declaring row
    /// cannot pin the card's join: the card's next processed declaring row may
    /// still be the changed row at `firstDiff`. Counting skipped rows here
    /// leaves the card's unit split from the run in front of it even though
    /// the pass joins them (D-5 again, on the cache path).
    ///
    /// Repeat ids are not resolved: an input with duplicates rebuilds
    /// (`units(items:…)`), so a merge never sees one.
    private func hasDeclaredTurn(in range: Range<Int>,
                                 of sorted: [V2TimelineItem],
                                 standalone: Set<String>) -> Bool {
        for index in range
        where !TimelineChatGrouping.isSubAgentChildRow(sorted[index])
            && !standalone.contains(sorted[index].id)
            && sorted[index].turnId != nil {
            return true
        }
        return false
    }

    /// The unit that renders the row just before `rowIndex` in the previous
    /// input. Rows the grouping dropped (sub-agent children, duplicate losers)
    /// are skipped so the boundary still names a real unit.
    private func unitIndex(beforeOldRow rowIndex: Int) -> Int? {
        var probe = rowIndex - 1
        while probe >= 0 {
            if let unit = rowUnitIndex[rows[probe].id] { return unit }
            probe -= 1
        }
        return nil
    }

    private mutating func rebuild(_ ordered: [V2TimelineItem],
                                  fingerprints: [RowFingerprint],
                                  profile: CodeRuntimeProfile,
                                  interactionTargets: Set<String>,
                                  standaloneTargets: Set<String>,
                                  cwd: String?,
                                  preserveInputOrder: Bool) -> [TimelineChatUnit] {
        let rebuilt = TimelineChatGrouping.units(
            items: ordered, profile: profile,
            interactionTargets: interactionTargets,
            standaloneTargets: standaloneTargets, cwd: cwd,
            preserveInputOrder: preserveInputOrder)
        self.profile = profile
        self.cwd = cwd
        self.interactionTargets = interactionTargets
        self.standaloneTargets = standaloneTargets
        self.rows = ordered
        self.fingerprints = fingerprints
        self.units = rebuilt
        self.hasInput = true
        self.reusableUnitCount = 0
        rebuildRowUnitIndex()
        return rebuilt
    }

    private mutating func rebuildRowUnitIndex() {
        var index: [String: Int] = [:]
        index.reserveCapacity(rows.count)
        for (unitIndex, unit) in units.enumerated() {
            for rowID in unit.rowIDs where index[rowID] == nil {
                index[rowID] = unitIndex
            }
        }
        rowUnitIndex = index
    }
}
