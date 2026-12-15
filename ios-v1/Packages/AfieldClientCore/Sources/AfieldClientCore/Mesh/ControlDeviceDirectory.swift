// v1 Control-plane device directory: `list_devices` + `watch_devices` state
// with reconnect backoff. Mirrors the device-list portion of web-v1's
// `watch_devices` loop without any UI dependency.

import Foundation
import MeshCall

public protocol ControlDeviceSource: Sendable {
    func listDevices() async throws -> [ListDevicesResponseDeviceRecord]
    func watchDevices() async throws -> AsyncThrowingStream<WatchDevicesEvent, any Error>
}

/// Bridges the generated `ControlPlaneClient` stream into a cancellable
/// `AsyncThrowingStream` so the directory (and tests) never touch MeshCall
/// stream types directly.
public struct ControlPlaneDeviceSource: ControlDeviceSource {
    private let client: ControlPlaneClient

    public init(client: ControlPlaneClient) {
        self.client = client
    }

    public func listDevices() async throws -> [ListDevicesResponseDeviceRecord] {
        try await client.listDevices()
    }

    public func watchDevices() async throws -> AsyncThrowingStream<WatchDevicesEvent, any Error> {
        let stream = try await client.watchDevices()
        return AsyncThrowingStream<WatchDevicesEvent, any Error> { continuation in
            let task = Task {
                do {
                    for try await event in stream {
                        continuation.yield(event)
                    }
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

/// User-facing error for device directory calls. MeshCall errors carry a
/// server message in `.message` that `localizedDescription` does not expose.
public struct ControlDeviceError: Error, LocalizedError, Sendable, Equatable {
    public let message: String
    /// MeshCall protocol/application error code when the failure came from RPC.
    public let code: String?
    /// MeshCall `details.reason` (for example `stale` or `already_exists`) when present.
    public let reason: String?

    public init(message: String) {
        self.message = message
        self.code = nil
        self.reason = nil
    }

    public init(_ error: any Error) {
        if let mesh = error as? MeshCallError {
            let trimmed = mesh.message.trimmingCharacters(in: .whitespacesAndNewlines)
            self.message = trimmed.isEmpty ? String(localized: "The server rejected the request.") : trimmed
            self.code = mesh.code.rawValue
            self.reason = mesh.reason
        } else {
            let trimmed = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            self.message = trimmed.isEmpty ? String(localized: "The server rejected the request.") : trimmed
            self.code = nil
            self.reason = nil
        }
    }

    public var errorDescription: String? { message }
}

public enum DeviceDirectoryChange: Equatable, Sendable {
    /// Full replacement; `removedDeviceIDs` are the previously known devices
    /// absent from the new snapshot, in their previous order.
    case snapshot(removedDeviceIDs: [String])
    case upsert(previous: ListDevicesResponseDeviceRecord?, device: ListDevicesResponseDeviceRecord)
    case removed(deviceID: String, previous: ListDevicesResponseDeviceRecord?)
}

public struct DeviceDirectoryUpdate: Equatable, Sendable {
    public let change: DeviceDirectoryChange
    /// Full current device list (server order preserved, unique ids).
    public let devices: [ListDevicesResponseDeviceRecord]

    public init(change: DeviceDirectoryChange, devices: [ListDevicesResponseDeviceRecord]) {
        self.change = change
        self.devices = devices
    }
}

public enum DeviceDirectoryEvent: Equatable, Sendable {
    case changed(DeviceDirectoryUpdate)
    case failed(message: String)
}

public actor ControlDeviceDirectory {
    public struct RetryPolicy: Sendable {
        public var initialDelay: Duration
        public var maximumDelay: Duration
        public var healthyStreamDuration: Duration

        public init(
            initialDelay: Duration = .seconds(1),
            maximumDelay: Duration = .seconds(15),
            healthyStreamDuration: Duration = .seconds(5)
        ) {
            self.initialDelay = initialDelay
            self.maximumDelay = maximumDelay
            self.healthyStreamDuration = healthyStreamDuration
        }
    }

    private let source: any ControlDeviceSource
    private let retry: RetryPolicy
    private let sleep: @Sendable (Duration) async throws -> Void
    private var devices: [ListDevicesResponseDeviceRecord] = []
    private var continuation: AsyncStream<DeviceDirectoryEvent>.Continuation?
    private var continuationID: UUID?
    private var loopTask: Task<Void, Never>?
    private var loopID: UUID?

    /// `sleep` is optional instead of a defaulted async closure literal:
    /// Xcode 26 debug builds miscompile defaulted async closure arguments into
    /// client objects with a different async context size, corrupting the task
    /// allocator ("freed pointer was not the last allocation").
    public init(
        source: any ControlDeviceSource,
        retry: RetryPolicy = RetryPolicy(),
        sleep: (@Sendable (Duration) async throws -> Void)? = nil
    ) {
        self.source = source
        self.retry = retry
        self.sleep = sleep ?? { duration in
            try await Task<Never, Never>.sleep(for: duration)
        }
    }

    /// One consumer stream. Calling again replaces the previous continuation
    /// (used after a stop/start cycle across background transitions). The
    /// buffer keeps only the newest event: updates are full snapshots.
    public func updates() -> AsyncStream<DeviceDirectoryEvent> {
        // Finish any previous consumer stream so a cancelled for-await loop
        // wakes up instead of staying suspended after a re-attach.
        continuation?.finish()
        let id = UUID()
        var captured: AsyncStream<DeviceDirectoryEvent>.Continuation!
        let stream = AsyncStream<DeviceDirectoryEvent>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            captured = continuation
        }
        continuation = captured
        continuationID = id
        captured.onTermination = { [weak self] _ in
            Task { await self?.detachContinuation(id) }
        }
        return stream
    }

    private func detachContinuation(_ id: UUID) {
        guard continuationID == id else { return }
        continuation = nil
        continuationID = nil
    }

    public func currentDevices() -> [ListDevicesResponseDeviceRecord] {
        devices
    }

    /// Fetches `list_devices` and applies it as a full snapshot. Used by the
    /// dashboard pull-to-refresh; the watch loop also calls it on reconnect.
    @discardableResult
    public func refresh() async throws -> [ListDevicesResponseDeviceRecord] {
        let list: [ListDevicesResponseDeviceRecord]
        do {
            list = try await source.listDevices()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ControlDeviceError(error)
        }
        if let update = applySnapshot(list) {
            emit(.changed(update))
        }
        return devices
    }

    public func start() {
        if loopTask == nil {
            let id = UUID()
            loopID = id
            loopTask = Task { [weak self] in
                await self?.runLoop(id: id)
            }
        } else {
            // Re-attached after background/offline: catch up with one list
            // snapshot even though the watch stream is still running.
            Task { [weak self] in
                _ = try? await self?.refresh()
            }
        }
    }

    public func stop() {
        loopID = nil
        loopTask?.cancel()
        loopTask = nil
        continuation?.finish()
        continuation = nil
        continuationID = nil
    }

    // MARK: - State machine

    @discardableResult
    public func applySnapshot(_ incoming: [ListDevicesResponseDeviceRecord]) -> DeviceDirectoryUpdate? {
        let deduped = Self.deduplicate(incoming)
        let incomingIDs = Set(deduped.map(\.id))
        let removed = devices.map(\.id).filter { !incomingIDs.contains($0) }
        guard deduped != devices else { return nil }
        devices = deduped
        return DeviceDirectoryUpdate(change: .snapshot(removedDeviceIDs: removed), devices: devices)
    }

    @discardableResult
    public func apply(_ event: WatchDevicesEvent) -> DeviceDirectoryUpdate? {
        switch event.type {
        case "snapshot":
            return applySnapshot(event.devices ?? [])
        case "upsert":
            guard let device = event.device else { return nil }
            let index = devices.firstIndex { $0.id == device.id }
            let previous = index.map { devices[$0] }
            guard previous != device else { return nil }
            if let index {
                devices[index] = device
            } else {
                devices.append(device)
            }
            return DeviceDirectoryUpdate(
                change: .upsert(previous: previous, device: device),
                devices: devices
            )
        case "remove":
            guard let deviceID = event.deviceID,
                  let index = devices.firstIndex(where: { $0.id == deviceID })
            else { return nil }
            let previous = devices.remove(at: index)
            return DeviceDirectoryUpdate(
                change: .removed(deviceID: deviceID, previous: previous),
                devices: devices
            )
        default:
            return nil
        }
    }

    private static func deduplicate(
        _ incoming: [ListDevicesResponseDeviceRecord]
    ) -> [ListDevicesResponseDeviceRecord] {
        var order: [String] = []
        var byID: [String: ListDevicesResponseDeviceRecord] = [:]
        for device in incoming {
            if byID[device.id] == nil { order.append(device.id) }
            byID[device.id] = device
        }
        return order.compactMap { byID[$0] }
    }

    private func emit(_ event: DeviceDirectoryEvent) {
        continuation?.yield(event)
    }

    private func retryDelay(_ attempt: Int) -> Duration {
        var delay = retry.initialDelay
        for _ in 0..<min(attempt, 4) {
            delay = min(delay + delay, retry.maximumDelay)
        }
        return min(delay, retry.maximumDelay)
    }

    private func runLoop(id: UUID) async {
        var attempt = 0
        while !Task.isCancelled {
            let started = ContinuousClock.now
            do {
                do {
                    _ = try await refresh()
                } catch is CancellationError {
                    break
                } catch {
                    emit(.failed(message: ControlDeviceError(error).message))
                }
                try Task.checkCancellation()
                let stream = try await source.watchDevices()
                for try await event in stream {
                    if Task.isCancelled { break }
                    if let update = apply(event) {
                        emit(.changed(update))
                    }
                }
                if Task.isCancelled { break }
            } catch is CancellationError {
                break
            } catch {
                if Task.isCancelled { break }
                emit(.failed(message: ControlDeviceError(error).message))
            }
            if Task.isCancelled { break }
            if ContinuousClock.now - started >= retry.healthyStreamDuration {
                attempt = 0
            }
            let delay = retryDelay(attempt)
            attempt += 1
            do {
                try await sleep(delay)
            } catch {
                break
            }
        }
        if loopID == id {
            loopID = nil
            loopTask = nil
        }
    }
}
