import Foundation
import Testing
@testable import AfieldData

@Suite struct AapSnapshotOlderRowsTests {
    private func item(id: String, orderSeq: Int) throws -> V2TimelineItem {
        try V2TimelineItem(json: .object([
            "id": .string(id),
            "sessionId": .string("s1"),
            "type": .string("message"),
            "role": .string("assistant"),
            "status": .string("done"),
            "content": .object(["kind": .string("text"), "text": .string(id)]),
            "orderSeq": .number(Double(orderSeq)),
            "revision": .number(1),
            "updatedSeq": .number(Double(orderSeq)),
        ]))
    }

    @Test func sameEpochSnapshotKeepsOlderRowsAndDropsTheRest() throws {
        let held = [
            try item(id: "older-1", orderSeq: 900_000),
            try item(id: "older-2", orderSeq: 1_000_000),
            // Inside the snapshot's range (>= its first row) but absent from
            // the frame: a row the snapshot no longer carries.
            try item(id: "ghost", orderSeq: 1_500_002),
        ]
        let incoming = [
            try item(id: "new-a", orderSeq: 1_500_000),
            try item(id: "new-b", orderSeq: 1_500_001),
        ]
        let result = AapSnapshotOlderRows.merge(incoming: incoming, held: held, preserveOlder: true)
        // Rows the reader loaded below the snapshot's first row stay; a row
        // the snapshot no longer carries inside its range is gone (v3
        // `applySnapshot` → `prependOlder`).
        #expect(result.items.map(\.id) == ["older-1", "older-2", "new-a", "new-b"])
        #expect(result.preservedOlderCount == 2)
    }

    @Test func epochResetCarriesNothing() throws {
        let held = [try item(id: "older-1", orderSeq: 900_000)]
        let incoming = [try item(id: "new-a", orderSeq: 1_500_000)]
        let result = AapSnapshotOlderRows.merge(incoming: incoming, held: held, preserveOlder: false)
        #expect(result.items.map(\.id) == ["new-a"])
        #expect(result.preservedOlderCount == 0)
    }

    @Test func emptyIncomingKeepsNothingEvenWhenPreservingOlder() throws {
        let held = [try item(id: "older-1", orderSeq: 900_000)]
        let result = AapSnapshotOlderRows.merge(incoming: [], held: held, preserveOlder: true)
        // v3 only prepends when the snapshot has a first row.
        #expect(result.items.isEmpty)
        #expect(result.preservedOlderCount == 0)
    }

    @Test func aHeldRowThatAlsoArrivesIsNotDuplicated() throws {
        let held = [
            try item(id: "a", orderSeq: 1_000_000),
            try item(id: "older", orderSeq: 900_000),
        ]
        let incoming = [try item(id: "a", orderSeq: 1_500_000)]
        let result = AapSnapshotOlderRows.merge(incoming: incoming, held: held, preserveOlder: true)
        #expect(result.items.map(\.id) == ["older", "a"])
        #expect(result.preservedOlderCount == 1)
    }
}
