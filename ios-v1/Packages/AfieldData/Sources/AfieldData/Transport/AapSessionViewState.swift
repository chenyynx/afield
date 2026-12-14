import Foundation
import AfieldClientCore

/// Error raised when a timeline slice cannot be merged into a session view.
public enum AapSessionViewStateError: Error, LocalizedError, Sendable, Equatable {
    case epochMismatch(sliceEpoch: String, viewEpoch: String)

    public var errorDescription: String? {
        switch self {
        case let .epochMismatch(sliceEpoch, viewEpoch):
            return "Timeline slice epoch \"\(sliceEpoch)\" does not match view epoch \"\(viewEpoch)\""
        }
    }
}

/// Pure-value mirror of the official AAP client session reducer: whole-item
/// upserts, epoch-gated turn/item events, and timeline-slice backfill merging.
public struct AapSessionViewState: Sendable, Hashable {
    public let session: AapSession
    public let load: AAPLoadState
    public let epoch: String
    /// Turns sorted by `seq`, each turn's items sorted by `seq`.
    public let turns: [AapTurn]
    public let hasMore: Bool
    public let queued: [AAPQueuedMessage]
    public let interactions: [AapInteraction]
    public let slots: [AapSlotSummary]
    /// Set once `session_deleted` arrives; a `snapshot` event resets it.
    public let deleted: Bool

    /// Creates the initial view from a snapshot with turns/items sorted.
    public init(snapshot: AapSnapshot) {
        self.init(
            session: snapshot.session,
            load: snapshot.load,
            epoch: snapshot.epoch,
            turns: snapshot.turns,
            hasMore: snapshot.hasMore,
            queued: snapshot.queued,
            interactions: snapshot.interactions,
            slots: snapshot.slots,
            deleted: false
        )
    }

    private init(
        session: AapSession,
        load: AAPLoadState,
        epoch: String,
        turns: [AapTurn],
        hasMore: Bool,
        queued: [AAPQueuedMessage],
        interactions: [AapInteraction],
        slots: [AapSlotSummary],
        deleted: Bool
    ) {
        self.session = session
        self.load = load
        self.epoch = epoch
        self.turns = Self.sortTurns(turns)
        self.hasMore = hasMore
        self.queued = queued
        self.interactions = interactions
        self.slots = slots
        self.deleted = deleted
    }

    /// Snapshot-shaped projection for the mapper, with turns/items normalized.
    public var snapshot: AapSnapshot {
        AapSnapshot(
            session: session,
            load: load,
            epoch: epoch,
            turns: turns,
            hasMore: hasMore,
            queued: queued,
            interactions: interactions,
            slots: slots
        )
    }

    /// Applies one session watch event. Events whose payload is absent (or whose
    /// epoch/turn does not match) leave the state unchanged instead of trapping.
    public func applying(_ event: AapWatchEvent) -> AapSessionViewState {
        switch event.type {
        case "snapshot":
            guard let snapshot = event.snapshot else { return self }
            return AapSessionViewState(snapshot: snapshot)

        case "session_upsert":
            guard let session = event.session else { return self }
            return replacing(session: session)

        case "session_deleted":
            return replacing(deleted: true)

        case "load_upsert":
            guard let load = event.load else { return self }
            return replacing(load: load)

        case "turn_upsert":
            guard event.epoch == epoch, let turn = event.turn else { return self }
            return replacing(turns: Self.upsertTurn(turn, into: turns))

        case "item_upsert":
            guard event.epoch == epoch,
                  let turnID = event.turnID,
                  let item = event.item,
                  let index = turns.firstIndex(where: { $0.id == turnID }) else {
                return self
            }
            var updatedTurns = turns
            var target = updatedTurns[index]
            target.items = Self.upsertItem(item, into: target.items)
            updatedTurns[index] = target
            return replacing(turns: updatedTurns)

        case "queued_upsert":
            guard let queued = event.queued else { return self }
            return replacing(queued: queued)

        case "interactions_upsert":
            guard let interactions = event.interactions else { return self }
            return replacing(interactions: interactions)

        case "slot_summary_upsert":
            guard let slot = event.slot else { return self }
            return replacing(slots: Self.upsertSlot(slot, into: slots))

        case "slot_deleted":
            guard let slotID = event.slotID else { return self }
            return replacing(slots: slots.filter { $0.id != slotID })

        default:
            return self
        }
    }

