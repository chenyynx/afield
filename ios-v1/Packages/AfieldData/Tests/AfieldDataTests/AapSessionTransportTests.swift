import Foundation
import AfieldClientCore
import MeshCall
import Testing
@testable import AfieldData

private struct FakeBackendError: Error, LocalizedError, Sendable, Equatable {
    let message: String

    var errorDescription: String? { message }
}

private actor FakeAapSessionBackend: AapSessionBackend {
    struct SnapshotCall: Sendable, Equatable {
        let sessionID: String
        let maxTurns: Int?
        let includeCommands: Bool?
        let slotKinds: [String]?
    }

    struct ContextUsageCall: Sendable, Equatable {
        let sessionID: String
        let detail: String
    }

    struct TimelineCall: Sendable, Equatable {
        let sessionID: String
        let slotID: String?
        let epoch: String?
        let beforeTurnSeq: Int?
        let maxTurns: Int
    }

    struct SlotCall: Sendable, Equatable {
        let sessionID: String
        let slotID: String
        let maxTurns: Int?
    }

    struct WatchCall: Sendable, Equatable {
        let sessionID: String
        let maxTurns: Int?
        let includeCommands: Bool?
        let slotKinds: [String]?
    }

    private let snapshotResult: Result<AapSnapshot, FakeBackendError>
    private let contextUsageResult: Result<AapContextUsage, FakeBackendError>
    private let timelineResult: Result<AapTimelineSlice, FakeBackendError>
    private let slotResult: Result<AapSlotSnapshot, FakeBackendError>
    private let watchResult: Result<AsyncThrowingStream<AapWatchEvent, any Error>, FakeBackendError>

    private(set) var snapshotCalls: [SnapshotCall] = []
    private(set) var contextUsageCalls: [ContextUsageCall] = []
    private(set) var timelineCalls: [TimelineCall] = []
    private(set) var slotCalls: [SlotCall] = []
    private(set) var watchCalls: [WatchCall] = []

    init(
        snapshotResult: Result<AapSnapshot, FakeBackendError> = .failure(
            FakeBackendError(message: "snapshot not configured")
        ),
        contextUsageResult: Result<AapContextUsage, FakeBackendError> = .failure(
            FakeBackendError(message: "context usage not configured")
        ),
        timelineResult: Result<AapTimelineSlice, FakeBackendError> = .failure(
            FakeBackendError(message: "timeline not configured")
        ),
        slotResult: Result<AapSlotSnapshot, FakeBackendError> = .failure(
            FakeBackendError(message: "slot not configured")
        ),
        watchResult: Result<AsyncThrowingStream<AapWatchEvent, any Error>, FakeBackendError> = .success(
            AsyncThrowingStream<AapWatchEvent, any Error> { continuation in
                continuation.finish()
            }
        )
    ) {
        self.snapshotResult = snapshotResult
        self.contextUsageResult = contextUsageResult
        self.timelineResult = timelineResult
        self.slotResult = slotResult
        self.watchResult = watchResult
    }

    func snapshot(
        sessionID: String,
        maxTurns: Int?,
        includeCommands: Bool?,
        slotKinds: [String]?
    ) async throws -> AapSnapshot {
        snapshotCalls.append(SnapshotCall(
            sessionID: sessionID,
            maxTurns: maxTurns,
            includeCommands: includeCommands,
            slotKinds: slotKinds
        ))
        return try snapshotResult.get()
    }

    func contextUsage(
        sessionID: String,
        detail: String
    ) async throws -> AapContextUsage {
        contextUsageCalls.append(ContextUsageCall(sessionID: sessionID, detail: detail))
        return try contextUsageResult.get()
    }

    func timeline(
        sessionID: String,
        slotID: String?,
        epoch: String?,
        beforeTurnSeq: Int?,
        maxTurns: Int
    ) async throws -> AapTimelineSlice {
        timelineCalls.append(TimelineCall(
            sessionID: sessionID,
            slotID: slotID,
            epoch: epoch,
            beforeTurnSeq: beforeTurnSeq,
            maxTurns: maxTurns
        ))
        return try timelineResult.get()
    }

    func slotSnapshot(
        sessionID: String,
        slotID: String,
        maxTurns: Int?
    ) async throws -> AapSlotSnapshot {
        slotCalls.append(SlotCall(sessionID: sessionID, slotID: slotID, maxTurns: maxTurns))
        return try slotResult.get()
    }

    func watch(
        sessionID: String,
        maxTurns: Int?,
        includeCommands: Bool?,
        slotKinds: [String]?
    ) async throws -> AsyncThrowingStream<AapWatchEvent, any Error> {
        watchCalls.append(WatchCall(
            sessionID: sessionID,
            maxTurns: maxTurns,
            includeCommands: includeCommands,
            slotKinds: slotKinds
        ))
        return try watchResult.get()
    }

    func watchSlot(
        sessionID: String,
        slotID: String,
        maxTurns: Int?
    ) async throws -> AsyncThrowingStream<AapSlotWatchEvent, any Error> {
        AsyncThrowingStream<AapSlotWatchEvent, any Error> { continuation in
            continuation.finish()
        }
    }
}

