import AfieldClientCore
import Foundation
import MeshCall
import Testing

private func makeDevice(
    id: String,
    name: String = "Mac",
    presence: String = "online",
    ownership: String? = nil
) -> ListDevicesResponseDeviceRecord {
    ListDevicesResponseDeviceRecord(
        id: id,
        name: name,
        platform: "macos",
        connectorVersion: "0.1.0",
        modeHint: "normal",
        presence: presence,
        createdAt: "2026-12-01T00:00:00Z",
        lastSeenAt: "2026-12-15T00:00:00Z",
        ownership: ownership
    )
}

private actor FakeDeviceSource: ControlDeviceSource {
    enum WatchStep: Sendable {
        case events([WatchDevicesEvent])
        case failure(String)
    }

    private var listResult: Result<[ListDevicesResponseDeviceRecord], ControlDeviceError>
    private var watchSteps: [WatchStep]
    private(set) var listCalls = 0
    private(set) var watchCalls = 0

    init(
        list: Result<[ListDevicesResponseDeviceRecord], ControlDeviceError> = .success([]),
        watchSteps: [WatchStep] = []
    ) {
        self.listResult = list
        self.watchSteps = watchSteps
    }

    func listDevices() async throws -> [ListDevicesResponseDeviceRecord] {
        listCalls += 1
        return try listResult.get()
    }

    func watchDevices() async throws -> AsyncThrowingStream<WatchDevicesEvent, any Error> {
        watchCalls += 1
        guard !watchSteps.isEmpty else {
            return AsyncThrowingStream<WatchDevicesEvent, any Error> { $0.finish() }
        }
        let step = watchSteps[min(watchCalls - 1, watchSteps.count - 1)]
        switch step {
        case let .failure(message):
            throw ControlDeviceError(message: message)
        case let .events(events):
            let call = watchCalls
            return AsyncThrowingStream<WatchDevicesEvent, any Error> { continuation in
                for event in events { continuation.yield(event) }
                // The last step stays open so the reconnect loop waits on it
                // instead of immediately re-listing an empty fake device set.
                if call < watchSteps.count { continuation.finish() }
            }
        }
    }
}

@Suite("ControlDeviceDirectory")
struct ControlDeviceDirectoryTests {
    @Test("snapshot replaces the list, deduplicates ids, and reports removed devices")
    func snapshotReplacesAndReportsRemoved() async {
        let source = FakeDeviceSource()
        let directory = ControlDeviceDirectory(source: source)
        let first = await directory.applySnapshot([makeDevice(id: "a"), makeDevice(id: "b")])
        #expect(first?.change == .snapshot(removedDeviceIDs: []))
        #expect(first?.devices.map(\.id) == ["a", "b"])

        let second = await directory.applySnapshot([
            makeDevice(id: "b", name: "Renamed"),
            makeDevice(id: "c"),
            makeDevice(id: "c", name: "Duplicate"),
        ])
        #expect(second?.change == .snapshot(removedDeviceIDs: ["a"]))
        #expect(second?.devices.map(\.id) == ["b", "c"])
        #expect(second?.devices.first?.name == "Renamed")
        #expect(second?.devices.last?.name == "Duplicate")

        let unchanged = await directory.applySnapshot([
            makeDevice(id: "b", name: "Renamed"),
            makeDevice(id: "c", name: "Duplicate"),
        ])
        #expect(unchanged == nil)
    }

    @Test("watch events upsert in place, append new devices, and remove by id")
    func watchEventsUpsertAndRemove() async {
        let source = FakeDeviceSource()
        let directory = ControlDeviceDirectory(source: source)
        await directory.applySnapshot([makeDevice(id: "a"), makeDevice(id: "b")])

        let updatedA = makeDevice(id: "a", presence: "offline")
        let upsertA = await directory.apply(WatchDevicesEvent(type: "upsert", device: updatedA))
        #expect(upsertA?.change == .upsert(previous: makeDevice(id: "a"), device: updatedA))
        #expect(upsertA?.devices.map(\.id) == ["a", "b"])

        let repeated = await directory.apply(WatchDevicesEvent(type: "upsert", device: updatedA))
        #expect(repeated == nil)

        let appended = await directory.apply(WatchDevicesEvent(type: "upsert", device: makeDevice(id: "c")))
        #expect(appended?.change == .upsert(previous: nil, device: makeDevice(id: "c")))
        #expect(appended?.devices.map(\.id) == ["a", "b", "c"])

        let removed = await directory.apply(WatchDevicesEvent(type: "remove", deviceID: "b"))
        #expect(removed?.change == .removed(deviceID: "b", previous: makeDevice(id: "b")))
        #expect(removed?.devices.map(\.id) == ["a", "c"])

        let removeMissing = await directory.apply(WatchDevicesEvent(type: "remove", deviceID: "missing"))
        #expect(removeMissing == nil)
        let unknown = await directory.apply(WatchDevicesEvent(type: "unknown"))
        #expect(unknown == nil)
        let emptyUpsert = await directory.apply(WatchDevicesEvent(type: "upsert"))
        #expect(emptyUpsert == nil)
    }

