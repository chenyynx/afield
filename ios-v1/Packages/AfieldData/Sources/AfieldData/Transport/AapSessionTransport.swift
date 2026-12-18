import Foundation
import MeshCall
import AfieldClientCore

/// Read side of one AAP session, isolated from MeshCall so views and tests can
/// drive snapshot/timeline/slot/watch without a live device tunnel.
public protocol AapSessionBackend: Sendable {
    /// Fetches a full session snapshot (newest turns + session metadata).
    func snapshot(
        sessionID: String,
        maxTurns: Int?,
        includeCommands: Bool?,
        slotKinds: [String]?
    ) async throws -> AapSnapshot

    /// Fetches the runtime's context-window usage (`summary` or `full`).
    func contextUsage(
        sessionID: String,
        detail: String
    ) async throws -> AapContextUsage

    /// Fetches one older timeline page, optionally scoped to a slot.
    func timeline(
        sessionID: String,
        slotID: String?,
        epoch: String?,
        beforeTurnSeq: Int?,
        maxTurns: Int
    ) async throws -> AapTimelineSlice

    /// Fetches a polymorphic slot snapshot (timeline/document/checklist/log).
    func slotSnapshot(
        sessionID: String,
        slotID: String,
        maxTurns: Int?
    ) async throws -> AapSlotSnapshot

    /// Streams session watch events until the server closes or the consumer cancels.
    func watch(
        sessionID: String,
        maxTurns: Int?,
        includeCommands: Bool?,
        slotKinds: [String]?
    ) async throws -> AsyncThrowingStream<AapWatchEvent, any Error>

    /// Streams one slot's own watch events (its snapshot, then turn/item
    /// upserts and summary updates) until the server closes or the consumer
    /// cancels. Subagent child rows only exist on the slot's timeline, so this
    /// is how a running subagent's activity updates live.
    func watchSlot(
        sessionID: String,
        slotID: String,
        maxTurns: Int?
    ) async throws -> AsyncThrowingStream<AapSlotWatchEvent, any Error>
}

/// Backends that can hand back the raw snapshot frame alongside the decoded
/// value, so the offline cache keeps the wire-canonical JSON instead of a
/// re-encoding of the fields this client version models.
public protocol AapRawSnapshotBackend: AapSessionBackend {
    func snapshotWithRaw(
        sessionID: String,
        maxTurns: Int?,
        includeCommands: Bool?,
        slotKinds: [String]?
    ) async throws -> (snapshot: AapSnapshot, raw: JSONValue)
}

/// `AAPSessionsClient` over a device tunnel; raw JSON frames are decoded into
/// the full AfieldData DTOs (AfieldClientCore only decodes lightweight metadata).
public struct AapsClientSessionBackend: AapRawSnapshotBackend {
    private let client: AAPSessionsClient

    /// Wraps an `AAPSessionsClient` bound to a device tunnel.
    public init(client: AAPSessionsClient) {
        self.client = client
    }

    public func snapshot(
        sessionID: String,
        maxTurns: Int?,
        includeCommands: Bool?,
        slotKinds: [String]?
    ) async throws -> AapSnapshot {
        let result = try await snapshotWithRaw(
            sessionID: sessionID,
            maxTurns: maxTurns,
            includeCommands: includeCommands,
            slotKinds: slotKinds
        )
        return result.snapshot
    }

    public func snapshotWithRaw(
        sessionID: String,
        maxTurns: Int?,
        includeCommands: Bool?,
        slotKinds: [String]?
    ) async throws -> (snapshot: AapSnapshot, raw: JSONValue) {
        let raw = try await client.getSnapshotRaw(
            sessionID: sessionID,
            maxTurns: maxTurns,
            includeCommands: includeCommands,
            slotKinds: slotKinds
        )
        let value = JSONValue(mesh: raw)
        return (try value.decode(as: AapSnapshot.self), value)
    }

    public func contextUsage(
        sessionID: String,
        detail: String
    ) async throws -> AapContextUsage {
        let raw = try await client.getContextUsageRaw(
            sessionID: sessionID,
            detail: detail
        )
        return try raw.decode(as: AapContextUsage.self)
    }

    public func timeline(
        sessionID: String,
        slotID: String?,
        epoch: String?,
        beforeTurnSeq: Int?,
        maxTurns: Int
    ) async throws -> AapTimelineSlice {
        let raw = try await client.getTimelineRaw(
            sessionID: sessionID,
            slotID: slotID,
            epoch: epoch,
            beforeTurnSeq: beforeTurnSeq,
            maxTurns: maxTurns
        )
        return try raw.decode(as: AapTimelineSlice.self)
    }

    public func slotSnapshot(
        sessionID: String,
        slotID: String,
        maxTurns: Int?
    ) async throws -> AapSlotSnapshot {
        let raw = try await client.getSlotRaw(
            sessionID: sessionID,
            slotID: slotID,
            maxTurns: maxTurns
        )
        return try raw.decode(as: AapSlotSnapshot.self)
    }