private final class AapWatchStreamBox: @unchecked Sendable {
    var continuation: AsyncThrowingStream<AapWatchEvent, any Error>.Continuation?
}

private func makeAapWatchStream() -> (
    stream: AsyncThrowingStream<AapWatchEvent, any Error>,
    continuation: AsyncThrowingStream<AapWatchEvent, any Error>.Continuation
) {
    let box = AapWatchStreamBox()
    let stream = AsyncThrowingStream<AapWatchEvent, any Error> { continuation in
        box.continuation = continuation
    }
    guard let continuation = box.continuation else {
        fatalError("AsyncThrowingStream builder did not provide a continuation")
    }
    return (stream, continuation)
}

private func makeWatchEvent(_ type: String, _ fields: [String: JSONValue] = [:]) throws -> AapWatchEvent {
    var object = fields
    object["type"] = .string(type)
    return try JSONValue.object(object).decode(as: AapWatchEvent.self)
}

private func makeThinkingItem(id: String, seq: Int, text: String = "text") -> AapTimelineItem {
    AapTimelineItem(raw: .object([
        "id": .string(id),
        "seq": .number(Double(seq)),
        "type": .string("thinking"),
        "text": .string(text),
    ]))
}

private func makeTurn(
    base: AapTurn,
    id: String,
    seq: Int,
    items: [AapTimelineItem],
    status: String = "completed"
) -> AapTurn {
    var turn = base
    turn.id = id
    turn.stableID = nil
    turn.seq = seq
    turn.status = status
    turn.items = items
    return turn
}

private func makeSlot(
    base: AapSlotSummary,
    id: String,
    title: String? = nil,
    status: String? = nil
) -> AapSlotSummary {
    var slot = base
    slot.id = id
    if let title { slot.title = title }
    if let status { slot.status = status }
    return slot
}

