import Foundation
import MeshCall
import Testing
@testable import AfieldClientCore

private func temporaryCacheDirectory() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("afield-local-cache-test-\(UUID().uuidString)", isDirectory: true)
}

private func makeCachedSnapshot(
    deviceID: String = "dev-1",
    sessionID: String,
    savedAt: TimeInterval,
    payload: JSONValue? = nil
) -> CachedAAPSnapshot {
    CachedAAPSnapshot(
        deviceID: deviceID,
        sessionID: sessionID,
        snapshot: payload ?? .object([
            "session_id": .string(sessionID),
            "ok": .bool(true),
        ]),
        savedAt: Date(timeIntervalSince1970: savedAt)
    )
}

private func writeCorruptSnapshotFile(
    directory: URL,
    key: String,
    modifiedAt: TimeInterval
) throws {
    let snapshotsDirectory = directory.appendingPathComponent("snapshots", isDirectory: true)
    try FileManager.default.createDirectory(at: snapshotsDirectory, withIntermediateDirectories: true)
    let filename = "\(Base64URL.encode(Data(key.utf8))).json"
    let url = snapshotsDirectory.appendingPathComponent(filename)
    try Data("not-json".utf8).write(to: url)
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: modifiedAt)],
        ofItemAtPath: url.path
    )
}

@Suite("LocalCache scoped storage, retention and snapshot management")
struct LocalCacheTests {
    @Test("Legacy forAccount layout stays account-only")
    func legacyForAccountLayoutUnchanged() {
        let cache = LocalCache.forAccount("acct_1")
        #expect(cache.directory.lastPathComponent == "acct_1")
        #expect(cache.directory.deletingLastPathComponent().lastPathComponent == "afield-v1")

        let sanitized = LocalCache.forAccount("bad/account id")
        #expect(sanitized.directory.lastPathComponent == "badaccountid")
    }

    @Test("Server and account scope isolates the same account across servers")
    func scopeSeparatesSameAccountAcrossServers() async throws {
        let base = temporaryCacheDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let serverA = try #require(URL(string: "https://AFIELD.example.com:443/tenant/a?token=secret#frag"))
        let serverASameOrigin = try #require(URL(string: "https://afield.example.com/tenant/b"))
        let serverB = try #require(URL(string: "https://other.example.com:8443/tenant/a"))

        let scopeA = LocalCacheScope(serverURL: serverA, accountID: "acct-shared")
        let scopeASame = LocalCacheScope(serverURL: serverASameOrigin, accountID: "acct-shared")
        let scopeB = LocalCacheScope(serverURL: serverB, accountID: "acct-shared")
        let scopeOtherAccount = LocalCacheScope(serverURL: serverASameOrigin, accountID: "acct-other")

        #expect(scopeA.serverOrigin == "https://afield.example.com")
        #expect(scopeB.serverOrigin == "https://other.example.com:8443")
        #expect(scopeA.key == scopeASame.key)
        #expect(scopeA.key != scopeB.key)
        #expect(scopeA.key != scopeOtherAccount.key)
        #expect(scopeA.key.count == 64)
        #expect(scopeA.key.allSatisfy { $0.isHexDigit })

        let cacheA = LocalCache.forScope(serverURL: serverA, accountID: "acct-shared", baseDirectory: base)
        let cacheASame = LocalCache.forScope(serverURL: serverASameOrigin, accountID: "acct-shared", baseDirectory: base)
        let cacheB = LocalCache.forScope(serverURL: serverB, accountID: "acct-shared", baseDirectory: base)

        #expect(cacheA.directory == cacheASame.directory)
        #expect(cacheA.directory != cacheB.directory)
        #expect(cacheA.directory.lastPathComponent == scopeA.key)
        #expect(cacheA.directory.deletingLastPathComponent().lastPathComponent == "@scopes")
        #expect(!cacheA.directory.path.contains("tenant"))
        #expect(!cacheA.directory.path.contains("secret"))
        #expect(!cacheA.directory.path.contains("acct-shared"))

        let snapshotA = makeCachedSnapshot(sessionID: "s1", savedAt: 1_000, payload: .object(["origin": .string("A")]))
        let snapshotB = makeCachedSnapshot(sessionID: "s1", savedAt: 1_000, payload: .object(["origin": .string("B")]))
        await cacheA.saveConversationSnapshot(snapshotA)
        await cacheB.saveConversationSnapshot(snapshotB)

        let loadedA = await cacheA.conversationSnapshot(deviceID: "dev-1", sessionID: "s1")
        let loadedB = await cacheB.conversationSnapshot(deviceID: "dev-1", sessionID: "s1")
        #expect(loadedA?.snapshot["origin"]?.stringValue == "A")
        #expect(loadedB?.snapshot["origin"]?.stringValue == "B")
        #expect(await cacheASame.conversationSnapshotKeys() == ["dev-1::s1"])
    }

