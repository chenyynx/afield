import AfieldClientCore
import Foundation
import MeshCall

/// A cached raw AAP snapshot, decoded and mapped through the same
/// `AapSnapshotMapper` the live path uses. The seed is read-only: the mapping
/// carries no freshness (`V2SessionData.liveStateIsFresh` stays false in the
/// repository projection), so offline controls stay gated until live facts
/// replace it.
public struct AapOfflineSnapshot: Sendable, Equatable {
    public let deviceID: String
    public let sessionID: String
    public let savedAt: Date
    public let raw: AapSnapshot
    public let mapped: V2SessionSnapshot
    /// Document slot texts cached beside the snapshot (plan/approval bodies).
    public let slotDocuments: [String: String]

    public init(
        deviceID: String,
        sessionID: String,
        savedAt: Date,
        raw: AapSnapshot,
        mapped: V2SessionSnapshot,
        slotDocuments: [String: String] = [:]
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.savedAt = savedAt
        self.raw = raw
        self.mapped = mapped
        self.slotDocuments = slotDocuments
    }
}

/// Scope-local owner of cached raw AAP conversation snapshots — the single
/// offline content payload for v1 sessions. Writes happen off the main actor
/// (this is an actor); retention, usage, lookup and offline mapping stay here
/// so the app's frozen session repository only consumes mapped seeds.
///
/// The cache wraps `AfieldClientCore.LocalCache.forScope(serverURL:accountID:)`
/// so snapshots are isolated per server origin and account and share the
/// device-removal/prune lifecycle already wired for slices. Mutations are
/// serialized through an internal gate so a save cannot land after a
/// delete/clear that was requested later.
public actor AapOfflineSnapshotCache {
    public nonisolated let scope: LocalCacheScope
    public nonisolated let directory: URL
    private var retention: LocalCacheRetentionPolicy
    private var cache: LocalCache
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(
        scope: LocalCacheScope,
        retention: LocalCacheRetentionPolicy = .default,
        baseDirectory: URL? = nil
    ) {
        self.scope = scope
        self.retention = retention
        let cache = LocalCache.forScope(scope, retention: retention, baseDirectory: baseDirectory)
        self.cache = cache
        self.directory = cache.directory
    }

    /// Composite snapshot key (`deviceID::sessionID`) used by
    /// `LocalCache.saveConversationSnapshot(_:protecting:)`.
    public static func key(deviceID: String, sessionID: String) -> String {
        LocalCache.conversationSnapshotKey(deviceID: deviceID, sessionID: sessionID)
    }

    /// Applies a new retention budget (Settings limit changes, launch and
    /// background maintenance). Existing files are only trimmed by `prune`.
    public func updateRetention(_ retention: LocalCacheRetentionPolicy) {
        self.retention = retention
        cache = LocalCache(directory: directory, retention: retention)
    }

    public func currentRetention() -> LocalCacheRetentionPolicy { retention }

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiters.append(continuation)
        }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            let next = waiters.removeFirst()
            next.resume()
        }
    }

    // MARK: - Writes

    /// Stores one raw AAP snapshot JSON payload. `protecting` carries composite
    /// keys (pinned/open sessions) that must survive pruning.
    public func save(
        deviceID: String,
        sessionID: String,
        snapshot: JSONValue,
        savedAt: Date = Date(),
        protecting: Set<String> = [],
        slotDocuments: [String: String] = [:]
    ) async {
        await acquire()
        defer { release() }
        let cached = CachedAAPSnapshot(
            deviceID: deviceID,
            sessionID: sessionID,
            snapshot: snapshot.meshValue,
            savedAt: savedAt,
            slotDocuments: slotDocuments.isEmpty ? nil : slotDocuments
        )
        await cache.saveConversationSnapshot(cached, protecting: protecting)
    }

    /// Stores a decoded snapshot by re-encoding it to its wire JSON.
    public func save(
        snapshot: AapSnapshot,
        deviceID: String,
        savedAt: Date = Date(),
        protecting: Set<String> = [],
        slotDocuments: [String: String] = [:]
    ) async {
        guard let value = try? JSONValue(encoding: snapshot) else { return }
        await save(
            deviceID: deviceID,
            sessionID: snapshot.session.id,
            snapshot: value,
            savedAt: savedAt,
            protecting: protecting,
            slotDocuments: slotDocuments
        )
    }

    /// Stores a snapshot while keeping older turns from the existing cached
    /// snapshot of the same epoch. A bounded 20-turn `get_snapshot`/watch
    /// snapshot must not discard history the reader already paged in; a new
    /// epoch (rewind/rewrite) or a complete timeline (`has_more == false`)
    /// replaces the cached turns outright.
    public func savePreservingHistory(
        deviceID: String,
        sessionID: String,
        snapshot: JSONValue,
        savedAt: Date = Date(),
        protecting: Set<String> = [],
        slotDocuments: [String: String] = [:]
    ) async {
        await acquire()
        defer { release() }
        let existing = await cache.conversationSnapshot(deviceID: deviceID, sessionID: sessionID)
        let payload = Self.mergePreservingHistory(
            newRaw: snapshot,
            existingRaw: existing.map { JSONValue(mesh: $0.snapshot) }
        ) ?? snapshot
        // Keep document texts the caller did not re-fetch, but drop slots the
        // fresh snapshot no longer lists (deleted plan/approval documents).
        var docs = (existing?.slotDocuments ?? [:]).merging(slotDocuments) { _, new in new }
        if let fresh = try? snapshot.decode(as: AapSnapshot.self) {
            let documentSlotIDs = Set(fresh.slots.filter { $0.kind == "document" }.map(\.id))
            docs = docs.filter { documentSlotIDs.contains($0.key) }
        }
        let storedDocs = docs.isEmpty ? nil : docs
        let cached = CachedAAPSnapshot(
            deviceID: deviceID,
            sessionID: sessionID,
            snapshot: payload.meshValue,
            savedAt: savedAt,
            slotDocuments: storedDocs
        )
        await cache.saveConversationSnapshot(cached, protecting: protecting)
    }

    /// Returns the merged snapshot JSON when older cached turns should be kept,
    /// or nil when the incoming snapshot replaces the cache as-is.
    private static func mergePreservingHistory(
        newRaw: JSONValue,
        existingRaw: JSONValue?
    ) -> JSONValue? {
        guard let existingRaw,
              let fresh = try? newRaw.decode(as: AapSnapshot.self),
              let cached = try? existingRaw.decode(as: AapSnapshot.self),
              fresh.epoch == cached.epoch,
              fresh.hasMore,
              let oldestNewSeq = fresh.turns.map(\.seq).min() else { return nil }
        let freshIDs = Set(fresh.turns.map(\.id))
        let older = cached.turns.filter { $0.seq < oldestNewSeq && !freshIDs.contains($0.id) }
        guard !older.isEmpty else { return nil }
        var merged = fresh
        let combined = older + fresh.turns
        merged.turns = combined.enumerated().sorted { lhs, rhs in
            if lhs.element.seq != rhs.element.seq { return lhs.element.seq < rhs.element.seq }
            return lhs.offset < rhs.offset
        }.map(\.element)
        merged.hasMore = cached.hasMore
        return try? JSONValue(encoding: merged)
    }

    // MARK: - Reads

    public func cachedSnapshot(deviceID: String, sessionID: String) async -> CachedAAPSnapshot? {
        return await cache.conversationSnapshot(deviceID: deviceID, sessionID: sessionID)
    }

    /// Newest cached snapshot for `sessionID` on any device. Fallback for when
    /// the dashboard row that names the owning device is not available.
    public func cachedSnapshot(sessionID: String) async -> CachedAAPSnapshot? {
        let suffix = "::\(sessionID)"
        var newest: CachedAAPSnapshot?
        for key in await cache.conversationSnapshotKeys() where key.hasSuffix(suffix) {
            let deviceID = String(key.dropLast(suffix.count))
            guard let candidate = await cache.conversationSnapshot(
                deviceID: deviceID,
                sessionID: sessionID
            ) else { continue }
            if let current = newest {
                if candidate.savedAt > current.savedAt { newest = candidate }
            } else {
                newest = candidate
            }
        }
        return newest
    }

    /// Decodes and maps the cached snapshot for `deviceID`/`sessionID`.
    public func offlineSnapshot(
        deviceID: String,
        sessionID: String,
        context: AapMappingContext,
        slotDocuments: [String: String] = [:],
        now: Date = Date()
    ) async -> AapOfflineSnapshot? {
        guard let cached = await cachedSnapshot(deviceID: deviceID, sessionID: sessionID) else {
            return nil
        }
        return Self.map(cached, context: context, slotDocuments: slotDocuments, now: now)
    }

    /// Resolves the owning device from `context`, or from the snapshot key when
    /// the dashboard row is unavailable. Without a context the mapped seed's
    /// connector status is `offline`.
    public func offlineSnapshot(
        sessionID: String,
        context: AapMappingContext?,
        slotDocuments: [String: String] = [:],
        now: Date = Date()
    ) async -> AapOfflineSnapshot? {
        let cached: CachedAAPSnapshot?
        if let context {
            if let primary = await cachedSnapshot(deviceID: context.deviceID, sessionID: sessionID) {
                cached = primary
            } else {
                cached = await cachedSnapshot(sessionID: sessionID)
            }
        } else {
            cached = await cachedSnapshot(sessionID: sessionID)
        }
        guard let cached else { return nil }
        let resolved = AapMappingContext(
            deviceID: cached.deviceID,
            projectID: context?.projectID,
            connectorStatus: context?.connectorStatus ?? .offline,
            serverTime: context?.serverTime ?? ""
        )
        return Self.map(cached, context: resolved, slotDocuments: slotDocuments, now: now)
    }

    /// Maps a `CachedAAPSnapshot` read by any caller.
    public static func offlineSnapshot(
        from cached: CachedAAPSnapshot,
        context: AapMappingContext,
        slotDocuments: [String: String] = [:],
        now: Date = Date()
    ) -> AapOfflineSnapshot? {
        map(cached, context: context, slotDocuments: slotDocuments, now: now)
    }

    private static func map(
        _ cached: CachedAAPSnapshot,
        context: AapMappingContext,
        slotDocuments: [String: String],
        now: Date
    ) -> AapOfflineSnapshot? {
        guard let raw = try? JSONValue(mesh: cached.snapshot).decode(as: AapSnapshot.self) else {
            return nil
        }
        let docs = cached.slotDocuments ?? [:]
        let effectiveDocs = docs.merging(slotDocuments) { _, explicit in explicit }
        let mapped = AapSnapshotMapper().map(
            snapshot: raw,
            context: context,
            slotDocuments: effectiveDocs,
            now: now
        )
        return AapOfflineSnapshot(
            deviceID: cached.deviceID,
            sessionID: cached.sessionID,
            savedAt: cached.savedAt,
            raw: raw,
            mapped: mapped,
            slotDocuments: effectiveDocs
        )
    }

    // MARK: - Usage and cleanup

    public func usage() async -> LocalCacheUsage {
        return await cache.conversationSnapshotUsage()
    }

    /// Evicts snapshots over the current retention budget. The snapshot just
    /// written and the newest one are always kept by `LocalCache`.
    @discardableResult
    public func prune(protecting: Set<String> = []) async -> Int {
        await acquire()
        defer { release() }
        return await cache.pruneConversationSnapshots(protecting: protecting)
    }

    public func delete(deviceID: String) async {
        await acquire()
        defer { release() }
        await cache.deleteConversationSnapshots(deviceID: deviceID)
    }

    public func delete(deviceID: String, sessionID: String) async {
        await acquire()
        defer { release() }
        await cache.deleteConversationSnapshots(keys: [Self.key(deviceID: deviceID, sessionID: sessionID)])
    }

    /// Removes every snapshot; keys in `protecting` (pinned sessions for the
    /// Settings "Clear cache" action) stay.
    public func clear(protecting: Set<String> = []) async {
        await acquire()
        defer { release() }
        if protecting.isEmpty {
            await cache.clearConversationSnapshots()
            return
        }
        let existing = await cache.conversationSnapshotKeys()
        let keys = Set(existing).subtracting(protecting)
        await cache.deleteConversationSnapshots(keys: keys)
    }
}