@Suite struct AapSessionTransportTests {
    @Test func forwardsSnapshotTimelineAndSlotParameters() async throws {
        let snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        let slice = try AapFixtures.decodeJSON(AapTimelineSlice.self, from: """
        {"epoch": "ep_slice", "has_more": true, "turns": []}
        """)
        let slot = try AapFixtures.decodeJSON(AapSlotSnapshot.self, from: """
        {
          "kind": "document",
          "slot": {
            "id": "plan",
            "kind": "document",
            "role": "plan",
            "title": "Plan",
            "status": "ready",
            "updated_at": "2026-12-15T00:00:00.000Z"
          },
          "mime_type": "text/markdown",
          "content": "# Plan"
        }
        """)
        let backend = FakeAapSessionBackend(
            snapshotResult: .success(snapshot),
            timelineResult: .success(slice),
            slotResult: .success(slot)
        )
        let transport = AapSessionTransport(backend: backend)

        let returnedSnapshot = try await transport.snapshot(
            sessionID: "session-1",
            maxTurns: 6,
            includeCommands: true,
            slotKinds: ["timeline", "document"]
        )
        #expect(returnedSnapshot == snapshot)

        let returnedSlice = try await transport.timeline(
            sessionID: "session-1",
            slotID: "slot-1",
            epoch: "ep_slice",
            beforeTurnSeq: 9,
            maxTurns: 15
        )
        #expect(returnedSlice == slice)

        let returnedSlot = try await transport.slotSnapshot(
            sessionID: "session-1",
            slotID: "plan",
            maxTurns: 3
        )
        #expect(returnedSlot == slot)

        _ = try await transport.snapshot(sessionID: "session-defaults")
        _ = try await transport.timeline(sessionID: "session-defaults")
        _ = try await transport.slotSnapshot(sessionID: "session-defaults", slotID: "plan")

        let snapshotCalls = await backend.snapshotCalls
        #expect(snapshotCalls == [
            FakeAapSessionBackend.SnapshotCall(
                sessionID: "session-1",
                maxTurns: 6,
                includeCommands: true,
                slotKinds: ["timeline", "document"]
            ),
            FakeAapSessionBackend.SnapshotCall(
                sessionID: "session-defaults",
                maxTurns: nil,
                includeCommands: nil,
                slotKinds: nil
            ),
        ])

        let timelineCalls = await backend.timelineCalls
        #expect(timelineCalls == [
            FakeAapSessionBackend.TimelineCall(
                sessionID: "session-1",
                slotID: "slot-1",
                epoch: "ep_slice",
                beforeTurnSeq: 9,
                maxTurns: 15
            ),
            FakeAapSessionBackend.TimelineCall(
                sessionID: "session-defaults",
                slotID: nil,
                epoch: nil,
                beforeTurnSeq: nil,
                maxTurns: 10
            ),
        ])

        let slotCalls = await backend.slotCalls
        #expect(slotCalls == [
            FakeAapSessionBackend.SlotCall(sessionID: "session-1", slotID: "plan", maxTurns: 3),
            FakeAapSessionBackend.SlotCall(sessionID: "session-defaults", slotID: "plan", maxTurns: 10),
        ])
    }

    @Test func forwardsContextUsageDetailAndDecodesBreakdown() async throws {
        let usage = try AapFixtures.decodeJSON(AapContextUsage.self, from: """
        {
          "detail": "full",
          "model": "claude-sonnet-5-5",
          "total_tokens": 58000,
          "max_tokens": 200000,
          "percentage": 29,
          "source": "runtime",
          "categories": [{"name": "System prompt", "tokens": 1500, "kind": "used"}],
          "mcp_tools": [],
          "memory_files": [],
          "agents": [],
          "skills": []
        }
        """)
        let backend = FakeAapSessionBackend(contextUsageResult: .success(usage))
        let transport = AapSessionTransport(backend: backend)

        let returned = try await transport.contextUsage(sessionID: "session-ctx", detail: "full")
        #expect(returned == usage)
        #expect(returned.categories.first?.name == "System prompt")
        let calls = await backend.contextUsageCalls
        #expect(calls == [
            FakeAapSessionBackend.ContextUsageCall(sessionID: "session-ctx", detail: "full"),
        ])
    }

    @Test func snapshotWithRawReencodesForBackendsWithoutRawSupport() async throws {
        let snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        let backend = FakeAapSessionBackend(snapshotResult: .success(snapshot))
        let transport = AapSessionTransport(backend: backend)

        let result = try await transport.snapshotWithRaw(
            sessionID: "session-raw",
            maxTurns: 7,
            includeCommands: true,
            slotKinds: nil
        )
        #expect(result.snapshot == snapshot)
        let decoded = try result.raw.decode(as: AapSnapshot.self)
        #expect(decoded == snapshot)
    }

    @Test func watchForwardsParametersYieldsEventsAndFinishes() async throws {
        let pair = makeAapWatchStream()
        let backend = FakeAapSessionBackend(watchResult: .success(pair.stream))
        let transport = AapSessionTransport(backend: backend)

        let stream = try await transport.watch(
            sessionID: "session-watch",
            maxTurns: 4,
            includeCommands: false,
            slotKinds: ["log"]
        )
        let queued = try makeWatchEvent("queued_upsert", ["queued": .array([])])
        let deleted = try makeWatchEvent("session_deleted", ["session_id": .string("session-watch")])
        pair.continuation.yield(queued)
        pair.continuation.yield(deleted)
        pair.continuation.finish()

        var events: [AapWatchEvent] = []
        for try await event in stream {
            events.append(event)
        }
        #expect(events == [queued, deleted])

        let calls = await backend.watchCalls
        #expect(calls == [
            FakeAapSessionBackend.WatchCall(
                sessionID: "session-watch",
                maxTurns: 4,
                includeCommands: false,
                slotKinds: ["log"]
            ),
        ])
    }

    @Test func watchPropagatesBackendStartFailure() async throws {
        let failure = FakeBackendError(message: "device offline")
        let backend = FakeAapSessionBackend(watchResult: .failure(failure))
        let transport = AapSessionTransport(backend: backend)
        do {
            _ = try await transport.watch(sessionID: "session-watch")
            Issue.record("expected watch to throw")
        } catch let error as FakeBackendError {
            #expect(error == failure)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func watchStreamPropagatesFailureAfterEvents() async throws {
        let pair = makeAapWatchStream()
        let backend = FakeAapSessionBackend(watchResult: .success(pair.stream))
        let transport = AapSessionTransport(backend: backend)
        let stream = try await transport.watch(sessionID: "session-watch")
        let event = try makeWatchEvent("load_upsert", [
            "load": .object(["state": .string("loading")]),
        ])
        let failure = FakeBackendError(message: "stream closed")
        pair.continuation.yield(event)
        pair.continuation.finish(throwing: failure)

        var received: [AapWatchEvent] = []
        do {
            for try await item in stream {
                received.append(item)
            }
            Issue.record("expected stream to throw")
        } catch let error as FakeBackendError {
            #expect(error == failure)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(received == [event])
    }
}

@Suite struct AapSessionViewStateTests {
    @Test func initialStateSortsTurnsAndItemsAndCopiesSnapshot() throws {
        var snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        let baseTurn = try #require(snapshot.turns.first)
        let later = makeTurn(
            base: baseTurn,
            id: "turn-later",
            seq: 5,
            items: [
                makeThinkingItem(id: "item-5b", seq: 4, text: "second"),
                makeThinkingItem(id: "item-5a", seq: 1, text: "first"),
            ]
        )
        snapshot.turns = [
            later,
            makeTurn(base: baseTurn, id: "turn-earlier", seq: 2, items: [
                makeThinkingItem(id: "item-2a", seq: 0),
            ]),
        ]
        snapshot.hasMore = true
        let state = AapSessionViewState(snapshot: snapshot)

        #expect(state.deleted == false)
        #expect(state.session == snapshot.session)
        #expect(state.load == snapshot.load)
        #expect(state.epoch == snapshot.epoch)
        #expect(state.hasMore == true)
        #expect(state.queued == snapshot.queued)
        #expect(state.interactions == snapshot.interactions)
        #expect(state.slots == snapshot.slots)
        #expect(state.turns.map(\.id) == ["turn-earlier", "turn-later"])
        #expect(state.turns[1].items.map(\.id) == ["item-5a", "item-5b"])
        #expect(state.snapshot.session == snapshot.session)
        #expect(state.snapshot.turns == state.turns)
        #expect(state.snapshot.hasMore == true)
    }

    @Test func snapshotEventResetsStateAndDeletedFlag() throws {
        var original = try AapFixtures.snapshot("snapshot_idle.json")
        original.hasMore = true
        let deletedState = AapSessionViewState(snapshot: original).applying(
            try makeWatchEvent("session_deleted", ["session_id": .string(original.session.id)])
        )
        #expect(deletedState.deleted)

        var replacement = original
        replacement.epoch = "ep_replacement"
        replacement.hasMore = false
        replacement.session.title = "Reset session"
        replacement.load = AAPLoadState(state: "ready")
        replacement.turns = []
        replacement.queued = []
        replacement.interactions = []
        replacement.slots = []
        let reset = deletedState.applying(
            try makeWatchEvent("snapshot", ["snapshot": try JSONValue(encoding: replacement)])
        )

        #expect(reset.deleted == false)
        #expect(reset.epoch == "ep_replacement")
        #expect(reset.session.title == "Reset session")
        #expect(reset.hasMore == false)
        #expect(reset.turns.isEmpty)
        #expect(reset == AapSessionViewState(snapshot: replacement))
    }

    @Test func unknownAndIncompleteEventsLeaveStateUnchanged() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        let state = AapSessionViewState(snapshot: snapshot)
        let turnID = try #require(snapshot.turns.first?.id)
        let events = [
            try makeWatchEvent("unknown_event"),
            try makeWatchEvent("snapshot"),
            try makeWatchEvent("session_upsert"),
            try makeWatchEvent("load_upsert"),
            try makeWatchEvent("turn_upsert", ["epoch": .string(state.epoch)]),
            try makeWatchEvent("item_upsert", ["epoch": .string(state.epoch)]),
            try makeWatchEvent("item_upsert", [
                "epoch": .string(state.epoch),
                "turn_id": .string(turnID),
            ]),
            try makeWatchEvent("queued_upsert"),
            try makeWatchEvent("interactions_upsert"),
            try makeWatchEvent("slot_summary_upsert"),
            try makeWatchEvent("slot_deleted"),
        ]
        for event in events {
            #expect(state.applying(event) == state)
        }

        let deletedWithoutPayload = state.applying(try makeWatchEvent("session_deleted"))
        #expect(deletedWithoutPayload.deleted)
    }

    @Test func sessionUpsertAndDeleteUpdateSessionLifecycle() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        let state = AapSessionViewState(snapshot: snapshot)

        var changed = snapshot.session
        changed.title = "Renamed"
        changed.status = "running"
        let upserted = state.applying(try makeWatchEvent("session_upsert", [
            "session": try JSONValue(encoding: changed),
        ]))
        #expect(upserted.session.title == "Renamed")
        #expect(upserted.session.status == "running")
        #expect(upserted.turns == state.turns)
        #expect(upserted.deleted == false)

        let deleted = upserted.applying(try makeWatchEvent("session_deleted", [
            "session_id": .string(snapshot.session.id),
        ]))
        #expect(deleted.deleted)
        #expect(deleted.session.title == "Renamed")

        let afterDeleteUpsert = deleted.applying(try makeWatchEvent("session_upsert", [
            "session": try JSONValue(encoding: snapshot.session),
        ]))
        #expect(afterDeleteUpsert.deleted)
        #expect(afterDeleteUpsert.session == snapshot.session)
    }

    @Test func loadQueuedAndInteractionsUpsertsReplaceValues() throws {
        var snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        snapshot.queued = [
            AAPQueuedMessage(
                id: "queued-old",
                clientMsgID: "client-old",
                parts: [.text("old")],
                createdAt: "2026-12-15T00:00:00.000Z"
            ),
        ]
        let state = AapSessionViewState(snapshot: snapshot)

        let failedLoad = AAPLoadState(
            state: "failed",
            error: AAPDomainError(code: "runtime", message: "boom", retryable: true)
        )
        let loaded = state.applying(try makeWatchEvent("load_upsert", [
            "load": try JSONValue(encoding: failedLoad),
        ]))
        #expect(loaded.load == failedLoad)
        #expect(loaded.session == state.session)

        let queued = [
            AAPQueuedMessage(
                id: "queued-1",
                clientMsgID: "client-1",
                parts: [.text("first")],
                createdAt: "2026-12-15T00:00:01.000Z"
            ),
            AAPQueuedMessage(
                id: "queued-2",
                clientMsgID: "client-2",
                parts: [.text("second")],
                createdAt: "2026-12-15T00:00:02.000Z"
            ),
        ]
        let queuedState = loaded.applying(try makeWatchEvent("queued_upsert", [
            "queued": try JSONValue(encoding: queued),
        ]))
        #expect(queuedState.queued == queued)
        #expect(queuedState.load == failedLoad)

        let interactionsSnapshot = try AapFixtures.snapshot("snapshot_plan_approval.json")
        let interactions = interactionsSnapshot.interactions
        #expect(interactions.count == 1)
        let withInteractions = queuedState.applying(try makeWatchEvent("interactions_upsert", [
            "interactions": try JSONValue(encoding: interactions),
        ]))
        #expect(withInteractions.interactions == interactions)
        #expect(withInteractions.queued == queued)

        let cleared = withInteractions.applying(try makeWatchEvent("interactions_upsert", [
            "interactions": .array([]),
        ]))
        #expect(cleared.interactions.isEmpty)
    }

    @Test func turnUpsertReplacesAndSortsOnlyOnMatchingEpoch() throws {
        var snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        let baseTurn = try #require(snapshot.turns.first)
        snapshot.turns = [
            makeTurn(base: baseTurn, id: "turn-1", seq: 1, items: [
                makeThinkingItem(id: "item-1", seq: 0),
            ]),
        ]
        let state = AapSessionViewState(snapshot: snapshot)

        let earlier = makeTurn(
            base: baseTurn,
            id: "turn-2",
            seq: 0,
            items: [
                makeThinkingItem(id: "item-2b", seq: 8, text: "b"),
                makeThinkingItem(id: "item-2a", seq: 1, text: "a"),
            ]
        )
        let added = state.applying(try makeWatchEvent("turn_upsert", [
            "epoch": .string(state.epoch),
            "turn": try JSONValue(encoding: earlier),
        ]))
        #expect(added.turns.map(\.id) == ["turn-2", "turn-1"])
        #expect(added.turns[0].items.map(\.id) == ["item-2a", "item-2b"])

        let replacement = makeTurn(
            base: baseTurn,
            id: "turn-1",
            seq: 1,
            items: [
                makeThinkingItem(id: "item-1b", seq: 5),
                makeThinkingItem(id: "item-1a", seq: 2),
            ],
            status: "interrupted"
        )
        let replaced = added.applying(try makeWatchEvent("turn_upsert", [
            "epoch": .string(state.epoch),
            "turn": try JSONValue(encoding: replacement),
        ]))
        #expect(replaced.turns.map(\.id) == ["turn-2", "turn-1"])
        #expect(replaced.turns[1].status == "interrupted")
        #expect(replaced.turns[1].items.map(\.id) == ["item-1a", "item-1b"])

        let stale = state.applying(try makeWatchEvent("turn_upsert", [
            "epoch": .string("ep_other"),
            "turn": try JSONValue(encoding: earlier),
        ]))
        #expect(stale == state)
    }

    @Test func itemUpsertSortsReplacesDeduplicatesAndChecksEpoch() throws {
        var snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        let baseTurn = try #require(snapshot.turns.first)
        let turnID = "turn-1"
        snapshot.turns = [
            makeTurn(base: baseTurn, id: turnID, seq: 1, items: [
                makeThinkingItem(id: "item-a", seq: 0, text: "old-a"),
                makeThinkingItem(id: "item-b", seq: 4, text: "b"),
            ]),
        ]
        let state = AapSessionViewState(snapshot: snapshot)

        let inserted = state.applying(try makeWatchEvent("item_upsert", [
            "epoch": .string(state.epoch),
            "turn_id": .string(turnID),
            "item": try JSONValue(encoding: makeThinkingItem(id: "item-c", seq: 2, text: "c")),
        ]))
        #expect(inserted.turns.first?.items.map(\.id) == ["item-a", "item-c", "item-b"])

        let replaced = inserted.applying(try makeWatchEvent("item_upsert", [
            "epoch": .string(state.epoch),
            "turn_id": .string(turnID),
            "item": try JSONValue(encoding: makeThinkingItem(id: "item-a", seq: 7, text: "new-a")),
        ]))
        #expect(replaced.turns.first?.items.map(\.id) == ["item-c", "item-b", "item-a"])
        #expect(replaced.turns.first?.items.count == 3)
        #expect(replaced.turns.first?.items.last?.text == "new-a")

        let wrongEpoch = state.applying(try makeWatchEvent("item_upsert", [
            "epoch": .string("ep_other"),
            "turn_id": .string(turnID),
            "item": try JSONValue(encoding: makeThinkingItem(id: "item-d", seq: 1)),
        ]))
        #expect(wrongEpoch == state)

        let missingTurn = state.applying(try makeWatchEvent("item_upsert", [
            "epoch": .string(state.epoch),
            "turn_id": .string("turn-missing"),
            "item": try JSONValue(encoding: makeThinkingItem(id: "item-d", seq: 1)),
        ]))
        #expect(missingTurn == state)
    }

    @Test func slotSummaryUpsertAndSlotDeletedMaintainSlots() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_plan_approval.json")
        let originalSlot = try #require(snapshot.slots.first)
        #expect(originalSlot.id == "plan")
        let state = AapSessionViewState(snapshot: snapshot)

        let addedSlot = makeSlot(base: originalSlot, id: "sub-1", title: "Subagent", status: "running")
        let added = state.applying(try makeWatchEvent("slot_summary_upsert", [
            "slot": try JSONValue(encoding: addedSlot),
        ]))
        #expect(added.slots.map(\.id) == ["plan", "sub-1"])

        let updatedPlan = makeSlot(base: originalSlot, id: "plan", title: "Plan v2", status: "completed")
        let updated = added.applying(try makeWatchEvent("slot_summary_upsert", [
            "slot": try JSONValue(encoding: updatedPlan),
        ]))
        #expect(updated.slots.map(\.id) == ["plan", "sub-1"])
        #expect(updated.slots.first?.title == "Plan v2")
        #expect(updated.slots.first?.status == "completed")
        #expect(updated.slots.last == addedSlot)

        let removed = updated.applying(try makeWatchEvent("slot_deleted", [
            "slot_id": .string("plan"),
        ]))
        #expect(removed.slots.map(\.id) == ["sub-1"])

        let unknownRemoved = removed.applying(try makeWatchEvent("slot_deleted", [
            "slot_id": .string("missing"),
        ]))
        #expect(unknownRemoved == removed)
    }

    @Test func mergingTimelineSliceUnionsTurnsWithStatePrecedence() throws {
        var snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        let baseTurn = try #require(snapshot.turns.first)
        let stateTurn1 = makeTurn(base: baseTurn, id: "turn-1", seq: 1, items: [
            makeThinkingItem(id: "state-item", seq: 0, text: "state wins"),
        ])
        let stateTurn3 = makeTurn(base: baseTurn, id: "turn-3", seq: 3, items: [
            makeThinkingItem(id: "state-3", seq: 0),
        ])
        snapshot.turns = [stateTurn1, stateTurn3]
        snapshot.hasMore = false
        let state = AapSessionViewState(snapshot: snapshot)

        let slice = try AapFixtures.decodeJSON(AapTimelineSlice.self, from: """
        {
          "epoch": "\(state.epoch)",
          "has_more": true,
          "turns": [
            {
              "id": "turn-2",
              "seq": 2,
              "status": "completed",
              "started_at": "2026-12-15T00:00:02.000Z",
              "items": [
                {"id": "slice-2b", "seq": 6, "type": "thinking", "text": "b"},
                {"id": "slice-2a", "seq": 1, "type": "thinking", "text": "a"}
              ]
            },
            {
              "id": "turn-0",
              "seq": 0,
              "status": "completed",
              "started_at": "2026-12-15T00:00:00.000Z",
              "items": [
                {"id": "slice-0", "seq": 2, "type": "thinking", "text": "older"}
              ]
            },
            {
              "id": "turn-1",
              "seq": 1,
              "status": "running",
              "started_at": "2026-12-15T00:00:01.000Z",
              "items": [
                {"id": "slice-item", "seq": 0, "type": "thinking", "text": "slice loses"}
              ]
            }
          ]
        }
        """)
        let merged = try state.merging(slice)
        #expect(merged.turns.map(\.id) == ["turn-0", "turn-1", "turn-2", "turn-3"])
        #expect(merged.turns[1] == stateTurn1)
        #expect(merged.turns[1].items.map(\.id) == ["state-item"])
        #expect(merged.turns[2].items.map(\.id) == ["slice-2a", "slice-2b"])
        #expect(merged.hasMore == true)
        #expect(merged.session == state.session)
        #expect(merged.load == state.load)
        #expect(merged.epoch == state.epoch)
        #expect(merged.queued == state.queued)
        #expect(merged.interactions == state.interactions)
        #expect(merged.slots == state.slots)
        #expect(merged.deleted == false)

        let deletedState = state.applying(try makeWatchEvent("session_deleted"))
        let mergedDeleted = try deletedState.merging(slice)
        #expect(mergedDeleted.deleted)
    }

    @Test func mergingTimelineSliceRejectsEpochMismatch() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        let state = AapSessionViewState(snapshot: snapshot)
        let slice = try AapFixtures.decodeJSON(AapTimelineSlice.self, from: """
        {"epoch": "ep_slice", "has_more": false, "turns": []}
        """)
        do {
            _ = try state.merging(slice)
            Issue.record("expected epoch mismatch")
        } catch let error as AapSessionViewStateError {
            #expect(error == .epochMismatch(sliceEpoch: "ep_slice", viewEpoch: state.epoch))
            #expect(error.errorDescription?.contains("ep_slice") == true)
            #expect(error.errorDescription?.contains(state.epoch) == true)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }
}