    @Test("Conversation snapshot round-trips and reports usage")
    func snapshotRoundTripAndUsage() async throws {
        let directory = temporaryCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = LocalCache(directory: directory)
        let savedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let cached = CachedAAPSnapshot(
            deviceID: "dev-1",
            sessionID: "claude:s1",
            snapshot: .object([
                "v": .int(1),
                "nested": .object(["ok": .bool(true)]),
            ]),
            savedAt: savedAt
        )

        await cache.saveConversationSnapshot(cached)

        let loadedOptional = await cache.conversationSnapshot(deviceID: "dev-1", sessionID: "claude:s1")
        let loaded = try #require(loadedOptional)
        #expect(loaded.deviceID == "dev-1")
        #expect(loaded.sessionID == "claude:s1")
        #expect(loaded.snapshot == cached.snapshot)
        #expect(loaded.savedAt == savedAt)
        #expect(await cache.conversationSnapshot(deviceID: "dev-1", sessionID: "missing") == nil)
        #expect(await cache.conversationSnapshotKeys() == ["dev-1::claude:s1"])

        let usage = await cache.conversationSnapshotUsage()
        #expect(usage.count == 1)
        #expect(usage.bytes > 0)
        let snapshotURL = directory
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent("\(Base64URL.encode(Data("dev-1::claude:s1".utf8))).json")
        let snapshotValues = try snapshotURL.resourceValues(forKeys: [.fileSizeKey])
        let fileSize = try #require(snapshotValues.fileSize)
        #expect(usage.bytes == Int64(fileSize))
    }

    @Test("Retention evicts oldest savedAt first by snapshot count")
    func retentionEvictsOldestByCount() async throws {
        let directory = temporaryCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = LocalCache(
            directory: directory,
            retention: LocalCacheRetentionPolicy(maxSnapshotCount: 2, maxSnapshotBytes: 1_000_000)
        )

        await cache.saveConversationSnapshot(makeCachedSnapshot(sessionID: "s3", savedAt: 3_000))
        await cache.saveConversationSnapshot(makeCachedSnapshot(sessionID: "s1", savedAt: 1_000))
        await cache.saveConversationSnapshot(makeCachedSnapshot(sessionID: "s2", savedAt: 2_000))
        await cache.saveConversationSnapshot(makeCachedSnapshot(sessionID: "s4", savedAt: 4_000))

        #expect(await cache.conversationSnapshotKeys() == ["dev-1::s3", "dev-1::s4"])
        #expect(await cache.conversationSnapshot(deviceID: "dev-1", sessionID: "s1") == nil)
        #expect(await cache.conversationSnapshot(deviceID: "dev-1", sessionID: "s2") == nil)
        #expect(await cache.conversationSnapshotUsage().count == 2)
        #expect(await cache.pruneConversationSnapshots() == 0)
    }

