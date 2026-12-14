import Foundation
import AfieldClientCore
import MeshCall
import Testing
@testable import AfieldData

private actor FakeDeviceLogsSource: DeviceLogsSource {
    struct ListCall: Sendable, Equatable {
        let limit: Int
        let beforeSeq: Int?
        let filter: DeviceLogsFilter
    }

    struct WatchCall: Sendable, Equatable {
        let tail: Int?
        let afterSeq: Int?
        let filter: DeviceLogsFilter
    }

    private var listResponses: [Result<DeviceLogsPage, DeviceLogsFailure>]
    private let watchResult: Result<AsyncThrowingStream<DeviceLogEntry, DeviceLogsFailure>, DeviceLogsFailure>
    private(set) var listCalls: [ListCall] = []
    private(set) var watchCalls: [WatchCall] = []

    init(
        listResponses: [Result<DeviceLogsPage, DeviceLogsFailure>],
        watchResult: Result<AsyncThrowingStream<DeviceLogEntry, DeviceLogsFailure>, DeviceLogsFailure> = .success(
            AsyncThrowingStream<DeviceLogEntry, DeviceLogsFailure> { $0.finish() }
        )
    ) {
        self.listResponses = listResponses
        self.watchResult = watchResult
    }

    func list(limit: Int, beforeSeq: Int?, filter: DeviceLogsFilter) async throws -> DeviceLogsPage {
        listCalls.append(ListCall(limit: limit, beforeSeq: beforeSeq, filter: filter))
        guard !listResponses.isEmpty else {
            return DeviceLogsPage(entries: [], hasMore: false)
        }
        return try listResponses.removeFirst().get()
    }

    func watch(
        tail: Int?,
        afterSeq: Int?,
        filter: DeviceLogsFilter
    ) async throws -> AsyncThrowingStream<DeviceLogEntry, DeviceLogsFailure> {
        watchCalls.append(WatchCall(tail: tail, afterSeq: afterSeq, filter: filter))
        return try watchResult.get()
    }
}

private func logEntry(
    _ seq: Int,
    level: String = "info",
    source: String = "router",
    message: String? = nil,
    fields: [String: JSONValue]? = nil
) -> DeviceLogEntry {
    DeviceLogEntry(
        seq: seq,
        timestamp: "2026-12-15T00:00:\(String(format: "%02d", seq % 60)).000Z",
        level: level,
        source: source,
        message: message ?? "entry \(seq)",
        fields: fields
    )
}

private final class StreamBox: @unchecked Sendable {
    var continuation: AsyncThrowingStream<DeviceLogEntry, DeviceLogsFailure>.Continuation?
}

private func makeStream() -> (
    stream: AsyncThrowingStream<DeviceLogEntry, DeviceLogsFailure>,
    continuation: AsyncThrowingStream<DeviceLogEntry, DeviceLogsFailure>.Continuation
) {
    let box = StreamBox()
    let stream = AsyncThrowingStream<DeviceLogEntry, DeviceLogsFailure> { continuation in
        box.continuation = continuation
    }
    guard let continuation = box.continuation else {
        fatalError("AsyncThrowingStream builder did not provide a continuation")
    }
    return (stream, continuation)
}

