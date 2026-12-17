import Foundation
import AfieldData

/// One-line kill switch for the composer band and its Changes sheet. The
/// connector keeps publishing `lineStat` (harmless, ignored by non-readers);
/// flipping this back to false restores the pre-feature page exactly.
nonisolated enum TurnSummaryFeature {
    static let enabled = true
}

/// One settled turn's diff contribution, aggregated the way the official app
/// aggregates `DiffStatContribution`: one value per file-changing call,
/// failed calls and Write-updates skipped, unknown calls marked so the band
/// never prints a partial sum as if it were the turn's total.
///
/// Only the main agent's rows are counted. Subagent child rows
/// (`content.parentItemId` non-nil) carry the turn id of the card's run, so
/// folding them in would retarget the band to the dispatching turn and let a
/// streaming child hide or grow it. The Changes sheet's `scope=turn` still
/// includes the same turn's child rows, so its numbers can differ from the
/// band by design.
nonisolated struct TurnDiffStat: Equatable, Sendable {
    let added: Int
    let removed: Int
    let fileCount: Int
    let uncountedFiles: Int
    /// The turn these numbers summarize. The Changes sheet opened from the
    /// band reads "本轮编辑" for exactly this turn, so the page never shows
    /// a different turn than the band did (the session metadata's
    /// `latestTurnId` can name a different turn than the window's newest
    /// main row after a reconnect).
    var turnId: V2TurnID? = nil

    var hasCounts: Bool { added > 0 || removed > 0 }
    /// False when at least one file-changing call could not be counted; the
    /// band then shows no numbers rather than a total that looks exact.
    var isComplete: Bool { uncountedFiles == 0 }
}

/// Whether the latest turn is proven settled. Kept separate from the scan so
/// the gate can be unit-tested without a chat model.
nonisolated enum TurnSummaryGate {
    /// Whether the latest turn may be presented as settled.
    ///
    /// `isWorking` is a client *operation* flag (send ack, option write), not
    /// "the agent's turn is running"; `isRunning` is the runtime fact. A state
    /// that is not fresh may still seal when its `updatedSeq` covers the
    /// newest row (the same coverage rule the turn footer uses); a window that
    /// knows it is behind (`hasNewerItems`) never seals.
    /// The session metadata names the last ended turn. A match with the
    /// newest row's turn is durable proof, independent of the runtime state
    /// read. A running/newer window still vetoes it.
    static func isDeclaredEnded(
        latestTurnId: V2TurnID?,
        newestTurnId: V2TurnID?,
        isRunning: Bool,
        hasNewerItems: Bool
    ) -> Bool {
        guard !isRunning, !hasNewerItems else { return false }
        guard let latestTurnId, let newestTurnId else { return false }
        return latestTurnId == newestTurnId
    }

    /// The user's own send retires the previous turn's band at the tap
    /// (pp 2026-12-06): before this the band waited for the runtime to report
    /// the new turn running, so it — and the 52 pt row it reserves — left
    /// only when the working row appeared, a second jump after the send's
    /// own. A non-steer send that is still sending or accepted, or the reply
    /// wait it opens (`awaitingReplyID`, cleared when the agent starts, a
    /// reply lands, or the write fails), holds the band off. Once the runtime
    /// reports the turn running, `isRunning` takes over with no gap; a failed
    /// or withdrawn send releases it, and the previous turn's band returns.
    static func isHeldBySend(submitting: Bool, awaitingReply: Bool) -> Bool {
        submitting || awaitingReply
    }

    /// Whether the latest turn may be presented as settled.
    ///
    /// `isRunning` is the runtime fact (a turn in flight); `latestTurnStatus`
    /// is the last ended turn's status from the session metadata. In the AAP
    /// data layer the runtime state's `updatedSeq` is the same window maximum
    /// as the newest row's sequence, so the old "state covers the newest row"
    /// watermark proved nothing — what proves the newest turn over is that a
    /// terminal turn exists and the runtime reports none in flight.
    static func isSettled(
        isRunning: Bool,
        hasNewerItems: Bool,
        stateExists: Bool,
        latestTurnStatus: V2TurnStatus?
    ) -> Bool {
        guard !isRunning, !hasNewerItems, stateExists else { return false }
        return latestTurnStatus?.isTerminal == true
    }
}