    @Test("Retention evicts oldest savedAt first by total bytes and keeps an oversized newest snapshot")
    func retentionEvictsOldestByBytes() async throws {
        let directory = temporaryCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = LocalCache(
            directory: directory,
            retention: LocalCacheRetentionPolicy(maxSnapshotCount: 100, maxSnapshotBytes: 6_000)
        )
        let largePayload = JSONValue.object([
            "blob": .string(String(repeating: "a", count: 5_000)),
        ])

        await cache.saveConversationSnapshot(
            makeCachedSnapshot(sessionID: "s1", savedAt: 1_000, payload: largePayload)
        )
        let firstUsage = await cache.conversationSnapshotUsage()
        #expect(firstUsage.count == 1)
        #expect(firstUsage.bytes > 5_000)
        #expect(firstUsage.bytes < 6_000)

        await cache.saveConversationSnapshot(
            makeCachedSnapshot(sessionID: "s2", savedAt: 2_000, payload: largePayload)
        )
        #expect(await cache.conversationSnapshotKeys() == ["dev-1::s2"])
        #expect(await cache.conversationSnapshot(deviceID: "dev-1", sessionID: "s1") == nil)
        let usage = await cache.conversationSnapshotUsage()
        #expect(usage.count == 1)
        #expect(usage.bytes < 6_000)

        let tightDirectory = temporaryCacheDirectory()
        defer { try? FileManager.default.removeItem(at: tightDirectory) }
        let tight = LocalCache(
            directory: tightDirectory,
            retention: LocalCacheRetentionPolicy(maxSnapshotCount: 100, maxSnapshotBytes: 64)
        )
        await tight.saveConversationSnapshot(
            makeCachedSnapshot(sessionID: "only", savedAt: 3_000, payload: largePayload)
        )
        let tightUsage = await tight.conversationSnapshotUsage()
        #expect(tightUsage.count == 1)
        #expect(tightUsage.bytes > 64)
        #expect(await tight.conversationSnapshotKeys() == ["dev-1::only"])
    }

    @Test("Protecting keys keeps snapshots past budget until released")
    func retentionProtectsRequestedKeys() async throws {
        let directory = temporaryCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = LocalCache(
            directory: directory,
            retention: LocalCacheRetentionPolicy(maxSnapshotCount: 1, maxSnapshotBytes: 1_000_000)
        )
        let key1 = LocalCache.conversationSnapshotKey(deviceID: "dev-1", sessionID: "s1")
        let key2 = LocalCache.conversationSnapshotKey(deviceID: "dev-1", sessionID: "s2")

        await cache.saveConversationSnapshot(makeCachedSnapshot(sessionID: "s1", savedAt: 1_000))
        await cache.saveConversationSnapshot(
            makeCachedSnapshot(sessionID: "s2", savedAt: 2_000),
            protecting: [key1]
        )

        #expect(await cache.conversationSnapshotKeys() == [key1, key2])
        #expect(await cache.conversationSnapshotUsage().count == 2)
        #expect(await cache.conversationSnapshot(deviceID: "dev-1", sessionID: "s1") != nil)

        #expect(await cache.pruneConversationSnapshots(protecting: [key1]) == 0)
        #expect(await cache.conversationSnapshotKeys() == [key1, key2])
        #expect(await cache.pruneConversationSnapshots() == 1)
        #expect(await cache.conversationSnapshotKeys() == [key2])
    }

    @Test("Deleting by device removes only that device's snapshots")
    func deleteConversationSnapshotsByDevice() async throws {
        let directory = temporaryCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = LocalCache(directory: directory)

        await cache.saveConversationSnapshot(makeCachedSnapshot(deviceID: "dev-a", sessionID: "s1", savedAt: 1_000))
        await cache.saveConversationSnapshot(makeCachedSnapshot(deviceID: "dev-a", sessionID: "s2", savedAt: 2_000))
        await cache.saveConversationSnapshot(makeCachedSnapshot(deviceID: "dev-b", sessionID: "s1", savedAt: 3_000))

        await cache.deleteConversationSnapshots(deviceID: "dev-a")
        #expect(await cache.conversationSnapshotKeys() == ["dev-b::s1"])
        let usage = await cache.conversationSnapshotUsage()
        #expect(usage.count == 1)
        #expect(usage.bytes > 0)

        await cache.deleteConversationSnapshots(deviceID: "dev-missing")
        #expect(await cache.conversationSnapshotUsage().count == 1)
    }

