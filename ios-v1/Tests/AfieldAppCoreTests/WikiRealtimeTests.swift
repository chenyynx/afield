import AfieldClientCore
import AfieldData
import Foundation
import MeshCall
import Testing
@testable import AfieldAppCore

nonisolated final class WikiWatchTestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool { lock.withLock { stored } }
    func set() { lock.withLock { stored = true } }
}

@MainActor
private func waitUntilFlag(
    _ label: String,
    timeout: TimeInterval = 3,
    _ condition: @MainActor () -> Bool
) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() >= deadline {
            Issue.record("Timed out waiting for \(label)")
            return
        }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

@Suite struct WikiRealtimeTests {
    @Test func tunnelWatchEventsMapToWikiChangedHints() {
        let mapped = WikiWatchEventMapper.changeEvent(
            from: FsWatchEvent(
                kind: "changes",
                paths: ["A.md", "sub/B.md"],
                count: 3,
                at: "2026-12-18T07:00:00.000Z"
            )
        )
        #expect(mapped.type == "wiki.changed")
        #expect(mapped.kind == "changes")
        #expect(mapped.paths == ["A.md", "sub/B.md"])
        #expect(mapped.count == 3)
        #expect(mapped.at == "2026-12-18T07:00:00.000Z")

        let resync = WikiWatchEventMapper.changeEvent(
            from: FsWatchEvent(
                kind: "resync",
                paths: [],
                count: 70,
                at: "2026-12-18T07:00:01.000Z"
            )
        )
        #expect(resync.type == "wiki.changed")
        #expect(resync.kind == "resync")
        #expect(resync.paths == [])
        #expect(resync.count == 70)
    }

    @Test func streamAdapterMapsEventsAndPropagatesErrors() async throws {
        var captured: AsyncThrowingStream<FsWatchEvent, Error>.Continuation!
        let source = AsyncThrowingStream<FsWatchEvent, Error> { continuation in
            captured = continuation
        }
        let terminated = WikiWatchTestFlag()
        let mapped = WikiWatchStreamAdapter.map(source, onTermination: { terminated.set() })
        let collector = Task { () -> [V2WikiChangeEvent] in
            var events: [V2WikiChangeEvent] = []
            for try await event in mapped {
                events.append(event)
            }
            return events
        }
        captured.yield(FsWatchEvent(kind: "changes", paths: ["A.md"], count: 1, at: "t1"))
        captured.yield(FsWatchEvent(kind: "resync", paths: [], count: 70, at: "t2"))
        captured.finish()
        let events = try await collector.value
        #expect(events.count == 2)
        #expect(events[0].type == "wiki.changed")
        #expect(events[0].kind == "changes")
        #expect(events[0].paths == ["A.md"])
        #expect(events[1].kind == "resync")
        #expect(events[1].paths == [])
        await waitUntilFlag("adapter termination") { terminated.value }

        var failed: AsyncThrowingStream<FsWatchEvent, Error>.Continuation!
        let failingSource = AsyncThrowingStream<FsWatchEvent, Error> { continuation in
            failed = continuation
        }
        let failing = WikiWatchStreamAdapter.map(failingSource)
        let failureTask = Task { () -> String? in
            do {
                for try await _ in failing {}
                return nil
            } catch let error as MeshCallError {
                return error.code.rawValue
            } catch {
                return "other"
            }
        }
        failed.finish(throwing: MeshCallError(.unavailable, "tunnel lost"))
        #expect(await failureTask.value == "unavailable")
    }

    @Test func accumulatorMergesBatchesAndResyncWins() {
        var accumulator = WikiRealtimeAccumulator()
        #expect(!accumulator.hasPending)
        let emptyCommit = accumulator.commit()
        #expect(emptyCommit == false)

        accumulator.receive(
            V2WikiChangeEvent(type: "wiki.changed", kind: "changes", paths: ["B.md", "A.md"], count: 2, at: "t1")
        )
        accumulator.receive(
            V2WikiChangeEvent(type: "wiki.changed", kind: "changes", paths: ["A.md", "C.md"], count: 2, at: "t2")
        )
        // Frames without the wiki.changed type are ignored.
        accumulator.receive(
            V2WikiChangeEvent(type: "wiki.subscribed", kind: nil, paths: ["ignored.md"], count: nil, at: nil)
        )
        #expect(accumulator.hasPending)
        let mergedCommit = accumulator.commit()
        #expect(mergedCommit)
        #expect(accumulator.paths == ["A.md", "B.md", "C.md"])
        #expect(!accumulator.resync)
        #expect(accumulator.affectsNote("B.md"))
        #expect(!accumulator.affectsNote("D.md"))
        let secondCommit = accumulator.commit()
        #expect(secondCommit == false)

        accumulator.receive(
            V2WikiChangeEvent(type: "wiki.changed", kind: "resync", paths: [], count: 70, at: "t3")
        )
        accumulator.receive(
            V2WikiChangeEvent(type: "wiki.changed", kind: "changes", paths: ["Late.md"], count: 1, at: "t4")
        )
        let resyncCommit = accumulator.commit()
        #expect(resyncCommit)
        #expect(accumulator.resync)
        #expect(accumulator.paths == [])
        #expect(accumulator.affectsNote("Anything.md"))

        accumulator.receive(
            V2WikiChangeEvent(type: "wiki.changed", kind: "changes", paths: ["X.md"], count: 1, at: "t5")
        )
        accumulator.discardPending()
        #expect(!accumulator.hasPending)
        let discardedCommit = accumulator.commit()
        #expect(discardedCommit == false)
    }

    @Test func legacyWikiTicketScopeIsRetired() throws {
        let request = V2WebSocketTicketRequest(
            clientId: "ios",
            scope: V2WebSocketTicketScope(scope: .dashboard)
        )
        let data = try JSONEncoder().encode(request)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let scope = try #require(object["scope"] as? [String: Any])
        #expect(scope["wiki"] == nil)
        #expect(scope["connectorId"] == nil)
        #expect(scope["root"] == nil)
        #expect(scope["phone"] as? Bool == false)
    }
}