    /// Merges an older timeline slice. Slice turns are inserted first and state
    /// turns overwrite same-id turns (state wins), matching the official client.
    public func merging(_ slice: AapTimelineSlice) throws -> AapSessionViewState {
        guard slice.epoch == epoch else {
            throw AapSessionViewStateError.epochMismatch(sliceEpoch: slice.epoch, viewEpoch: epoch)
        }
        var order: [String] = []
        var byID: [String: AapTurn] = [:]
        func insert(_ turn: AapTurn) {
            let normalized = Self.normalizedTurn(turn)
            if byID[normalized.id] == nil {
                order.append(normalized.id)
            }
            byID[normalized.id] = normalized
        }
        for turn in slice.turns {
            insert(turn)
        }
        for turn in turns {
            insert(turn)
        }
        let mergedTurns = Self.sortTurnsBySeq(order.compactMap { byID[$0] })
        return replacing(turns: mergedTurns, hasMore: slice.hasMore)
    }

    private func replacing(
        session: AapSession? = nil,
        load: AAPLoadState? = nil,
        turns: [AapTurn]? = nil,
        hasMore: Bool? = nil,
        queued: [AAPQueuedMessage]? = nil,
        interactions: [AapInteraction]? = nil,
        slots: [AapSlotSummary]? = nil,
        deleted: Bool? = nil
    ) -> AapSessionViewState {
        AapSessionViewState(
            session: session ?? self.session,
            load: load ?? self.load,
            epoch: epoch,
            turns: turns ?? self.turns,
            hasMore: hasMore ?? self.hasMore,
            queued: queued ?? self.queued,
            interactions: interactions ?? self.interactions,
            slots: slots ?? self.slots,
            deleted: deleted ?? self.deleted
        )
    }

    private static func normalizedTurn(_ turn: AapTurn) -> AapTurn {
        var normalized = turn
        normalized.items = sortItems(turn.items)
        return normalized
    }

    private static func sortTurns(_ turns: [AapTurn]) -> [AapTurn] {
        sortTurnsBySeq(turns.map(normalizedTurn))
    }

    /// Stable sort by `seq` (ties keep their current order) to mirror JS
    /// `Array.prototype.sort`, which is stable in the official reducer.
    private static func sortTurnsBySeq(_ turns: [AapTurn]) -> [AapTurn] {
        turns.enumerated().sorted { lhs, rhs in
            if lhs.element.seq != rhs.element.seq {
                return lhs.element.seq < rhs.element.seq
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private static func sortItems(_ items: [AapTimelineItem]) -> [AapTimelineItem] {
        items.enumerated().sorted { lhs, rhs in
            if lhs.element.seq != rhs.element.seq {
                return lhs.element.seq < rhs.element.seq
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private static func upsertTurn(_ incoming: AapTurn, into turns: [AapTurn]) -> [AapTurn] {
        let normalized = normalizedTurn(incoming)
        var order: [String] = []
        var byID: [String: AapTurn] = [:]
        for turn in turns {
            if byID[turn.id] == nil { order.append(turn.id) }
            byID[turn.id] = turn
        }
        if byID[normalized.id] == nil { order.append(normalized.id) }
        byID[normalized.id] = normalized
        return sortTurnsBySeq(order.compactMap { byID[$0] })
    }

    private static func upsertItem(_ incoming: AapTimelineItem, into items: [AapTimelineItem]) -> [AapTimelineItem] {
        var order: [String] = []
        var byID: [String: AapTimelineItem] = [:]
        for item in items {
            if byID[item.id] == nil { order.append(item.id) }
            byID[item.id] = item
        }
        if byID[incoming.id] == nil { order.append(incoming.id) }
        byID[incoming.id] = incoming
        return sortItems(order.compactMap { byID[$0] })
    }

    private static func upsertSlot(_ incoming: AapSlotSummary, into slots: [AapSlotSummary]) -> [AapSlotSummary] {
        var order: [String] = []
        var byID: [String: AapSlotSummary] = [:]
        for slot in slots {
            if byID[slot.id] == nil { order.append(slot.id) }
            byID[slot.id] = slot
        }
        if byID[incoming.id] == nil { order.append(incoming.id) }
        byID[incoming.id] = incoming
        return order.compactMap { byID[$0] }
    }
}
