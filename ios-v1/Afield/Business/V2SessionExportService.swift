import Foundation
import AfieldData

extension V2SessionDetailService {
    /// Explicit export reads independently of the visible history window. A
    /// stopped cursor or interrupted read cannot masquerade as a complete export.
    func exportTimeline(sessionId: String) async throws -> SessionTimelineExport {
        if let aap {
            let result = try await aap.exportTimeline(sessionID: sessionId)
            return SessionTimelineExport(
                source: "remote",
                session: result.snapshot.session,
                items: result.items,
                notices: result.snapshot.notices,
                nextSeq: result.nextSeq,
                hasMore: result.hasMore,
                serverTime: result.snapshot.serverTime,
                incomplete: result.hasMore ? true : nil,
                incompleteReason: result.hasMore ? "aap_export_truncated" : nil
            )
        }
        // The export walks `timelineChanges` for complete rows. Deferring would
        // put summary rows in that feed, so the export's own window read stays
        // undeferred even though the visible window opts in.
        let snapshot = try await load(sessionId: sessionId, itemLimit: 1, deferActivity: false)
        try Task.checkCancellation()
        guard snapshot.session.id == sessionId else { throw V2ClientFailure(kind: .unavailable, message: String(localized: "会话数据不匹配，导出已停止。")) }
        var items: [String: V2TimelineItem] = [:]
        var after = 0
        var bytes = 0
        var previousPageHadMore = false
        var incompleteness: SessionExportPaginationGuard.Reason?
        while true {
            try Task.checkCancellation()
            let page = try await sessionAPI.timelineChanges(sessionId: sessionId, afterSeq: after, limit: SessionExportPaginationGuard.pageLimit)
            try Task.checkCancellation()
            guard page.sessionId == sessionId else { throw V2ClientFailure(kind: .unavailable, message: String(localized: "会话数据不匹配，导出已停止。")) }
            for item in page.items {
                guard item.sessionId == sessionId else { throw V2ClientFailure(kind: .unavailable, message: String(localized: "会话数据不匹配，导出已停止。")) }
                if let previous = items[item.id], previous.revision > item.revision { continue }
                items[item.id] = item
                bytes += item.raw.formattedJSON.utf8.count
            }
            guard items.count <= 100_000, bytes <= 64 * 1024 * 1024 else {
                throw V2ClientFailure(kind: .unavailable, message: String(localized: "会话数据过大，请在 Web 中导出。"))
            }
            let verdict = SessionExportPaginationGuard.verdict(
                sequenceNumbers: page.items.map(\.updatedSeq),
                pageLimit: SessionExportPaginationGuard.pageLimit,
                hasMore: page.hasMore,
                previousPageHadMore: previousPageHadMore,
                requestedAfterSeq: after)
            if incompleteness == nil { incompleteness = SessionExportPaginationGuard.reason(for: verdict) }
            switch verdict {
            case .endOfFeed, .emptyPageAfterHasMore:
                // An empty page after `hasMore` means the cursor stepped over
                // the rest of a same-sequence batch; the rows already read are
                // kept, but the export must say it is not complete.
                return SessionTimelineExport(source: "remote", session: snapshot.session, items: Array(items.values),
                    notices: snapshot.notices, nextSeq: page.nextSeq, hasMore: page.hasMore, serverTime: page.serverTime,
                    incomplete: incompleteness == nil ? nil : true, incompleteReason: incompleteness?.rawValue)
            case .stalled:
                throw V2ClientFailure(kind: .unavailable, message: String(localized: "服务器未返回下一页数据，导出已停止，请重试。"))
            case let .readMore(next), let .sameSequenceBatchCut(next):
                // A cut batch is reported incomplete at the end, but later
                // batches past the cut are still readable and worth keeping.
                after = next
                previousPageHadMore = page.hasMore
            }
        }
    }
}

/// Client-side safety net for the `changes` export cursor.
///
/// The server stamps every row of one snapshot batch with the same
/// `updated_seq` and pages that feed with `updated_seq > after` plus a plain
/// limit (server `timeline_store.list_since`). A cursor made of the page's
/// largest sequence therefore cannot address the remainder of a shared
/// sequence: the next read steps over the rows the page boundary cut. The
/// client cannot see those rows, so a full page whose tail shares one
/// sequence and still reports more is treated as a possible cut, and an empty
/// page after `hasMore` proves one. `page.nextSeq` is the session's current
/// sequence, not a composite cursor, and would skip even more.
nonisolated enum SessionExportPaginationGuard {
    /// The requested page size; the server caps `limit` at 500.
    static let pageLimit = 500

    /// Why an export cannot claim to hold every row.
    enum Reason: String, Equatable, Sendable {
        /// A same-`updated_seq` batch was cut by a full page; `afterSeq` cannot
        /// retrieve the rest.
        case sameSequenceBatchCrossesPageBoundary
        /// The server declared more rows and then returned none for the cursor,
        /// so a batch was stepped over.
        case emptyPageAfterHasMore
    }

    enum Verdict: Equatable {
        /// The server reports nothing past this page.
        case endOfFeed
        /// `hasMore` with a cursor that advances past every row on this page.
        case readMore(afterSeq: Int)
        /// A full page ended inside a shared `updated_seq`; more rows remain
        /// but the cursor may not be able to reach the rest of that batch.
        case sameSequenceBatchCut(afterSeq: Int)
        /// The previous page declared more rows, yet this page returned none.
        case emptyPageAfterHasMore
        /// `hasMore` without rows or without an advancing cursor.
        case stalled
    }

    static func verdict(
        sequenceNumbers: [Int],
        pageLimit: Int,
        hasMore: Bool,
        previousPageHadMore: Bool,
        requestedAfterSeq: Int
    ) -> Verdict {
        if sequenceNumbers.isEmpty {
            // A first empty page that claims more is malformed; an empty page
            // right after `hasMore` is the observable footprint of a cursor
            // that stepped over a same-sequence batch.
            if previousPageHadMore { return .emptyPageAfterHasMore }
            return hasMore ? .stalled : .endOfFeed
        }
        guard let next = sequenceNumbers.max(), next > requestedAfterSeq else { return .stalled }
        guard hasMore else { return .endOfFeed }
        // Rows arrive sorted by `updated_seq`, so a shared sequence sits at the
        // tail of the page. A full page that ends inside such a group cannot
        // prove the group fit: the next cursor read starts above it and the
        // remainder is unreachable. The page is truncated rather than marked
        // complete.
        if sequenceNumbers.count >= pageLimit, sequenceNumbers.filter({ $0 == next }).count >= 2 {
            return .sameSequenceBatchCut(afterSeq: next)
        }
        return .readMore(afterSeq: next)
    }

    static func reason(for verdict: Verdict) -> Reason? {
        switch verdict {
        case .sameSequenceBatchCut: return .sameSequenceBatchCrossesPageBoundary
        case .emptyPageAfterHasMore: return .emptyPageAfterHasMore
        case .endOfFeed, .readMore, .stalled: return nil
        }
    }
}
