import AfieldClientCore
import Foundation
import MeshCall
import Testing
@testable import AfieldData

@Suite struct AapSnapshotCacheTests {
    @Test("Cached raw AAP snapshot round-trips and maps identically to the fixture")
    func cachedRawSnapshotRoundTripsAndMaps() async throws {
        let rawData = try AapFixtures.data("snapshot_idle.json")
        let rawJSON = try JSONDecoder().decode(JSONValue.self, from: rawData)
        let direct = try AapFixtures.snapshot("snapshot_idle.json")

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("afield-aap-cache-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let cache = LocalCache(directory: directory)
        let cached = CachedAAPSnapshot(
            deviceID: AapFixtures.deviceID,
            sessionID: direct.session.id,
            snapshot: rawJSON.meshValue,
            savedAt: Date(timeIntervalSince1970: 1_790_000_000)
        )
        await cache.saveConversationSnapshot(cached)

        let loadedOptional = await cache.conversationSnapshot(
            deviceID: AapFixtures.deviceID,
            sessionID: direct.session.id
        )
        let loaded = try #require(loadedOptional)
        #expect(loaded.metadata?.session.id == direct.session.id)
        #expect(loaded.metadata?.session.title == direct.session.title)

        let cachedSnapshot = try loaded.snapshot.decode(as: AapSnapshot.self)
        let mapper = AapSnapshotMapper()
        let now = Date(timeIntervalSince1970: 1_790_000_100)
        let directMapped = mapper.map(snapshot: direct, context: AapFixtures.context, now: now)
        let cachedMapped = mapper.map(snapshot: cachedSnapshot, context: AapFixtures.context, now: now)
        #expect(cachedMapped == directMapped)
    }
}
