// Offline cache for v1 devices, per-device session slices and raw AAP v0.1 conversation snapshots.
// Stored under Application Support per account or per server+account scope, atomic writes,
// iOS Data Protection, excluded from iCloud backups.

import Foundation
import MeshCall

public struct CachedAAPSnapshot: Codable, Sendable, Hashable {
    public var deviceID: String
    public var sessionID: String
    /// Complete raw AAP v0.1 `Snapshot` JSON handed straight to WebView when offline (`aap.cached`).
    public var snapshot: JSONValue
    public var savedAt: Date
    /// Document slot texts fetched separately from the snapshot (plan/approval
    /// documents). Optional for files written before the field existed.
    public var slotDocuments: [String: String]?

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case sessionID = "session_id"
        case snapshot
        case savedAt = "saved_at"
        case slotDocuments = "slot_documents"
    }

    public init(
        deviceID: String,
        sessionID: String,
        snapshot: JSONValue,
        savedAt: Date = Date(),
        slotDocuments: [String: String]? = nil
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.snapshot = snapshot
        self.savedAt = savedAt
        self.slotDocuments = slotDocuments
    }

    public var metadata: AAPSnapshotMetadata? {
        guard let data = try? snapshot.jsonData() else { return nil }
        return try? JSONDecoder().decode(AAPSnapshotMetadata.self, from: data)
    }
}

