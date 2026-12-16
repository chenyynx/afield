import Foundation

/// The row set a `timeline.snapshot` frame leaves in the window.
///
/// Upstream v3 replaces its view with a watch snapshot and, on a same-epoch
/// reconnect, carries over the rows older than the snapshot's first row
/// (`web-v3/lib/mobile-embed/aap-chat-controller.ts` `applySnapshot` →
/// `TimelineStore.prependOlder`). Rows the snapshot no longer mentions inside
/// its range are deletions: keeping them was the ghost-row bug of the
/// upsert-only diff. An epoch reset (`preserveOlder == false`) carries nothing.
public enum AapSnapshotOlderRows {
    public struct Result: Sendable, Equatable {
        /// Rows older than the snapshot's first row (in timeline order),
        /// followed by the snapshot's own rows.
        public let items: [V2TimelineItem]
        public let preservedOlderCount: Int

        public init(items: [V2TimelineItem], preservedOlderCount: Int) {
            self.items = items
            self.preservedOlderCount = preservedOlderCount
        }
    }

    public static func merge(
        incoming: [V2TimelineItem],
        held: [V2TimelineItem],
        preserveOlder: Bool
    ) -> Result {
        guard preserveOlder, let firstSeq = incoming.map(\.orderSeq).min() else {
            return Result(items: incoming, preservedOlderCount: 0)
        }
        let incomingIDs = Set(incoming.map(\.id))
        let older = held.filter { $0.orderSeq < firstSeq && !incomingIDs.contains($0.id) }
        return Result(items: older + incoming, preservedOlderCount: older.count)
    }
}