@Suite @MainActor
struct DeviceLogsModelTests {
    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return condition()
    }

    @Test func loadsLatestPageThenOlderPagesWithServerFilters() async throws {
        let streamPair = makeStream()
        streamPair.continuation.finish()
        let filter = DeviceLogsFilter(minLevel: .warn, source: " Router ")
        #expect(filter.source == "Router")
        #expect(DeviceLogsFilter(source: "   ").source == nil)

        let source = FakeDeviceLogsSource(
            listResponses: [
                .success(DeviceLogsPage(entries: [logEntry(10), logEntry(11)], hasMore: true)),
                .success(DeviceLogsPage(entries: [logEntry(8), logEntry(9), logEntry(10)], hasMore: false)),
            ],
            watchResult: .success(streamPair.stream)
        )
        let model = DeviceLogsModel(source: source, pageSize: 2)

        await model.refresh(filter: filter)
        #expect(model.entries.map(\.seq) == [10, 11])
        #expect(model.hasMore)
        #expect(model.phase == .live)

        let listCalls = await source.listCalls
        let firstCall = try #require(listCalls.first)
        #expect(firstCall.limit == 2)
        #expect(firstCall.beforeSeq == nil)
        #expect(firstCall.filter.minLevel == .warn)
        #expect(firstCall.filter.source == "Router")

        await model.loadOlder()
        #expect(model.entries.map(\.seq) == [8, 9, 10, 11])
        #expect(!model.hasMore)

        let allListCalls = await source.listCalls
        let secondCall = try #require(allListCalls.last)
        #expect(secondCall.beforeSeq == 10)
        #expect(secondCall.filter == filter)

        for _ in 0..<100 {
            let calls = await source.watchCalls
            if !calls.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let watchCalls = await source.watchCalls
        let watchCall = try #require(watchCalls.first)
        #expect(watchCall.tail == nil)
        #expect(watchCall.afterSeq == 11)
        #expect(watchCall.filter == filter)
        model.stop()
    }

    @Test func liveWatchMergesOutOfOrderAndDeduplicates() async throws {
        let streamPair = makeStream()
        let source = FakeDeviceLogsSource(
            listResponses: [
                .success(DeviceLogsPage(entries: [logEntry(10), logEntry(11)], hasMore: false)),
            ],
            watchResult: .success(streamPair.stream)
        )
        let model = DeviceLogsModel(source: source)
        await model.refresh(filter: DeviceLogsFilter())

        streamPair.continuation.yield(logEntry(13))
        streamPair.continuation.yield(logEntry(12))
        streamPair.continuation.yield(logEntry(12))
        let didMerge = await waitUntil { model.entries.map(\.seq) == [10, 11, 12, 13] }
        #expect(didMerge)

        streamPair.continuation.finish()
        model.stop()
    }

    @Test func watchFailureKeepsLoadedEntriesAndSurfacesError() async throws {
        let streamPair = makeStream()
        let source = FakeDeviceLogsSource(
            listResponses: [
                .success(DeviceLogsPage(entries: [logEntry(10), logEntry(11)], hasMore: false)),
            ],
            watchResult: .success(streamPair.stream)
        )
        let model = DeviceLogsModel(source: source)
        await model.refresh(filter: DeviceLogsFilter())

        streamPair.continuation.finish(throwing: DeviceLogsFailure(message: "offline"))
        let didFail = await waitUntil { model.errorMessage == "offline" }
        #expect(didFail)
        #expect(model.entries.map(\.seq) == [10, 11])
        #expect(model.phase == .live)
        model.stop()
    }

    @Test func initialListFailureSkipsWatchAndSurfacesFailure() async throws {
        let source = FakeDeviceLogsSource(
            listResponses: [.failure(DeviceLogsFailure(message: "device offline"))]
        )
        let model = DeviceLogsModel(source: source)
        await model.refresh(filter: DeviceLogsFilter(minLevel: .error))

        #expect(model.phase == .failed("device offline"))
        #expect(model.entries.isEmpty)
        #expect(!model.hasMore)
        let watchCalls = await source.watchCalls
        #expect(watchCalls.isEmpty)
        model.stop()
    }

    @Test func mapsGeneratedLogEntriesAndFormatsPortableLines() throws {
        let generated = LogEntry(
            seq: 7,
            ts: "2026-12-15T00:00:07.000Z",
            level: "warn",
            source: "router",
            message: "retry scheduled",
            fields: ["b": .string("x/y"), "a": .int(1)]
        )
        let entry = DeviceLogEntry(generated)
        #expect(entry.id == 7)
        #expect(entry.fieldsText == "{\"a\":1,\"b\":\"x/y\"}")
        #expect(entry.formattedLine
            == "2026-12-15T00:00:07.000Z WARN [router] retry scheduled {\"a\":1,\"b\":\"x/y\"}")

        let listEntry = LogsListResponseLogEntry(
            seq: 8,
            ts: "2026-12-15T00:00:08.000Z",
            level: "info",
            source: "aap",
            message: "snapshot",
            fields: nil
        )
        let mapped = DeviceLogEntry(listEntry)
        #expect(mapped.fieldsText == nil)
        #expect(mapped.formattedLine == "2026-12-15T00:00:08.000Z INFO [aap] snapshot")
    }
}
