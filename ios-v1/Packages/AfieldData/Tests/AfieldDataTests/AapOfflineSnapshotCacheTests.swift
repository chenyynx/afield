import AfieldClientCore
import Foundation
import MeshCall
import Testing
@testable import AfieldData

@Suite struct AapOfflineSnapshotCacheTests {
    private func makeCache(
        retention: LocalCacheRetentionPolicy = .default
    ) -> (AapOfflineSnapshotCache, URL) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("afield-offline-snapshot-test-\(UUID().uuidString)", isDirectory: true)
        let scope = LocalCacheScope(
            serverURL: URL(string: "https://afield.example.com")!,
            accountID: "acct-offline"
        )
        let cache = AapOfflineSnapshotCache(scope: scope, retention: retention, baseDirectory: base)
        return (cache, base)
    }

    @Test("Cached raw snapshot maps identically to the direct fixture mapping")
    func cachedSnapshotMapsIdentically() async throws {
        let (cache, base) = makeCache()
        defer { try? FileManager.default.removeItem(at: base) }

        let rawData = try AapFixtures.data("snapshot_idle.json")
        let rawJSON = try JSONValue(json: rawData)
        let direct = try AapFixtures.snapshot("snapshot_idle.json")
        let savedAt = Date(timeIntervalSince1970: 1_790_000_000)
        let now = Date(timeIntervalSince1970: 1_790_000_100)

        await cache.save(
            deviceID: AapFixtures.deviceID,
            sessionID: direct.session.id,
            snapshot: rawJSON,
            savedAt: savedAt
        )

        let cached = await cache.cachedSnapshot(
            deviceID: AapFixtures.deviceID,
            sessionID: direct.session.id
        )
        #expect(cached?.savedAt == savedAt)

        let offline = await cache.offlineSnapshot(
            sessionID: direct.session.id,
            context: AapFixtures.context,
            now: now
        )
        let seed = try #require(offline)
        #expect(seed.deviceID == AapFixtures.deviceID)
        #expect(seed.sessionID == direct.session.id)
        #expect(seed.savedAt == savedAt)
        #expect(seed.raw == direct)

        let directMapped = AapSnapshotMapper().map(
            snapshot: direct,
            context: AapFixtures.context,
            now: now
        )
        #expect(seed.mapped == directMapped)
    }

    @Test("Cached raw snapshot preserves server queued rows")
    func cachedSnapshotPreservesQueuedRows() async throws {
        let (cache, base) = makeCache()
        defer { try? FileManager.default.removeItem(at: base) }

        var direct = try AapFixtures.snapshot("snapshot_idle.json")
        direct.queued = [
            AAPQueuedMessage(
                id: "q_offline",
                parts: [.text("queued while offline")],
                createdAt: "2026-12-15T00:00:01.000Z"
            )
        ]
        await cache.save(snapshot: direct, deviceID: AapFixtures.deviceID)

        let offline = await cache.offlineSnapshot(
            sessionID: direct.session.id,
            context: AapFixtures.context
        )
        let seed = try #require(offline)
        #expect(seed.raw.queued.map(\.id) == ["q_offline"])
        #expect(seed.mapped.serverQueued.map(\.id) == ["q_offline"])
        let first = try #require(seed.mapped.serverQueued.first)
        #expect(V2MessageContent(rawContent: first.content).text == "queued while offline")
    }

    @Test("Session-id lookup falls back when the owning device context is missing")
    func sessionLookupWithoutDevice() async throws {
        let (cache, base) = makeCache()
        defer { try? FileManager.default.removeItem(at: base) }

        let direct = try AapFixtures.snapshot("snapshot_idle.json")
        await cache.save(snapshot: direct, deviceID: AapFixtures.deviceID)

        let bySession = await cache.cachedSnapshot(sessionID: direct.session.id)
        #expect(bySession?.deviceID == AapFixtures.deviceID)

        let offline = await cache.offlineSnapshot(sessionID: direct.session.id, context: nil)
        let seed = try #require(offline)
        #expect(seed.mapped.session.connectorStatus == .offline)
        #expect(seed.mapped.session.id == direct.session.id)
        #expect(await cache.cachedSnapshot(sessionID: "missing") == nil)
    }

    @Test("Deleting one session or clearing with protection keeps other snapshots")
    func deleteAndProtectedClear() async throws {
        let (cache, base) = makeCache()
        defer { try? FileManager.default.removeItem(at: base) }

        await cache.save(
            deviceID: "dev-a",
            sessionID: "s1",
            snapshot: .object(["id": .string("s1")]),
            savedAt: Date(timeIntervalSince1970: 1_000)
        )
        await cache.save(
            deviceID: "dev-a",
            sessionID: "s2",
            snapshot: .object(["id": .string("s2")]),
            savedAt: Date(timeIntervalSince1970: 2_000)
        )
        await cache.save(
            deviceID: "dev-b",
            sessionID: "s3",
            snapshot: .object(["id": .string("s3")]),
            savedAt: Date(timeIntervalSince1970: 3_000)
        )
        let usage = await cache.usage()
        #expect(usage.count == 3)
        #expect(usage.bytes > 0)

        await cache.delete(deviceID: "dev-a", sessionID: "s1")
        #expect(await cache.cachedSnapshot(deviceID: "dev-a", sessionID: "s1") == nil)
        #expect(await cache.cachedSnapshot(deviceID: "dev-a", sessionID: "s2") != nil)

        let keep = AapOfflineSnapshotCache.key(deviceID: "dev-b", sessionID: "s3")
        await cache.clear(protecting: [keep])
        #expect(await cache.cachedSnapshot(deviceID: "dev-b", sessionID: "s3") != nil)
        #expect(await cache.cachedSnapshot(deviceID: "dev-a", sessionID: "s2") == nil)
        #expect(await cache.usage().count == 1)

        await cache.clear()
        #expect(await cache.usage().count == 0)
    }

    @Test("Retention updates prune the oldest snapshots while protecting requested keys")
    func retentionUpdatePrunesOldest() async throws {
        let (cache, base) = makeCache()
        defer { try? FileManager.default.removeItem(at: base) }

        await cache.save(
            deviceID: "dev-a",
            sessionID: "s1",
            snapshot: .object(["id": .string("s1")]),
            savedAt: Date(timeIntervalSince1970: 1_000)
        )
        await cache.save(
            deviceID: "dev-a",
            sessionID: "s2",
            snapshot: .object(["id": .string("s2")]),
            savedAt: Date(timeIntervalSince1970: 2_000)
        )
        await cache.save(
            deviceID: "dev-a",
            sessionID: "s3",
            snapshot: .object(["id": .string("s3")]),
            savedAt: Date(timeIntervalSince1970: 3_000)
        )

        await cache.updateRetention(LocalCacheRetentionPolicy(maxSnapshotCount: 1, maxSnapshotBytes: 1_000_000))
        let keep = AapOfflineSnapshotCache.key(deviceID: "dev-a", sessionID: "s1")
        let removed = await cache.prune(protecting: [keep])
        #expect(removed == 1)
        #expect(await cache.cachedSnapshot(deviceID: "dev-a", sessionID: "s1") != nil)
        #expect(await cache.cachedSnapshot(deviceID: "dev-a", sessionID: "s3") != nil)
        #expect(await cache.cachedSnapshot(deviceID: "dev-a", sessionID: "s2") == nil)

        let removedUnprotected = await cache.prune()
        #expect(removedUnprotected == 1)
        #expect(await cache.cachedSnapshot(deviceID: "dev-a", sessionID: "s3") != nil)
        #expect(await cache.cachedSnapshot(deviceID: "dev-a", sessionID: "s1") == nil)
    }

    @Test("Watch snapshot frames decode without the local raw-cache field")
    func watchSnapshotFrameDecodes() throws {
        let rawData = try AapFixtures.data("snapshot_idle.json")
        let raw = try #require(String(data: rawData, encoding: .utf8))
        let event = try AapFixtures.decodeJSON(
            AapWatchEvent.self,
            from: "{\"type\":\"snapshot\",\"snapshot\":\(raw)}"
        )
        #expect(event.type == "snapshot")
        #expect(event.snapshot?.session.id == "claude:9839824f-9c67-4268-9586-738c652878fc")
        #expect(event.rawSnapshotJSON == nil)
    }

    @Test("Cached slot documents map the plan approval body offline")
    func cachedSlotDocumentsMapPlanBody() async throws {
        let (cache, base) = makeCache()
        defer { try? FileManager.default.removeItem(at: base) }

        let rawData = try AapFixtures.data("snapshot_plan_approval.json")
        let rawJSON = try JSONValue(json: rawData)
        let direct = try AapFixtures.snapshot("snapshot_plan_approval.json")
        let docs = ["plan": "# Cached Plan\nStep 1"]
        let savedAt = Date(timeIntervalSince1970: 1_790_000_000)
        let now = Date(timeIntervalSince1970: 1_790_000_100)

        await cache.save(
            deviceID: AapFixtures.deviceID,
            sessionID: direct.session.id,
            snapshot: rawJSON,
            savedAt: savedAt,
            slotDocuments: docs
        )
        let seed = try #require(await cache.offlineSnapshot(
            sessionID: direct.session.id,
            context: AapFixtures.context,
            now: now
        ))
        #expect(seed.slotDocuments == docs)
        #expect(seed.mapped.notices.first?.context["plan"]?.stringValue == "# Cached Plan\nStep 1")

        let directMapped = AapSnapshotMapper().map(
            snapshot: direct,
            context: AapFixtures.context,
            slotDocuments: docs,
            now: now
        )
        #expect(seed.mapped == directMapped)
    }

    @Test("Preserving history keeps older cached turns across bounded snapshots")
    func preservingHistoryKeepsOlderTurns() async throws {
        let (cache, base) = makeCache()
        defer { try? FileManager.default.removeItem(at: base) }

        let baseJSON = try JSONValue(json: try AapFixtures.data("snapshot_idle.json"))
        let fixtureTurn = try #require(baseJSON["turns"]?.arrayValue?.first)
        let fixtureTurnID = try #require(fixtureTurn["id"]?.stringValue)
        var olderTurnObject = try #require(fixtureTurn.objectValue)
        olderTurnObject["id"] = .string("turn-old")
        olderTurnObject["seq"] = .number(0)
        let olderTurns = [JSONValue.object(olderTurnObject), fixtureTurn]
        let olderCached = try snapshotJSON(
            base: baseJSON,
            turns: olderTurns,
            hasMore: false
        )
        let sessionID = try #require(baseJSON["session"]?["id"]?.stringValue)
        let incoming = try snapshotJSON(
            base: baseJSON,
            turns: [fixtureTurn],
            hasMore: true
        )

        await cache.save(
            deviceID: AapFixtures.deviceID,
            sessionID: sessionID,
            snapshot: olderCached,
            savedAt: Date(timeIntervalSince1970: 1_000)
        )
        await cache.savePreservingHistory(
            deviceID: AapFixtures.deviceID,
            sessionID: sessionID,
            snapshot: incoming,
            savedAt: Date(timeIntervalSince1970: 2_000)
        )
        let mergedCached = try #require(await cache.cachedSnapshot(
            deviceID: AapFixtures.deviceID,
            sessionID: sessionID
        ))
        let merged = try JSONValue(mesh: mergedCached.snapshot).decode(as: AapSnapshot.self)
        #expect(merged.turns.map(\.id) == ["turn-old", fixtureTurnID])
        #expect(merged.hasMore == false)

        let newEpoch = try snapshotJSON(
            base: baseJSON,
            turns: [fixtureTurn],
            hasMore: true,
            epoch: "ep_new"
        )
        await cache.savePreservingHistory(
            deviceID: AapFixtures.deviceID,
            sessionID: sessionID,
            snapshot: newEpoch,
            savedAt: Date(timeIntervalSince1970: 3_000)
        )
        let replacedCached = try #require(await cache.cachedSnapshot(
            deviceID: AapFixtures.deviceID,
            sessionID: sessionID
        ))
        let replaced = try JSONValue(mesh: replacedCached.snapshot).decode(as: AapSnapshot.self)
        #expect(replaced.epoch == "ep_new")
        #expect(replaced.turns.map(\.id) == [fixtureTurnID])

        let complete = try snapshotJSON(
            base: baseJSON,
            turns: [fixtureTurn],
            hasMore: false,
            epoch: "ep_new"
        )
        await cache.savePreservingHistory(
            deviceID: AapFixtures.deviceID,
            sessionID: sessionID,
            snapshot: complete,
            savedAt: Date(timeIntervalSince1970: 4_000)
        )
        let completeCached = try #require(await cache.cachedSnapshot(
            deviceID: AapFixtures.deviceID,
            sessionID: sessionID
        ))
        let completeDecoded = try JSONValue(mesh: completeCached.snapshot).decode(as: AapSnapshot.self)
        #expect(completeDecoded.turns.map(\.id) == [fixtureTurnID])
        #expect(completeDecoded.hasMore == false)
    }

    private func snapshotJSON(
        base: JSONValue,
        turns: [JSONValue],
        hasMore: Bool,
        epoch: String? = nil
    ) throws -> JSONValue {
        var object = try #require(base.objectValue)
        object["turns"] = .array(turns)
        object["has_more"] = .bool(hasMore)
        if let epoch { object["epoch"] = .string(epoch) }
        return .object(object)
    }
}