public actor LocalCache {
    public nonisolated let directory: URL
    public nonisolated let retention: LocalCacheRetentionPolicy
    private let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return enc
    }()
    private let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }()

    public init(directory: URL, retention: LocalCacheRetentionPolicy = LocalCacheRetentionPolicy()) {
        self.directory = directory
        self.retention = retention
    }

    /// Legacy account-only cache under `Application Support/afield-v1/<account-id>/`.
    ///
    /// The same account ID on different servers resolves to the same directory. Kept unchanged
    /// for existing installs; new callers should use `forScope(serverURL:accountID:)`.
    public static func forAccount(
        _ accountID: String,
        retention: LocalCacheRetentionPolicy = LocalCacheRetentionPolicy()
    ) -> LocalCache {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let safe = accountID.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        let folder = safe.isEmpty ? "default" : safe
        return LocalCache(
            directory: base
                .appendingPathComponent("afield-v1", isDirectory: true)
                .appendingPathComponent(folder, isDirectory: true),
            retention: retention
        )
    }

    /// Server-origin + account scoped cache under `<base>/@scopes/<sha256-origin-and-account>/`.
    ///
    /// `baseDirectory` defaults to `Application Support/afield-v1`. The `@scopes` component
    /// cannot be produced by `forAccount`'s account sanitizer, so legacy and scoped caches never
    /// collide. Scope keys are deterministic across launches and safe for the filesystem.
    public static func forScope(
        serverURL: URL,
        accountID: String,
        retention: LocalCacheRetentionPolicy = LocalCacheRetentionPolicy(),
        baseDirectory: URL? = nil
    ) -> LocalCache {
        forScope(
            LocalCacheScope(serverURL: serverURL, accountID: accountID),
            retention: retention,
            baseDirectory: baseDirectory
        )
    }

    /// Scope-based directory factory for callers that already resolved a `LocalCacheScope`.
    public static func forScope(
        _ scope: LocalCacheScope,
        retention: LocalCacheRetentionPolicy = LocalCacheRetentionPolicy(),
        baseDirectory: URL? = nil
    ) -> LocalCache {
        let base = baseDirectory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("afield-v1", isDirectory: true)
        return LocalCache(
            directory: base
                .appendingPathComponent("@scopes", isDirectory: true)
                .appendingPathComponent(scope.key, isDirectory: true),
            retention: retention
        )
    }

    private func fileURL(_ relativePath: String) -> URL {
        directory.appendingPathComponent(relativePath)
    }

    private static func safeKey(_ id: String) -> String {
        Base64URL.encode(Data(id.utf8))
    }

    @discardableResult
    private func write<T: Encodable>(_ value: T, to relativePath: String) -> Bool {
        do {
            let target = fileURL(relativePath)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoder.encode(value)
            #if os(iOS)
            try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: target, options: .atomic)
            #endif
            var root = directory
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            try? root.setResourceValues(resourceValues)
            return true
        } catch {
            // Cache write failures never break live UI.
            return false
        }
    }

    private func read<T: Decodable>(_ type: T.Type, from relativePath: String) -> T? {
        guard let data = try? Data(contentsOf: fileURL(relativePath)) else { return nil }
        return try? decoder.decode(T.self, from: data)
    }

    public func saveDevices(_ devices: [ListDevicesResponseDeviceRecord]) {
        write(devices, to: "devices.json")
    }

    public func devices() -> [ListDevicesResponseDeviceRecord] {
        read([ListDevicesResponseDeviceRecord].self, from: "devices.json") ?? []
    }

    public func saveSessionSlice(_ slice: DeviceSessionSlice, deviceID: String) {
        write(slice, to: "slices/\(Self.safeKey(deviceID)).json")
    }

    public func sessionSlice(deviceID: String) -> DeviceSessionSlice? {
        read(DeviceSessionSlice.self, from: "slices/\(Self.safeKey(deviceID)).json")
    }

    /// Removes a device slice and its cached conversation snapshots. Both contain plaintext
    /// device conversation data (for example during an encryption-mode switch).
    public func deleteSessionSlice(deviceID: String) {
        try? FileManager.default.removeItem(at: fileURL("slices/\(Self.safeKey(deviceID)).json"))
        deleteConversationSnapshots(deviceID: deviceID)
    }

    /// Prunes slices and snapshots for devices not present in `validDeviceIDs`.
    public func pruneSessionSlices(keeping validDeviceIDs: Set<String>) {
        let slicesDir = fileURL("slices")
        if let entries = try? FileManager.default.contentsOfDirectory(at: slicesDir, includingPropertiesForKeys: nil) {
            let validFilenames = Set(validDeviceIDs.map { "\(Self.safeKey($0)).json" })
            for url in entries where !validFilenames.contains(url.lastPathComponent) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        for file in snapshotFiles() {
            if let deviceID = Self.deviceID(fromSnapshotKey: file.key),
               validDeviceIDs.contains(deviceID) {
                continue
            }
            try? FileManager.default.removeItem(at: file.url)
        }
    }

    public func allSessionSlices(deviceIDs: [String]) -> [String: DeviceSessionSlice] {
        var out: [String: DeviceSessionSlice] = [:]
        for id in deviceIDs {
            if let slice = sessionSlice(deviceID: id) {
                out[id] = slice
            }
        }
        return out
    }

    // MARK: - Conversation snapshots

    /// Composite snapshot cache key (`deviceID::sessionID`). Use these keys in `protecting:`.
    public static func conversationSnapshotKey(deviceID: String, sessionID: String) -> String {
        "\(deviceID)::\(sessionID)"
    }

    private static func deviceID(fromSnapshotKey key: String) -> String? {
        guard let separator = key.range(of: "::") else { return nil }
        return String(key[..<separator.lowerBound])
    }

    /// Atomically writes one raw AAP snapshot and enforces `retention`.
    ///
    /// `protecting` contains composite keys that must survive pruning. The snapshot just written
    /// and the newest snapshot by `savedAt` are also always kept. Other snapshots are evicted
    /// oldest `savedAt` first (ties broken by key ascending) until both count and byte limits
    /// fit, or until only protected entries remain; if a single protected/newest snapshot still
    /// exceeds the budget it is kept. Corrupt files use their modification date as fallback.
    public func saveConversationSnapshot(_ cached: CachedAAPSnapshot, protecting: Set<String> = []) {
        let key = Self.conversationSnapshotKey(deviceID: cached.deviceID, sessionID: cached.sessionID)
        guard write(cached, to: "snapshots/\(Self.safeKey(key)).json") else { return }
        var protected = protecting
        protected.insert(key)
        pruneConversationSnapshotsInDirectory(protecting: protected)
    }

    public func conversationSnapshot(deviceID: String, sessionID: String) -> CachedAAPSnapshot? {
        let composite = Self.conversationSnapshotKey(deviceID: deviceID, sessionID: sessionID)
        return read(CachedAAPSnapshot.self, from: "snapshots/\(Self.safeKey(composite)).json")
    }

    /// Composite keys currently present in `snapshots/`, sorted lexicographically.
    ///
    /// Files with corrupt JSON bodies are still listed when their cache filename is valid so
    /// callers can protect or delete them.
    public func conversationSnapshotKeys() -> [String] {
        snapshotFiles().map(\.key).sorted()
    }

    /// Current snapshot count and on-disk byte usage under `snapshots/`.
    public func conversationSnapshotUsage() -> LocalCacheUsage {
        let files = snapshotFiles()
        let bytes = files.reduce(Int64(0)) { $0 + fileSize(of: $1.url) }
        return LocalCacheUsage(count: files.count, bytes: bytes)
    }

    /// Deletes every cached conversation snapshot belonging to `deviceID`.
    public func deleteConversationSnapshots(deviceID: String) {
        let prefix = "\(deviceID)::"
        for file in snapshotFiles() where file.key.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: file.url)
        }
    }

    /// Deletes the snapshots whose composite keys are in `keys`.
    public func deleteConversationSnapshots(keys: Set<String>) {
        guard !keys.isEmpty else { return }
        for file in snapshotFiles() where keys.contains(file.key) {
            try? FileManager.default.removeItem(at: file.url)
        }
    }

    /// Evicts oldest snapshots until `retention` limits fit, never deleting keys in `protecting`
    /// or the newest snapshot by `savedAt`. Returns the number of files removed.
    @discardableResult
    public func pruneConversationSnapshots(protecting: Set<String> = []) -> Int {
        pruneConversationSnapshotsInDirectory(protecting: protecting)
    }

    @discardableResult
    private func pruneConversationSnapshotsInDirectory(protecting: Set<String>) -> Int {
        let files = snapshotFiles()
        guard !files.isEmpty else { return 0 }

        let entries = files.map { file in
            SnapshotRetentionEntry(
                url: file.url,
                key: file.key,
                bytes: fileSize(of: file.url),
                savedAt: savedAt(of: file.url)
            )
        }
        let ordered = entries.sorted { lhs, rhs in
            if lhs.savedAt != rhs.savedAt {
                return lhs.savedAt < rhs.savedAt
            }
            return lhs.key < rhs.key
        }
        var protectedKeys = protecting
        if let newest = ordered.last {
            protectedKeys.insert(newest.key)
        }

        let maxCount = max(0, retention.maxSnapshotCount)
        let maxBytes = max(0, retention.maxSnapshotBytes)
        var remainingCount = ordered.count
        var remainingBytes = ordered.reduce(Int64(0)) { $0 + $1.bytes }
        var removed = 0

        for entry in ordered {
            guard remainingCount > maxCount || remainingBytes > maxBytes else { break }
            guard !protectedKeys.contains(entry.key) else { continue }
            do {
                try FileManager.default.removeItem(at: entry.url)
            } catch {
                // A concurrent clear may have removed it; otherwise keep its bytes counted.
                if FileManager.default.fileExists(atPath: entry.url.path) { continue }
            }
            remainingCount -= 1
            remainingBytes -= entry.bytes
            removed += 1
        }
        return removed
    }

    public func clearConversationSnapshots() {
        try? FileManager.default.removeItem(at: fileURL("snapshots"))
    }

    public func clear() {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Snapshot file inspection

    private func snapshotFiles() -> [SnapshotCacheFile] {
        let snapshotsDir = fileURL("snapshots")
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: snapshotsDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var files: [SnapshotCacheFile] = []
        files.reserveCapacity(urls.count)
        for url in urls {
            let name = url.lastPathComponent
            guard name.hasSuffix(".json") else { continue }
            let encoded = String(name.dropLast(".json".count))
            guard let decoded = Base64URL.decode(encoded),
                  let key = String(data: decoded, encoding: .utf8),
                  !key.isEmpty else {
                continue
            }
            if let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
               values.isRegularFile == false {
                continue
            }
            files.append(SnapshotCacheFile(url: url, key: key))
        }
        return files
    }

    private func fileSize(of url: URL) -> Int64 {
        if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
           let size = values.fileSize {
            return Int64(size)
        }
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attributes[.size] as? NSNumber {
            return size.int64Value
        }
        return 0
    }

    private func savedAt(of url: URL) -> Date {
        if let data = try? Data(contentsOf: url),
           let cached = try? decoder.decode(CachedAAPSnapshot.self, from: data) {
            return cached.savedAt
        }
        if let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
           let date = values.contentModificationDate {
            return date
        }
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let date = attributes[.modificationDate] as? Date {
            return date
        }
        return .distantPast
    }
}

private struct SnapshotCacheFile {
    let url: URL
    let key: String
}

private struct SnapshotRetentionEntry {
    let url: URL
    let key: String
    let bytes: Int64
    let savedAt: Date
}
