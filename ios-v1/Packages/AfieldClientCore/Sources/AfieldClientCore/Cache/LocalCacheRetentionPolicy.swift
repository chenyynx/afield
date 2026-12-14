// Retention budget and usage reporting for LocalCache conversation snapshots.
// Only snapshot files under `snapshots/` count toward these limits; device lists and
// per-device session slices have their own lifecycle.

import Foundation

public struct LocalCacheRetentionPolicy: Sendable, Equatable {
    /// Default number of cached conversation snapshots retained.
    public static let defaultMaxSnapshotCount = 200
    /// Default total on-disk budget for cached conversation snapshots (512 MiB).
    public static let defaultMaxSnapshotBytes: Int64 = 512 * 1024 * 1024

    public let maxSnapshotCount: Int
    public let maxSnapshotBytes: Int64

    /// Limits are clamped to zero. A zero limit still keeps the newest snapshot on prune
    /// (and the just-written snapshot on save) so an active offline session is never left without data.
    public init(
        maxSnapshotCount: Int = LocalCacheRetentionPolicy.defaultMaxSnapshotCount,
        maxSnapshotBytes: Int64 = LocalCacheRetentionPolicy.defaultMaxSnapshotBytes
    ) {
        self.maxSnapshotCount = max(0, maxSnapshotCount)
        self.maxSnapshotBytes = max(0, maxSnapshotBytes)
    }

    public static let `default` = LocalCacheRetentionPolicy()
}

public struct LocalCacheUsage: Sendable, Equatable {
    public let count: Int
    public let bytes: Int64

    public init(count: Int, bytes: Int64) {
        self.count = max(0, count)
        self.bytes = max(0, bytes)
    }
}
