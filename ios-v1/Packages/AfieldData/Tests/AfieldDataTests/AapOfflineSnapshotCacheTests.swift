import AfieldClientCore
import Foundation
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
}