    @Test("Corrupt snapshot files are tolerated and pruned by fallback date")
    func corruptSnapshotFileTolerated() async throws {
        let directory = temporaryCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = LocalCache(
            directory: directory,
            retention: LocalCacheRetentionPolicy(maxSnapshotCount: 1, maxSnapshotBytes: 1_000_000)
        )
        let corruptKey = LocalCache.conversationSnapshotKey(deviceID: "dev-corrupt", sessionID: "s1")
        try writeCorruptSnapshotFile(directory: directory, key: corruptKey, modifiedAt: 500)

        #expect(await cache.conversationSnapshotKeys() == [corruptKey])
        #expect(await cache.conversationSnapshotUsage().count == 1)
        #expect(await cache.conversationSnapshot(deviceID: "dev-corrupt", sessionID: "s1") == nil)

        await cache.saveConversationSnapshot(makeCachedSnapshot(deviceID: "dev-good", sessionID: "s1", savedAt: 2_000))
        #expect(await cache.conversationSnapshotKeys() == ["dev-good::s1"])
        let usage = await cache.conversationSnapshotUsage()
        #expect(usage.count == 1)
        #expect(usage.bytes > 0)
    }

    @Test("Slice cleanup, snapshot cleanup and clear stay aligned")
    func sliceAndSnapshotCleanupAlignment() async throws {
        let directory = temporaryCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = LocalCache(directory: directory)
        let sliceA = DeviceSessionSlice(projects: ["/a"], sessions: [])
        let sliceB = DeviceSessionSlice(projects: ["/b"], sessions: [])

        await cache.saveSessionSlice(sliceA, deviceID: "dev-a")
        await cache.saveSessionSlice(sliceB, deviceID: "dev-b")
        await cache.saveConversationSnapshot(makeCachedSnapshot(deviceID: "dev-a", sessionID: "s1", savedAt: 1_000))
        await cache.saveConversationSnapshot(makeCachedSnapshot(deviceID: "dev-b", sessionID: "s2", savedAt: 2_000))

        await cache.deleteSessionSlice(deviceID: "dev-a")
        #expect(await cache.sessionSlice(deviceID: "dev-a") == nil)
        #expect(await cache.sessionSlice(deviceID: "dev-b") == sliceB)
        #expect(await cache.conversationSnapshotKeys() == ["dev-b::s2"])

        await cache.saveSessionSlice(sliceA, deviceID: "dev-a")
        await cache.saveConversationSnapshot(makeCachedSnapshot(deviceID: "dev-a", sessionID: "s1", savedAt: 3_000))
        await cache.pruneSessionSlices(keeping: ["dev-a"])
        #expect(await cache.sessionSlice(deviceID: "dev-a") == sliceA)
        #expect(await cache.sessionSlice(deviceID: "dev-b") == nil)
        #expect(await cache.conversationSnapshotKeys() == ["dev-a::s1"])

        await cache.saveConversationSnapshot(makeCachedSnapshot(deviceID: "dev-b", sessionID: "s2", savedAt: 4_000))
        await cache.clearConversationSnapshots()
        #expect(await cache.conversationSnapshotKeys() == [])
        #expect(await cache.sessionSlice(deviceID: "dev-a") == sliceA)

        await cache.saveConversationSnapshot(makeCachedSnapshot(deviceID: "dev-a", sessionID: "s1", savedAt: 5_000))
        await cache.clear()
        #expect(await cache.conversationSnapshotKeys() == [])
        #expect(await cache.sessionSlice(deviceID: "dev-a") == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test("Delete by key removes only the named snapshots")
    func deleteConversationSnapshotsByKey() async throws {
        let directory = temporaryCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = LocalCache(directory: directory)

        await cache.saveConversationSnapshot(makeCachedSnapshot(deviceID: "dev-a", sessionID: "s1", savedAt: 1_000))
        await cache.saveConversationSnapshot(makeCachedSnapshot(deviceID: "dev-a", sessionID: "s2", savedAt: 2_000))
        await cache.saveConversationSnapshot(makeCachedSnapshot(deviceID: "dev-b", sessionID: "s1", savedAt: 3_000))

        let key = LocalCache.conversationSnapshotKey(deviceID: "dev-a", sessionID: "s1")
        await cache.deleteConversationSnapshots(keys: [key, "missing::key"])
        #expect(await cache.conversationSnapshotKeys() == ["dev-a::s2", "dev-b::s1"])

        await cache.deleteConversationSnapshots(keys: [])
        #expect(await cache.conversationSnapshotUsage().count == 2)
    }
}