    @Test("refresh lists devices, applies a snapshot, and emits it on updates()")
    func refreshEmitsSnapshot() async throws {
        let source = FakeDeviceSource(list: .success([makeDevice(id: "a"), makeDevice(id: "b")]))
        let directory = ControlDeviceDirectory(source: source)
        let stream = await directory.updates()
        let devices = try await directory.refresh()
        #expect(devices.map(\.id) == ["a", "b"])
        let current = await directory.currentDevices()
        #expect(current.map(\.id) == ["a", "b"])

        var iterator = stream.makeAsyncIterator()
        let event = await iterator.next()
        #expect(event == .changed(DeviceDirectoryUpdate(
            change: .snapshot(removedDeviceIDs: []),
            devices: [makeDevice(id: "a"), makeDevice(id: "b")]
        )))
        let listCalls = await source.listCalls
        #expect(listCalls == 1)
        await directory.stop()
    }

    @Test("refresh surfaces the MeshCall message")
    func refreshSurfacesMeshCallMessage() async {
        let source = FakeDeviceSource(list: .failure(ControlDeviceError(message: "list failed")))
        let directory = ControlDeviceDirectory(source: source)
        do {
            _ = try await directory.refresh()
            Issue.record("refresh should throw")
        } catch let error as ControlDeviceError {
            #expect(error.message == "list failed")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(ControlDeviceError(MeshCallError(.unavailable, "router down")).message == "router down")
    }

    @Test("watch loop retries after a failure and delivers the next stream's events")
    func watchLoopRetriesAfterFailure() async {
        let device = makeDevice(id: "b")
        let source = FakeDeviceSource(
            list: .success([]),
            watchSteps: [
                .failure("stream down"),
                .events([WatchDevicesEvent(type: "upsert", device: device)]),
            ]
        )
        let directory = ControlDeviceDirectory(
            source: source,
            retry: .init(initialDelay: .milliseconds(1), maximumDelay: .milliseconds(2), healthyStreamDuration: .seconds(1))
        )
        let stream = await directory.updates()
        await directory.start()
        var iterator = stream.makeAsyncIterator()
        var changed: DeviceDirectoryUpdate?
        for _ in 0..<6 {
            guard let event = await iterator.next() else { break }
            if case let .changed(update) = event {
                changed = update
                break
            }
        }
        #expect(changed?.change == .upsert(previous: nil, device: device))
        #expect(changed?.devices.map(\.id) == ["b"])
        let watchCalls = await source.watchCalls
        #expect(watchCalls >= 2)
        await directory.stop()
    }

    @Test("replacing the updates stream finishes the previous consumer")
    func replacingUpdatesFinishesPrevious() async throws {
        let source = FakeDeviceSource(list: .success([makeDevice(id: "a")]))
        let directory = ControlDeviceDirectory(source: source)
        let first = await directory.updates()
        let second = await directory.updates()
        var firstIterator = first.makeAsyncIterator()
        let firstEvent = await firstIterator.next()
        #expect(firstEvent == nil)

        _ = try await directory.refresh()
        var secondIterator = second.makeAsyncIterator()
        let secondEvent = await secondIterator.next()
        if case let .changed(update)? = secondEvent {
            #expect(update.devices.map(\.id) == ["a"])
        } else {
            Issue.record("expected a changed event, got \(String(describing: secondEvent))")
        }
        await directory.stop()
    }

    @Test("stop finishes the updates stream and cancels the loop")
    func stopFinishesStream() async {
        let source = FakeDeviceSource(
            list: .success([]),
            watchSteps: [.events([])]
        )
        let directory = ControlDeviceDirectory(
            source: source,
            retry: .init(initialDelay: .seconds(10), maximumDelay: .seconds(10), healthyStreamDuration: .seconds(1))
        )
        let stream = await directory.updates()
        await directory.start()
        await directory.stop()
        var iterator = stream.makeAsyncIterator()
        let event = await iterator.next()
        #expect(event == nil)
    }
}
