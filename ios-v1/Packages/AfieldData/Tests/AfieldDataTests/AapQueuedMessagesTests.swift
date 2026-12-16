import AfieldClientCore
import Foundation
import MeshCall
import Testing
@testable import AfieldData

@Suite struct AapQueuedMessagesTests {
    private func snapshotEvent(_ snapshot: AapSnapshot) throws -> AapWatchEvent {
        let json = String(data: try JSONEncoder().encode(snapshot), encoding: .utf8)!
        return try AapFixtures.decodeJSON(AapWatchEvent.self, from: "{\"type\":\"snapshot\",\"snapshot\":\(json)}")
    }

    private func queuedUpsertEvent(_ queued: [AAPQueuedMessage]) throws -> AapWatchEvent {
        let json = String(data: try JSONEncoder().encode(queued), encoding: .utf8)!
        return try AapFixtures.decodeJSON(
            AapWatchEvent.self,
            from: "{\"type\":\"queued_upsert\",\"queued\":\(json)}"
        )
    }

    private func queuedPayload(_ event: AapSyntheticSessionEvent) throws -> [AapMappedQueuedMessage] {
        let raw = try #require(event.payload["queued"])
        return try raw.decode(as: [AapMappedQueuedMessage].self)
    }

    @Test func snapshotQueuedMapsTextAttachmentsAndCommand() throws {
        var snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        snapshot.queued = [
            AAPQueuedMessage(
                id: "q_1",
                clientMsgID: "c_1",
                parts: [
                    .text("hello queued"),
                    .attachment(path: "/tmp/pic.png", mediaType: "image/png", name: "pic.png", sizeBytes: 42),
                    .fileRef(path: "/repo/README.md", label: "README.md"),
                ],
                command: AAPCommandInvocation(id: "cmd_1", name: "review", args: "--fast"),
                createdAt: "2026-12-15T00:00:01.000Z"
            )
        ]
        var adapter = AapSessionLiveAdapter()
        let mapped = adapter.loadSnapshot(snapshot, context: AapFixtures.context)
        #expect(mapped.session.changesSupported == false)
        #expect(mapped.serverQueued.count == 1)
        let queued = try #require(mapped.serverQueued.first)
        #expect(queued.id == "q_1")
        #expect(queued.clientMsgID == "c_1")
        #expect(queued.createdAt == "2026-12-15T00:00:01.000Z")
        #expect(queued.origin == AapMappedQueuedMessage.serverOrigin)

        let message = V2MessageContent(rawContent: queued.content)
        #expect(message.text == "hello queued")
        #expect(message.attachments.count == 2)
        #expect(message.attachments[0].fileId == "/tmp/pic.png")
        #expect(message.attachments[0].raw["path"]?.stringValue == "/tmp/pic.png")
        #expect(message.attachments[0].name == "pic.png")
        #expect(message.attachments[0].mediaType == "image/png")
        #expect(message.attachments[0].size == 42)
        #expect(message.attachments[1].fileId == "/repo/README.md")
        #expect(message.attachments[1].name == "README.md")
        #expect(queued.content["command"]?["name"]?.stringValue == "review")
        #expect(queued.content["parts"]?.arrayValue?.count == 2)

        // A seeded adapter and the same snapshot must not re-emit queued.
        let events = adapter.ingest(try snapshotEvent(snapshot), context: AapFixtures.context)
        #expect(events.isEmpty)
    }

    @Test func queuedUpsertEmitsAddReplaceRemoveAndDeduplicates() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        var adapter = AapSessionLiveAdapter()
        adapter.loadSnapshot(snapshot, context: AapFixtures.context)

        let first = AAPQueuedMessage(
            id: "q_a",
            clientMsgID: "c_a",
            parts: [.text("first")],
            createdAt: "2026-12-15T00:01:00.000Z"
        )
        let add = adapter.ingest(try queuedUpsertEvent([first]), context: AapFixtures.context)
        #expect(add.map(\.type) == ["session.queued.updated"])
        let addEvent = try #require(add.first)
        let added = try queuedPayload(addEvent)
        #expect(added.map(\.id) == ["q_a"])
        let addedMessage = try #require(added.first)
        #expect(V2MessageContent(rawContent: addedMessage.content).text == "first")

        // Unchanged queued_upsert is a no-op.
        let duplicate = adapter.ingest(try queuedUpsertEvent([first]), context: AapFixtures.context)
        #expect(duplicate.isEmpty)

        // Replace the same queue id and add a second row.
        let edited = AAPQueuedMessage(
            id: "q_a",
            clientMsgID: "c_a",
            parts: [.text("first edited")],
            createdAt: "2026-12-15T00:01:00.000Z"
        )
        let second = AAPQueuedMessage(
            id: "q_b",
            parts: [.text("second")],
            createdAt: "2026-12-15T00:01:05.000Z"
        )
        let replace = adapter.ingest(try queuedUpsertEvent([edited, second]), context: AapFixtures.context)
        #expect(replace.map(\.type) == ["session.queued.updated"])
        let replaceEvent = try #require(replace.first)
        let replaced = try queuedPayload(replaceEvent)
        #expect(replaced.map(\.id) == ["q_a", "q_b"])
        let replacedFirst = try #require(replaced.first)
        #expect(V2MessageContent(rawContent: replacedFirst.content).text == "first edited")

