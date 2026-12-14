import Foundation
import Observation

public enum DeviceLogsPhase: Sendable, Equatable {
    case idle
    case loading
    case live
    case failed(String)
}

/// Page-loading and live-watch state for one Connector's logs.
///
/// The Connector returns newest-matching pages in ascending seq order; older
/// pages are requested with `beforeSeq` equal to the oldest held entry, and
/// the live stream resumes after the newest held seq. Every merge dedupes by
/// seq so a reconnect replay never duplicates rows.
@MainActor
@Observable
public final class DeviceLogsModel {
    public private(set) var entries: [DeviceLogEntry] = []
    public private(set) var hasMore = false
    public private(set) var isLoading = false
    public private(set) var isLoadingOlder = false
    public private(set) var phase: DeviceLogsPhase = .idle
    public private(set) var errorMessage: String?
    public private(set) var filter = DeviceLogsFilter()

    @ObservationIgnored private let source: any DeviceLogsSource
    @ObservationIgnored private let pageSize: Int
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var watchTask: Task<Void, Never>?

    public init(source: any DeviceLogsSource, pageSize: Int = 200) {
        self.source = source
        self.pageSize = pageSize
    }

    public var exportText: String {
        guard !entries.isEmpty else { return "" }
        return entries.map(\.formattedLine).joined(separator: "\n") + "\n"
    }

    public func refresh(filter: DeviceLogsFilter) async {
        stop()
        generation += 1
        let gen = generation
        self.filter = filter
        entries = []
        hasMore = false
        errorMessage = nil
        phase = .loading
        isLoading = true
        defer {
            if generation == gen { isLoading = false }
        }
        do {
            let page = try await source.list(limit: pageSize, beforeSeq: nil, filter: filter)
            guard generation == gen, !Task.isCancelled else { return }
            entries = page.entries.sorted { $0.seq < $1.seq }
            hasMore = page.hasMore && !page.entries.isEmpty
            phase = .live
            startWatch(filter: filter, generation: gen)
        } catch {
            guard generation == gen else { return }
            phase = .failed(error.localizedDescription)
        }
    }

    public func loadOlder() async {
        guard hasMore, !isLoadingOlder, let oldestSeq = entries.first?.seq else { return }
        let gen = generation
        let currentFilter = filter
        isLoadingOlder = true
        defer {
            if generation == gen { isLoadingOlder = false }
        }
        do {
            let page = try await source.list(
                limit: pageSize,
                beforeSeq: oldestSeq,
                filter: currentFilter
            )
            guard generation == gen else { return }
            entries = Self.merge(page.entries, entries)
            hasMore = page.hasMore && !page.entries.isEmpty
        } catch {
            guard generation == gen else { return }
            errorMessage = error.localizedDescription
        }
    }

    public func stop() {
        generation += 1
        watchTask?.cancel()
        watchTask = nil
    }

    private func startWatch(filter: DeviceLogsFilter, generation gen: Int) {
        watchTask?.cancel()
        let source = self.source
        let afterSeq = entries.last?.seq
        watchTask = Task { @MainActor [weak self, source] in
            do {
                let stream = try await source.watch(tail: nil, afterSeq: afterSeq, filter: filter)
                guard let self, self.generation == gen, !Task.isCancelled else { return }
                for try await entry in stream {
                    guard let self else { return }
                    guard self.generation == gen, !Task.isCancelled else { return }
                    self.entries = Self.merge(self.entries, [entry])
                }
                guard self.generation == gen, !Task.isCancelled else { return }
                self.errorMessage = String(localized: "Live stream closed.")
            } catch is CancellationError {
            } catch let failure as DeviceLogsFailure {
                self?.streamFailed(failure.message, generation: gen)
            } catch {
                self?.streamFailed(error.localizedDescription, generation: gen)
            }
        }
    }

    private func streamFailed(_ message: String, generation gen: Int) {
        guard generation == gen else { return }
        errorMessage = message
    }

    private nonisolated static func merge(
        _ first: [DeviceLogEntry],
        _ second: [DeviceLogEntry]
    ) -> [DeviceLogEntry] {
        var bySeq: [Int: DeviceLogEntry] = [:]
        bySeq.reserveCapacity(first.count + second.count)
        for entry in first { bySeq[entry.seq] = entry }
        for entry in second { bySeq[entry.seq] = entry }
        return bySeq.values.sorted { $0.seq < $1.seq }
    }
}
