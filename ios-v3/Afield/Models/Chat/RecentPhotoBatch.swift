import Foundation

/// One batch of recent photos read for the add-to-chat sheet.
///
/// `RecentPhotosLoader.imageData(for:)` returns nil for every reason the sheet
/// cannot tell apart — an iCloud-only asset that failed to download on a weak
/// network, an asset deleted while the sheet was open, a cancelled request —
/// and the old call site silently dropped each nil. The user picked N photos,
/// the sheet closed, and fewer (or zero) arrived with nothing to retry.
///
/// Reading stays per photo so this aggregation can keep the order the strip
/// showed and remember exactly which picks produced no bytes. The sheet keeps
/// `failedIDs` selected for a retry instead of dismissing as if the batch had
/// been delivered.
enum RecentPhotoBatch {
    struct Outcome: Equatable {
        /// The bytes that did read, in input order.
        var payloads: [Data]
        /// The ids whose read produced data, in input order.
        var succeededIDs: [String]
        /// The ids whose read produced nil, in input order.
        var failedIDs: [String]
    }

    /// Folds per-photo read results without reordering or deduplicating:
    /// every input id lands in exactly one of `succeededIDs` / `failedIDs`,
    /// and `payloads` only ever contains successful bytes.
    static func aggregate(_ results: [(id: String, data: Data?)]) -> Outcome {
        var outcome = Outcome(payloads: [], succeededIDs: [], failedIDs: [])
        outcome.payloads.reserveCapacity(results.count)
        outcome.succeededIDs.reserveCapacity(results.count)
        for result in results {
            if let data = result.data {
                outcome.payloads.append(data)
                outcome.succeededIDs.append(result.id)
            } else {
                outcome.failedIDs.append(result.id)
            }
        }
        return outcome
    }
}