    public func watch(
        sessionID: String,
        maxTurns: Int?,
        includeCommands: Bool?,
        slotKinds: [String]?
    ) async throws -> AsyncThrowingStream<AapWatchEvent, any Error> {
        let stream = try await client.watchRaw(
            sessionID: sessionID,
            maxTurns: maxTurns,
            includeCommands: includeCommands,
            slotKinds: slotKinds
        )
        return AsyncThrowingStream<AapWatchEvent, any Error> { continuation in
            let task = Task {
                do {
                    for try await frame in stream {
                        try Task.checkCancellation()
                        var event = try frame.decode(as: AapWatchEvent.self)
                        if event.type == "snapshot", let rawSnapshot = frame["snapshot"] {
                            event.rawSnapshotJSON = JSONValue(mesh: rawSnapshot)
                        }
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
                Task { await stream.cancel() }
            }
        }
    }

    public func watchSlot(
        sessionID: String,
        slotID: String,
        maxTurns: Int?
    ) async throws -> AsyncThrowingStream<AapSlotWatchEvent, any Error> {
        let stream = try await client.watchSlotRaw(
            sessionID: sessionID,
            slotID: slotID,
            maxTurns: maxTurns
        )
        return AsyncThrowingStream<AapSlotWatchEvent, any Error> { continuation in
            let task = Task {
                do {
                    for try await frame in stream {
                        try Task.checkCancellation()
                        continuation.yield(try frame.decode(as: AapSlotWatchEvent.self))
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
                Task { await stream.cancel() }
            }
        }
    }
}

/// Typed read facade over `AapSessionBackend`, with optional parameters matching
/// the AAP wire defaults so callers can pass only what they need.
public struct AapSessionTransport: Sendable {
    private let backend: any AapSessionBackend

    /// Uses a custom backend (for tests or alternative transports).
    public init(backend: any AapSessionBackend) {
        self.backend = backend
    }

    /// Uses the MeshCall-backed `AAPSessionsClient`.
    public init(client: AAPSessionsClient) {
        self.backend = AapsClientSessionBackend(client: client)
    }

    /// Fetches a full session snapshot.
    public func snapshot(
        sessionID: String,
        maxTurns: Int? = nil,
        includeCommands: Bool? = nil,
        slotKinds: [String]? = nil
    ) async throws -> AapSnapshot {
        try await backend.snapshot(
            sessionID: sessionID,
            maxTurns: maxTurns,
            includeCommands: includeCommands,
            slotKinds: slotKinds
        )
    }

    /// Fetches a full session snapshot plus its raw JSON payload for the
    /// offline snapshot cache. Backends that cannot expose the raw frame fall
    /// back to re-encoding the decoded snapshot.
    public func snapshotWithRaw(
        sessionID: String,
        maxTurns: Int? = nil,
        includeCommands: Bool? = nil,
        slotKinds: [String]? = nil
    ) async throws -> (snapshot: AapSnapshot, raw: JSONValue) {
        if let rawBackend = backend as? any AapRawSnapshotBackend {
            return try await rawBackend.snapshotWithRaw(
                sessionID: sessionID,
                maxTurns: maxTurns,
                includeCommands: includeCommands,
                slotKinds: slotKinds
            )
        }
        let snapshot = try await backend.snapshot(
            sessionID: sessionID,
            maxTurns: maxTurns,
            includeCommands: includeCommands,
            slotKinds: slotKinds
        )
        let raw = try JSONValue(encoding: snapshot)
        return (snapshot, raw)
    }

    /// Fetches the runtime's context-window usage with the requested detail level.
    public func contextUsage(
        sessionID: String,
        detail: String
    ) async throws -> AapContextUsage {
        try await backend.contextUsage(sessionID: sessionID, detail: detail)
    }

    /// Fetches an older timeline slice.
    /// Default `maxTurns` matches upstream v3's history page
    /// (`HISTORY_PAGE_MAX_TURNS = 10`, `web-v3/lib/mesh/device-tunnel.ts:134`).
    public func timeline(
        sessionID: String,
        slotID: String? = nil,
        epoch: String? = nil,
        beforeTurnSeq: Int? = nil,
        maxTurns: Int = 10
    ) async throws -> AapTimelineSlice {
        try await backend.timeline(
            sessionID: sessionID,
            slotID: slotID,
            epoch: epoch,
            beforeTurnSeq: beforeTurnSeq,
            maxTurns: maxTurns
        )
    }

    /// Fetches a slot snapshot. Default `maxTurns` matches upstream v3's
    /// `SLOT_WATCH_MAX_TURNS = 10` (`web-v3/lib/mesh/device-tunnel.ts:136, 1637`).
    public func slotSnapshot(
        sessionID: String,
        slotID: String,
        maxTurns: Int? = 10
    ) async throws -> AapSlotSnapshot {
        try await backend.slotSnapshot(
            sessionID: sessionID,
            slotID: slotID,
            maxTurns: maxTurns
        )
    }

    /// Streams session watch events.
    public func watch(
        sessionID: String,
        maxTurns: Int? = nil,
        includeCommands: Bool? = nil,
        slotKinds: [String]? = nil
    ) async throws -> AsyncThrowingStream<AapWatchEvent, any Error> {
        try await backend.watch(
            sessionID: sessionID,
            maxTurns: maxTurns,
            includeCommands: includeCommands,
            slotKinds: slotKinds
        )
    }

    /// Streams one slot's own watch events. Default `maxTurns` matches
    /// upstream v3's `SLOT_WATCH_MAX_TURNS = 10`.
    public func watchSlot(
        sessionID: String,
        slotID: String,
        maxTurns: Int? = 10
    ) async throws -> AsyncThrowingStream<AapSlotWatchEvent, any Error> {
        try await backend.watchSlot(
            sessionID: sessionID,
            slotID: slotID,
            maxTurns: maxTurns
        )
    }
}

extension DeviceTunnelPool {
    /// Returns a read transport bound to the pooled tunnel for `deviceID`.
    public func aapSessionTransport(for deviceID: String) async throws -> AapSessionTransport {
        AapSessionTransport(client: try await aapSessions(for: deviceID))
    }
}
