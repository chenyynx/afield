import Foundation
import MeshCall
import AfieldClientCore

// Device-side Connector log models and the bridge to `afield.v1.Logs`.
// The Connector already redacts credentials and caps entry size on disk; the
// client still treats every field as untrusted display text and never writes
// it into the local ClientDiagnosticsLog.

public enum DeviceLogLevel: String, CaseIterable, Codable, Sendable, Hashable, Identifiable {
    case debug
    case info
    case warn
    case error

    public var id: String { rawValue }
}

public struct DeviceLogEntry: Codable, Sendable, Hashable, Identifiable {
    public let seq: Int
    public let timestamp: String
    public let level: String
    public let source: String
    public let message: String
    public let fields: [String: JSONValue]?

    public var id: Int { seq }

    enum CodingKeys: String, CodingKey {
        case seq
        case timestamp = "ts"
        case level
        case source
        case message
        case fields
    }

    public init(
        seq: Int,
        timestamp: String,
        level: String,
        source: String,
        message: String,
        fields: [String: JSONValue]? = nil
    ) {
        self.seq = seq
        self.timestamp = timestamp
        self.level = level
        self.source = source
        self.message = message
        self.fields = fields
    }

    public init(_ entry: LogEntry) {
        self.init(
            seq: entry.seq,
            timestamp: entry.ts,
            level: entry.level,
            source: entry.source,
            message: entry.message,
            fields: entry.fields?.mapValues { JSONValue(mesh: $0) }
        )
    }

    public init(_ entry: LogsListResponseLogEntry) {
        self.init(
            seq: entry.seq,
            timestamp: entry.ts,
            level: entry.level,
            source: entry.source,
            message: entry.message,
            fields: entry.fields?.mapValues { JSONValue(mesh: $0) }
        )
    }

    /// Stable compact JSON for the `fields` map (sorted keys, no escaped slashes).
    public var fieldsText: String? {
        guard let fields, !fields.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(fields),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    public var formattedLine: String {
        var line = "\(timestamp) \(level.uppercased()) [\(source)] \(message)"
        if let fieldsText {
            line += " \(fieldsText)"
        }
        return line
    }
}

public struct DeviceLogsPage: Sendable, Hashable {
    public let entries: [DeviceLogEntry]
    public let hasMore: Bool

    public init(entries: [DeviceLogEntry], hasMore: Bool) {
        self.entries = entries
        self.hasMore = hasMore
    }
}

public struct DeviceLogsFilter: Sendable, Hashable {
    public let minLevel: DeviceLogLevel?
    public let source: String?

    public init(minLevel: DeviceLogLevel? = nil, source: String = "") {
        self.minLevel = minLevel
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        self.source = trimmed.isEmpty ? nil : trimmed
    }
}

/// Transport-shaped error so the watch stream has a Sendable failure type.
public struct DeviceLogsFailure: Error, LocalizedError, Sendable, Equatable {
    public let message: String

    public init(message: String) {
        self.message = message
    }

    public init(_ error: any Error) {
        self.message = error.localizedDescription
    }

    public var errorDescription: String? { message }
}

/// Read side of `afield.v1.Logs`, isolated from the generated MeshCall client
/// so pagination/filtering/live merging can be tested without a tunnel.
public protocol DeviceLogsSource: Sendable {
    func list(limit: Int, beforeSeq: Int?, filter: DeviceLogsFilter) async throws -> DeviceLogsPage
    func watch(
        tail: Int?,
        afterSeq: Int?,
        filter: DeviceLogsFilter
    ) async throws -> AsyncThrowingStream<DeviceLogEntry, any Error>
}

public struct LogsClientDeviceLogsSource: DeviceLogsSource {
    private let client: LogsClient

    public init(client: LogsClient) {
        self.client = client
    }

    public func list(limit: Int, beforeSeq: Int?, filter: DeviceLogsFilter) async throws -> DeviceLogsPage {
        let response = try await client.list(
            limit: limit,
            beforeSeq: beforeSeq,
            minLevel: filter.minLevel?.rawValue,
            source: filter.source
        )
        return DeviceLogsPage(
            entries: response.entries.map { DeviceLogEntry($0) },
            hasMore: response.hasMore
        )
    }

    public func watch(
        tail: Int?,
        afterSeq: Int?,
        filter: DeviceLogsFilter
    ) async throws -> AsyncThrowingStream<DeviceLogEntry, any Error> {
        let stream = try await client.watch(
            tail: tail,
            afterSeq: afterSeq,
            minLevel: filter.minLevel?.rawValue,
            source: filter.source
        )
        return AsyncThrowingStream<DeviceLogEntry, any Error> { continuation in
            let task = Task {
                do {
                    for try await entry in stream {
                        continuation.yield(DeviceLogEntry(entry))
                    }
                    continuation.finish()
                } catch {
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: DeviceLogsFailure(error))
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