/// Reads the latest settled turn out of the timeline window.
///
/// The connector stamps `lineStat` on every `file_change` row it understands.
/// A row without one means either an older connector (no row has it → no
/// band) or a runtime gap inside a new session (some rows have it → the turn
/// is reported incomplete instead of silently undercounted).
nonisolated enum TurnChangesSummary {
    /// The band summarizes the main agent's turn only. Subagent child rows
    /// (Agent card children, `content.parentItemId` non-nil) carry the turn id
    /// of the run that dispatched the card; a background child's late row must
    /// not retarget the band, withhold it while running, or join its counts.
    static func isMainTurnRow(_ item: V2TimelineItem) -> Bool {
        SubAgentProgress.parentItemID(item) == nil
    }

    @MainActor
    static func stat(in rows: [ChatTimelineRowModel],
                     latestTurnId: V2TurnID?,
                     isSettled: Bool) -> TurnDiffStat? {
        stat(in: rows, latestTurnId: latestTurnId,
             newestTurnId: newestRowScan(in: rows).newestTurnId,
             isSettled: isSettled)
    }

    /// The same aggregation with the newest turn already resolved by the
    /// caller (`newestRowScan`), so the composer band pays one window scan
    /// instead of resolving the same row again here.
    @MainActor
    static func stat(in rows: [ChatTimelineRowModel],
                     latestTurnId: V2TurnID?,
                     newestTurnId: V2TurnID?,
                     isSettled: Bool) -> TurnDiffStat? {
        var scan = Scan(latestTurnId: latestTurnId,
                        newestTurnId: newestTurnId,
                        isSettled: isSettled)
        for row in rows { scan.consume(row.snapshot) }
        return scan.finish()
    }

    /// The two "newest row" facts the composer band's gates read, resolved in
    /// one window pass: the newest main row's `updatedSeq` and the newest
    /// declared turn id. Both ignore sub-agent child rows — a background
    /// child's late row carries the dispatch run's turn id, so it must not
    /// move either fact (see `isMainTurnRow`). The displayed order is frozen
    /// (`TimelineDisplayOrder`), so both mean the `(orderSeq, id)` maximum,
    /// never the last array element. `scanFacts.parentItemID` is the cached
    /// probe; decoding the raw JSON here ran on every body evaluation.
    @MainActor
    static func newestRowScan(in rows: [ChatTimelineRowModel])
        -> (newestMainSeq: Int, newestTurnId: V2TurnID?) {
        var newestMain: (key: TimelineRowOrder.Key, item: V2TimelineItem)?
        var newestTurn: (key: TimelineRowOrder.Key, turnId: V2TurnID)?
        for row in rows {
            let item = row.snapshot
            let key = (item.orderSeq, item.id)
            let isMain = row.scanFacts.parentItemID == nil
            if isMain, newestMain.map({ key > $0.key }) ?? true {
                newestMain = (key, item)
            }
            if isMain, let turnId = item.turnId, !turnId.isEmpty,
               newestTurn.map({ key > $0.key }) ?? true {
                newestTurn = (key, turnId)
            }
        }
        return (newestMain?.item.updatedSeq ?? 0, newestTurn?.turnId)
    }

    static func stat(in items: [V2TimelineItem],
                     latestTurnId: V2TurnID?,
                     isSettled: Bool) -> TurnDiffStat? {
        var scan = Scan(
            latestTurnId: latestTurnId,
            // Same main-row rule as `newestRowScan`: a child row's turn id is
            // the dispatch run's, never "the turn that just ended".
            newestTurnId: TimelineRowOrder.newest(items) {
                isMainTurnRow($0) && $0.turnId?.isEmpty == false
            }?.turnId,
            isSettled: isSettled)
        for item in items { scan.consume(item) }
        return scan.finish()
    }

    private struct Candidate {
        let turnId: V2TurnID?
        let item: V2TimelineItem
    }

    private struct Scan {
        let latestTurnId: V2TurnID?
        let isSettled: Bool
        /// The turn of the newest main row the window carries. The platform
        /// strips turn.start/turn.end from timeline windows, so this — not a
        /// boundary row — is how a runtime whose session metadata has no
        /// `latestTurnId` (DSH's `session.turnEnded` carries no id) still gets
        /// a scope. The displayed order is frozen (`TimelineDisplayOrder`),
        /// so the newest main row is the `(orderSeq, id)` maximum, never the
        /// last array element; the callers resolve it via `TimelineRowOrder`
        /// (`newestRowScan`). Child rows never supply it: their turn is the
        /// dispatch run's, not the run that wrote them.
        private let newestTurnId: V2TurnID?
        private var candidates: [Candidate] = []
        private var sawLineStat = false

        init(latestTurnId: V2TurnID?, newestTurnId: V2TurnID?, isSettled: Bool) {
            self.latestTurnId = latestTurnId
            self.newestTurnId = newestTurnId
            self.isSettled = isSettled
        }

        mutating func consume(_ item: V2TimelineItem) {
            // Child rows of a background agent keep arriving after the main
            // turn ends. They must not enter the candidate bucket or flip
            // `sawLineStat`; their edits belong to the dispatching run and
            // stay out of the band (see `TurnDiffStat`). The newest declared
            // turn is resolved up front (`newestRowScan`), which applies the
            // same main-row rule, so nothing here moves the target either.
            guard TurnChangesSummary.isMainTurnRow(item) else { return }
            guard item.content.raw["kind"]?.stringValue == "file_change" else {
                return
            }
            if lineStat(item) != nil {
                sawLineStat = true
            }
            candidates.append(Candidate(turnId: item.turnId, item: item))
        }

        func finish() -> TurnDiffStat? {
            guard isSettled, sawLineStat, !candidates.isEmpty else {
                return nil
            }
            // Prefer the window's newest turn over the session metadata: the
            // metadata can be one turn behind after an offline reconnect, and
            // showing that older turn's numbers as "this turn" is worse than
            // waiting one flush.
            guard let target = newestTurnId ?? latestTurnId else { return nil }
            let bucket = candidates.filter { $0.turnId == target }
            guard !bucket.isEmpty else { return nil }

            var added = 0
            var removed = 0
            var uncounted = 0
            var files: Set<String> = []

            for candidate in bucket {
                let item = candidate.item
                switch item.status {
                case .running, .pending, .waitingApproval, .unknown:
                    // The turn has not settled; showing now would freeze a
                    // number that is about to change.
                    return nil
                case .failed, .hidden:
                    continue
                case .done:
                    break
                case .cancelled, .interrupted:
                    collectFiles(item, into: &files)
                    uncounted += 1
                    continue
                }

                let stat = lineStat(item)
                collectFiles(item, into: &files)
                if stat?["skipped"]?.boolValue == true {
                    // Official `fileWriteKind == update` / failed-call skip:
                    // the file changed, but this call contributes no lines.
                    continue
                }
                if stat?["uncounted"]?.boolValue == true {
                    uncounted += 1
                    continue
                }
                let add = stat?["addedLineCount"]?.intValue
                    ?? stat?["added"]?.intValue
                let del = stat?["removedLineCount"]?.intValue
                    ?? stat?["removed"]?.intValue
                guard let add, let del else {
                    uncounted += 1
                    continue
                }
                added += max(0, add)
                removed += max(0, del)
            }

            guard !files.isEmpty else { return nil }
            let result = TurnDiffStat(added: added, removed: removed,
                                      fileCount: files.count,
                                      uncountedFiles: uncounted,
                                      turnId: target)
            if result.isComplete && !result.hasCounts { return nil }
            return result
        }

        /// The connector's normalized contribution, on the content itself or
        /// in the tool `output` object (the shape older readers used).
        private func lineStat(_ item: V2TimelineItem) -> [String: JSONValue]? {
            let content = item.content.raw
            return content["lineStat"]?.objectValue
                ?? content["output"]?["lineStat"]?.objectValue
        }

        private func collectFiles(_ item: V2TimelineItem,
                                  into files: inout Set<String>) {
            let content = item.content.raw
            var found = false
            if let path = content["path"]?.stringValue, !path.isEmpty {
                files.insert(path)
                found = true
            }
            for change in content["changes"]?.arrayValue ?? [] {
                if let path = change["path"]?.stringValue, !path.isEmpty {
                    files.insert(path)
                    found = true
                }
            }
            if !found { files.insert(item.id) }
        }
    }
}

