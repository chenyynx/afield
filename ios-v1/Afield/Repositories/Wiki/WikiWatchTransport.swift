import AfieldClientCore
import AfieldData
import Foundation
import MeshCall

/// One live change feed for an open Wiki vault over the owner device tunnel.
/// Cancelling it cancels the connector's `fs_watch` stream (and its watcher).
nonisolated protocol WikiWatchFeed: Sendable {
    func events() -> AsyncThrowingStream<V2WikiChangeEvent, Error>
    func cancel() async
}

/// Opens `afield.v1.Device/fs_watch` streams for Wiki vaults.
nonisolated protocol WikiWatchTransport: Sendable {
    func watch(connectorId: V2ConnectorID, root: String) async throws -> (any WikiWatchFeed)?
}

/// Maps the connector's `fs_watch` event onto the `wiki.changed` hint the Wiki
/// model already accumulates: the phone always re-scans, so only the batch
/// (paths or resync) matters.
nonisolated enum WikiWatchEventMapper {
    static func changeEvent(from event: FsWatchEvent) -> V2WikiChangeEvent {
        V2WikiChangeEvent(
            type: "wiki.changed",
            kind: event.kind,
            paths: event.paths,
            count: event.count,
            at: event.at
        )
    }
}

/// Adapts any `fs_watch` event sequence to the `V2WikiChangeEvent` stream the
/// Wiki model consumes. Cancellation (task cancel or iterator drop) cancels
/// the source through `onTermination`.
nonisolated enum WikiWatchStreamAdapter {
    static func map<Source: AsyncSequence & Sendable>(
        _ source: Source,
        onTermination: @escaping @Sendable () async -> Void = {}
    ) -> AsyncThrowingStream<V2WikiChangeEvent, Error> where Source.Element == FsWatchEvent {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            let task = Task {
                do {
                    for try await event in source {
                        if Task.isCancelled { break }
                        continuation.yield(WikiWatchEventMapper.changeEvent(from: event))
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
                Task { await onTermination() }
            }
        }
    }
}

/// One `ServerStream<FsWatchEvent>` adapted to the Wiki feed seam.
nonisolated final class MeshCallWikiWatchFeed: WikiWatchFeed, @unchecked Sendable {
    private let stream: ServerStream<FsWatchEvent>

    init(stream: ServerStream<FsWatchEvent>) {
        self.stream = stream
    }

    func events() -> AsyncThrowingStream<V2WikiChangeEvent, Error> {
        let stream = self.stream
        return WikiWatchStreamAdapter.map(stream, onTermination: { await stream.cancel() })
    }

    func cancel() async {
        await stream.cancel()
    }
}

/// Owner-tunnel transport: opens `fs_watch` for the vault root on the paired
/// connector's `DeviceClient`. No server ticket or WebSocket is involved; the
/// events travel inside the owner tunnel (E2EE in encrypted mode).
nonisolated struct DeviceWikiWatchTransport: WikiWatchTransport {
    let runtime: V1SessionRuntime

    func watch(connectorId: V2ConnectorID, root: String) async throws -> (any WikiWatchFeed)? {
        let client = try await runtime.pool.deviceClient(for: connectorId)
        let stream = try await client.fsWatch(path: root)
        return MeshCallWikiWatchFeed(stream: stream)
    }
}