        // Remove the first row.
        let remove = adapter.ingest(try queuedUpsertEvent([second]), context: AapFixtures.context)
        #expect(remove.map(\.type) == ["session.queued.updated"])
        let removeEvent = try #require(remove.first)
        let removed = try queuedPayload(removeEvent)
        #expect(removed.map(\.id) == ["q_b"])

        // Clear the queue.
        let clear = adapter.ingest(try queuedUpsertEvent([]), context: AapFixtures.context)
        #expect(clear.map(\.type) == ["session.queued.updated"])
        let clearEvent = try #require(clear.first)
        let cleared = try queuedPayload(clearEvent)
        #expect(cleared.isEmpty)
        #expect(adapter.state?.queued.isEmpty == true)
    }

    @Test func snapshotResetsQueuedAndEpochChangeEmitsRefetchAndReset() throws {
        var snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        snapshot.queued = [
            AAPQueuedMessage(id: "q_one", parts: [.text("one")], createdAt: "2026-12-15T00:02:00.000Z")
        ]
        var adapter = AapSessionLiveAdapter()

        // The first snapshot emitted from a bare adapter seeds the queue too.
        let firstEvents = adapter.ingest(try snapshotEvent(snapshot), context: AapFixtures.context)
        let firstQueuedEvent = try #require(firstEvents.first { $0.type == "session.queued.updated" })
        let firstQueued = try queuedPayload(firstQueuedEvent)
        #expect(firstQueued.map(\.id) == ["q_one"])

        // An identical snapshot is quiet.
        let repeated = adapter.ingest(try snapshotEvent(snapshot), context: AapFixtures.context)
        #expect(!repeated.contains { $0.type == "session.queued.updated" })

        // A bounded same-epoch refetch snapshot replaces the queue wholesale.
        var bounded = snapshot
        bounded.queued = [
            AAPQueuedMessage(id: "q_two", parts: [.text("two")], createdAt: "2026-12-15T00:02:05.000Z")
        ]
        let reset = adapter.ingest(try snapshotEvent(bounded), context: AapFixtures.context)
        let resetQueued = try #require(reset.first { $0.type == "session.queued.updated" })
        let resetItems = try queuedPayload(resetQueued)
        #expect(resetItems.map(\.id) == ["q_two"])

        // A new epoch resets the queue and still asks the repository to refetch.
        var nextEpoch = bounded
        nextEpoch.epoch = "ep_reset"
        nextEpoch.queued = []
        let epochEvents = adapter.ingest(try snapshotEvent(nextEpoch), context: AapFixtures.context)
        #expect(epochEvents.map(\.type) == ["session.refetch_required", "session.queued.updated"])
        let epochClearedEvent = try #require(epochEvents.last)
        let cleared = try queuedPayload(epochClearedEvent)
        #expect(cleared.isEmpty)
        #expect(adapter.state?.queued.isEmpty == true)
    }

    @Test func unknownAndEncryptedPartsAreTolerated() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        var adapter = AapSessionLiveAdapter()
        adapter.loadSnapshot(snapshot, context: AapFixtures.context)

        let mixed = """
        {"type":"queued_upsert","queued":[{
          "id":"q_secret",
          "client_msg_id":"c_secret",
          "parts":[{"type":"text","text":"visible"},{"type":"encrypted","ciphertext":"abc"}],
          "created_at":"2026-12-15T00:03:00.000Z"
        }]}
        """
        let mixedEvents = adapter.ingest(
            try AapFixtures.decodeJSON(AapWatchEvent.self, from: mixed),
            context: AapFixtures.context
        )
        #expect(mixedEvents.map(\.type) == ["session.queued.updated"])
        let mixedEvent = try #require(mixedEvents.first)
        let mixedQueued = try queuedPayload(mixedEvent)
        #expect(mixedQueued.map(\.id) == ["q_secret"])
        let mixedFirst = try #require(mixedQueued.first)
        let mixedContent = V2MessageContent(rawContent: mixedFirst.content)
        #expect(mixedContent.text == "visible")
        #expect(mixedContent.attachments.isEmpty)
        #expect(mixedFirst.content["parts"]?.arrayValue?.count == 1)
        #expect(mixedFirst.content["parts"]?.arrayValue?.first?["type"]?.stringValue == "encrypted")

        // Unknown-only content still maps a stable, cancellable row.
        let opaque = """
        {"type":"queued_upsert","queued":[{
          "id":"q_opaque",
          "parts":[{"type":"sealed","blob":"xyz"}],
          "created_at":"2026-12-15T00:03:05.000Z"
        }]}
        """
        let opaqueEvents = adapter.ingest(
            try AapFixtures.decodeJSON(AapWatchEvent.self, from: opaque),
            context: AapFixtures.context
        )
        let opaqueEvent = try #require(opaqueEvents.first { $0.type == "session.queued.updated" })
        let opaqueQueued = try queuedPayload(opaqueEvent)
        #expect(opaqueQueued.map(\.id) == ["q_opaque"])
        #expect(opaqueQueued.count == 1)
        let opaqueFirst = try #require(opaqueQueued.first)
        #expect(V2MessageContent(rawContent: opaqueFirst.content).text.isEmpty)
        #expect(opaqueFirst.content["parts"]?.arrayValue?.first?["type"]?.stringValue == "sealed")
    }
}
