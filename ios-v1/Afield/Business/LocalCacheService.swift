import AfieldClientCore
import AfieldData
import Foundation

/// Main-actor facade for the Settings cache page. The store and the snapshot
/// cache are actors and own all disk work; this type only sequences the calls
/// and reports one combined usage across both cache owners.
@MainActor
final class LocalCacheService {
    private let store: V2LocalStore
    /// The attachment image originals: a separate fixed-size LRU
    /// (`AttachmentImageCache.defaultByteLimit`), not part of the session
    /// cache limit, but shown on the cache page and cleared with it.
    private let images: AttachmentImageCache?
    /// Enforcing a new limit goes through the repository when there is one,
    /// so open, running and dirty sessions are never evicted from under it.
    private weak var sessions: V2SessionRepository?
    /// G1: raw AAP conversation snapshots (the offline content owner).
    private let snapshots: AapOfflineSnapshotCache?
    private let protection: AapSnapshotProtection?
    private let aapSession: AapSessionService?

    init(store: V2LocalStore, images: AttachmentImageCache? = nil,
         sessions: V2SessionRepository? = nil,
         snapshots: AapOfflineSnapshotCache? = nil,
         protection: AapSnapshotProtection? = nil,
         aapSession: AapSessionService? = nil) {
        self.store = store
        self.images = images
        self.sessions = sessions
        self.snapshots = snapshots
        self.protection = protection
        self.aapSession = aapSession
    }

    func usage() async -> LocalCacheUsage {
        let storeUsage = await store.cacheUsage()
        return await combinedUsage(storeUsage: storeUsage)
    }

    /// One total across the raw snapshot cache (message content) and the
    /// local state store (previews, SubAgent activity, legacy JSON, drafts).
    /// "Sessions" counts cached conversation snapshots.
    private func combinedUsage(storeUsage: LocalCacheUsage) async -> LocalCacheUsage {
        guard let snapshots else { return storeUsage }
        let snapshotUsage: AfieldClientCore.LocalCacheUsage = await snapshots.usage()
        return LocalCacheUsage(
            bytes: storeUsage.bytes + snapshotUsage.bytes,
            sessions: max(snapshotUsage.count, storeUsage.sessions)
        )
    }

    /// The image cache's fixed ceiling.
    var imageByteLimit: Int64 {
        Int64(images?.byteLimit ?? AttachmentImageCache.defaultByteLimit)
    }

    /// Bytes the image cache holds on disk, read off the main actor.
    func imageUsage() async -> Int64 {
        guard let directory = images?.directory else { return 0 }
        return await Task.detached(priority: .utility) {
            AttachmentImageCache.diskBytes(in: directory)
        }.value
    }

    /// Persists the choice, then enforces it immediately on both cache owners.
    func setLimit(_ limit: LocalCacheLimit) async -> LocalCacheUsage {
        LocalCachePolicy.set(limit)
        let freeBytes = await Task.detached(priority: .utility) {
            LocalCachePolicy.deviceFreeBytes()
        }.value
        let limitBytes = LocalCachePolicy.effectiveLimit(for: limit, freeBytes: freeBytes)
        if let snapshots {
            await snapshots.updateRetention(
                LocalCachePolicy.snapshotRetention(for: limit, freeBytes: freeBytes)
            )
            await snapshots.prune(protecting: protection?.keys(pinnedOnly: false) ?? [])
        }
        let snapshotUsage: AfieldClientCore.LocalCacheUsage
        if let snapshots {
            snapshotUsage = await snapshots.usage()
        } else {
            snapshotUsage = AfieldClientCore.LocalCacheUsage(count: 0, bytes: 0)
        }
        let storeLimit = max(0, limitBytes - snapshotUsage.bytes)
        let storeUsage: LocalCacheUsage
        if let sessions {
            if let usage = await sessions.enforceCacheLimit(limitBytes: storeLimit) {
                storeUsage = usage
            } else {
                storeUsage = await store.enforceCacheLimit(limitBytes: storeLimit)
            }
        } else {
            storeUsage = await store.enforceCacheLimit(limitBytes: storeLimit)
        }
        return await combinedUsage(storeUsage: storeUsage)
    }

    /// Removes cached conversation snapshots/rows, previews and the image
    /// originals; pinned sessions, drafts and queued messages stay.
    func clearCache() async -> LocalCacheUsage {
        images?.clear()
        // Cancel/invalidate pending snapshot writes before clearing through the
        // snapshot cache actor, so a debounced write cannot resurrect a file.
        await aapSession?.invalidateSnapshotWrites()
        if let snapshots {
            await snapshots.clear(protecting: protection?.keys(pinnedOnly: true) ?? [])
        }
        let storeUsage = await store.clearCache()
        return await combinedUsage(storeUsage: storeUsage)
    }
}