extension SessionChatModel {
    /// The composer band's data.
    ///
    /// The settlement gate runs *before* the `flushRevision` read on purpose:
    /// a running turn never shows the band, so the chat page must not take a
    /// dependency on every streaming flush just to keep hiding it. Once the
    /// turn settles, the flush dependency is what lets the band appear when
    /// the last row turns `done` — and by then flushes are rare.
    var turnDiffStat: TurnDiffStat? {
        guard TurnSummaryFeature.enabled else { return nil }
        // M1 has no v1 Changes data source, so AAP sessions advertise no
        // Changes entry; the row-tool lineStat the band reads is not a branch
        // diff, and opening the sheet would fall back to legacy `/api/v2`.
        guard session.metadata?.changesSupported != false else { return nil }
        let submitting = session.pendingMessages.contains {
            ($0.delivery == .sending || $0.delivery == .accepted) && !$0.isSteer
        }
        guard !TurnSummaryGate.isHeldBySend(
            submitting: submitting,
            awaitingReply: session.awaitingReplyID != nil
        ) else { return nil }
        let state = session.runtime.state
        // Child rows of a background agent keep streaming after the main turn
        // ends; the footer's coverage rule excludes them, and this gate must
        // too or the band would stay hidden on every background-agent session.
        // The displayed order is frozen, so "newest" is the `(orderSeq, id)`
        // maximum, never the last array element. One scan resolves both the
        // main-row sequence and the newest main turn (child rows are skipped
        // inside it), memoised per published flush: the page body reads this
        // property up to three times.
        // Keep the observation dependency on the rows array: a window
        // replacement (disjoint latest page, recovery rebuild) must invalidate
        // this view even when the non-observed revision happens to be equal.
        // The array is only replaced when the order changes, so a streaming
        // tick does not re-evaluate the page body.
        _ = timeline.rows
        let scanRevision = timeline.flushRevisionUnobserved
        let scan: (newestMainSeq: Int, newestTurnId: V2TurnID?)
        if let memo = turnDiffScanMemo, memo.revision == scanRevision {
            scan = (memo.newestMainSeq, memo.newestTurnId)
        } else {
            scan = TurnChangesSummary.newestRowScan(in: timeline.rows)
            turnDiffScanMemo = (scanRevision, scan.newestMainSeq, scan.newestTurnId)
        }
        // The session metadata carries the last ended turn (id + status). If
        // its id matches the newest main row's turn, the turn is settled even
        // before the runtime state read returns; a cached open can lay the band
        // out in the first paint instead of waiting for that read. Child rows
        // are excluded here too: a late background child of an older turn must
        // not read as the newest turn.
        let latestTurnId = session.metadata?.latestTurnId
        let newestTurnId = scan.newestTurnId
        let declaredEnded = TurnSummaryGate.isDeclaredEnded(
            latestTurnId: latestTurnId,
            newestTurnId: newestTurnId,
            isRunning: isRunning,
            hasNewerItems: session.hasNewerItems
        )
        let settled = declaredEnded || TurnSummaryGate.isSettled(
            isRunning: isRunning,
            hasNewerItems: session.hasNewerItems,
            stateExists: state != nil,
            latestTurnStatus: session.metadata?.latestTurnStatus
        )
        guard settled else { return nil }
        _ = timeline.flushRevision
        return TurnChangesSummary.stat(in: timeline.rows,
                                       latestTurnId: latestTurnId,
                                       newestTurnId: newestTurnId,
                                       isSettled: true)
    }
}
