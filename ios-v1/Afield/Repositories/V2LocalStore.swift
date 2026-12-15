import Foundation
import os
import AfieldData

/// What a local archive says about the runtime state a cold open would need.
nonisolated enum V2SavedOpenState {
    /// No local archive: the open reads a network snapshot whose `state`
    /// field arrives with the content itself.
    case noArchive
    /// A local archive exists but saved no idle runtime state (written before
    /// the field existed, or saved while the session was running).
    case missing
    case saved(V2RuntimeState)
}

/// Serial, bounded disk I/O off the main actor. Account invalidation closes this
/// handle before deleting it, so an in-flight save cannot recreate signed-out data.
actor V2LocalStore {
    private struct Envelope<Value: Codable>: Codable { let version: Int; let value: Value }
    private let directory: URL
    private var valid = true
    private var removedSessions: Set<String> = []
    private var savesSinceTrim = 0
    private let maximumSessions: Int
    private let timelineDatabaseEnabled: Bool
    /// Encoded-size cap for one JSON record (the session archive uses the
    /// same budget). Injectable so tests can exercise the refusal without
    /// allocating a real multi-megabyte payload.
    private let recordByteLimit: Int
    private var timelineDatabase: TimelineDatabase?
    private var didOpenTimelineDatabase = false
    /// Per-session counter bumped whenever the store drops a session's rows
    /// on its own (eviction, clear, removal). A row-diff save names the
    /// generation its persisted-row marks belong to; a mismatch means rows
    /// the caller believes are on disk are gone, so that save writes the
    /// whole window instead of only the changed rows.
    private var rowGenerations: [String: Int] = [:]
    /// Sessions whose legacy JSON files are known to be gone, so a save does
    /// not stat them again.
    private var retiredLegacyJSON: Set<String> = []
    private static let log = Logger(subsystem: "com.afield.app", category: "timeline-store")

    init(directory: URL, maximumSessions: Int = 8,
         timelineDatabaseEnabled: Bool = LocalTimelineStore.enabled,
         recordByteLimit: Int = 64 * 1024 * 1024) {
        self.directory = directory
        self.maximumSessions = maximumSessions
        self.timelineDatabaseEnabled = timelineDatabaseEnabled
        self.recordByteLimit = recordByteLimit
    }
    func dashboard() -> V2DashboardArchive? { read("dashboard", as: V2DashboardArchive.self) }

    // MARK: - Dashboard library (local database as the data source)

    /// Merges one dashboard snapshot into the local library. Runs on this
    /// actor, never on the main actor.
    func ingestDashboard(_ input: DashboardIngestInput) -> DashboardIngestOutcome? {
        guard valid, let database = timelineStore() else { return nil }
        do { return try database.ingestDashboard(input) }
        catch {
            Self.log.error("dashboard ingest failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    func dashboardRows() -> DashboardRows? {
        guard valid, let database = timelineStore() else { return nil }
        return try? database.dashboardRows()
    }

    func observeDashboard() -> AsyncStream<DashboardRows>? {
        guard valid, let database = timelineStore() else { return nil }
        return database.observeDashboard()
    }

    func importDashboardArchive(_ archive: V2DashboardArchive) -> Bool {
        guard valid, let database = timelineStore() else { return false }
        return (try? database.importDashboardArchive(archive)) ?? false
    }

    func upsertDashboardSessions(_ sessions: [V2SessionMeta]) {
        guard valid, let database = timelineStore() else { return }
        _ = try? database.upsertDashboardSessions(sessions)
    }

    func removeDashboardSession(id: String) {
        guard valid, let database = timelineStore() else { return }
        _ = try? database.removeDashboardSession(id: id)
    }

    func upsertDashboardConnector(_ connector: V2Connector) {
        guard valid, let database = timelineStore() else { return }
        _ = try? database.upsertDashboardConnector(connector)
    }

    func replaceDashboardConnectors(_ connectors: [V2Connector]) {
        guard valid, let database = timelineStore() else { return }
        _ = try? database.replaceDashboardConnectors(connectors)
    }

    func removeDashboardConnector(id: String) {
        guard valid, let database = timelineStore() else { return }
        _ = try? database.removeDashboardConnector(id: id)
    }

    func upsertDashboardProject(_ project: V2Project) {
        guard valid, let database = timelineStore() else { return }
        _ = try? database.upsertDashboardProject(project)
    }

    func deleteDashboardProject(id: String) {
        guard valid, let database = timelineStore() else { return }
        _ = try? database.deleteDashboardProject(id: id)
    }

    func replaceDashboardProjects(_ projects: [V2Project]) {
        guard valid, let database = timelineStore() else { return }
        _ = try? database.replaceDashboardProjects(projects)
    }

    func clearDashboardLibrary() {
        guard valid, let database = timelineStore() else { return }
        try? database.clearDashboard()
    }

    /// What a local archive can tell an open about the footer's runtime state
    /// before its rows are read.
    func savedOpenState(_ id: String) -> V2SavedOpenState {
        guard valid else { return .noArchive }
        if let database = timelineStore(),
           let blob = try? database.savedStateBlob(sessionID: id) {
            if let archive = try? JSONDecoder().decode(
                V2SessionArchive.self, from: blob),
               let state = archive.state {
                return .saved(state)
            }
            return .missing
        }
        // The JSON-fallback archives are the legacy ones the state field
        // postdates; deciding from the file's presence avoids decoding a
        // whole item payload just to answer this.
        let hasJSONArchive = FileManager.default.fileExists(
            atPath: url(sessionKey(id)).path)
            || FileManager.default.fileExists(atPath: url(stateKey(id)).path)
        return hasJSONArchive ? .missing : .noArchive
    }

    func session(_ id: String) -> V2SessionArchive? {
        read(sessionKey(id), as: V2SessionArchive.self)
            ?? read(stateKey(id), as: V2SessionArchive.self)
    }
    /// Decodes the archived timeline here, off the main actor; a malformed item
    /// is skipped instead of discarding the whole session. The SubAgent
    /// activity cache is decoded here too, so restoring a few hundred child
    /// rows never blocks the main actor.
    func restoreSession(_ id: String,
                        window: Int = V2SessionCachePolicy.defaultOpeningWindow,
                        byteBudget: Int = .max) -> V2SessionRestore? {
        guard valid else { return nil }
        // P2 read path: the row store is the source when it holds this
        // session. A missing/malformed database row falls back to the JSON
        // archive, which also lazily imports that archive into the store.
        if let database = timelineStore(),
           let stored = try? database.read(sessionID: id, limit: max(1, window),
                                           byteBudget: byteBudget),
           let state = stored.meta.stateBlob,
           let decodedArchive = try? JSONDecoder().decode(V2SessionArchive.self, from: state) {
            // A failed database write must not beat a newer JSON archive.
            // The fence is the last successful content write, not
            // `last_access`: a read touches that one (the LRU timestamp), so
            // it cannot prove the database holds the newest archive — and the
            // safety net is written right after a failure, often within
            // seconds of the last touch. A row written before the write stamp
            // existed falls back to its last access. This branch never
            // deletes the JSON either: only a successful upsert retires it
            // (saveSession/saveSessionChanges or the import below), so a
            // restore cannot throw away the only copy of the newest draft,
            // queue or rows (2026-12-07).
            let jsonModified = try? url(sessionKey(id))
                .resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate
            let databaseIsCurrent: Bool
            if let jsonModified {
                databaseIsCurrent = jsonModified.timeIntervalSince1970 <= stored.meta.writeStamp
            } else {
                databaseIsCurrent = true
            }
            if databaseIsCurrent {
                var archive = decodedArchive
                archive.hasOlderItems = archive.hasOlderItems || stored.meta.hasOlderItems
                let items = decodeRows(stored.rows)
                let activity = (archive.subAgentActivity ?? [:]).mapValues { values in
                    values.compactMap { try? V2TimelineItem(json: $0) }
                }
                let localOlder: Bool
                if let first = items.first?.orderSeq {
                    localOlder = (try? database.hasOlderRows(sessionID: id,
                                                             beforeOrderSeq: first)) ?? false
                } else {
                    localOlder = false
                }
                // An offline read must still refresh the LRU timestamp.
                try? database.touch(sessionID: id, at: Date().timeIntervalSince1970)
                return V2SessionRestore(archive: archive, items: items,
                    subAgentActivity: activity, localHasOlderRows: localOlder,
                    payloadBytes: stored.rows.reduce(0) { $0 + $1.payload.count },
                    rowGeneration: rowGeneration(id))
            }
        }

        guard let archive = session(id) else { return nil }
        let activity = (archive.subAgentActivity ?? [:]).mapValues { values in
            values.compactMap { try? V2TimelineItem(json: $0) }
        }
        // Lazy, idempotent migration: an archive written before the row store
        // existed is imported on its first open, then the next open reads the
        // database. No startup scan and no extra blocking on the launch path.
        let database = timelineStore()
        var importedGeneration: Int?
        if let database {
            do {
                try database.upsert(archive.timelineSnapshot())
                importedGeneration = rowGeneration(id)
                // The rows and the state now live in the database; the JSON
                // copy would only take space and could shadow later saves.
                retireLegacyJSON(id)
            } catch {
                Self.log.error("timeline lazy import failed: \(String(describing: error), privacy: .public)")
            }
        }
        // The JSON archive is the older store: bound its opening read the same
        // way the row store bounds a database read.
        let windowed = max(1, window)
        let items = archive.items.compactMap { try? V2TimelineItem(json: $0) }
        return V2SessionRestore(archive: archive,
            items: Array(items.suffix(windowed)),
            subAgentActivity: activity,
            localHasOlderRows: database != nil && items.count > windowed,
            rowGeneration: importedGeneration)
    }
    /// Older rows for the paging path. `nil` means the row store is not
    /// available; an empty page means the store has no older row.
    func olderRows(sessionID: String, beforeOrderSeq: Int, limit: Int) -> V2LocalTimelinePage? {
        guard let database = timelineStore(),
              let rows = try? database.olderRows(sessionID: sessionID,
                                                 beforeOrderSeq: beforeOrderSeq,
                                                 limit: max(1, limit) + 1) else { return nil }
        // `rows` is ascending and carries one extra oldest row when more
        // history exists; keep the newest `limit` rows and drop that probe.
        let bounded = Array(rows.suffix(max(1, limit)))
        return V2LocalTimelinePage(items: decodeRows(bounded), hasMore: rows.count > limit,
                                   rowGeneration: rowGeneration(sessionID))
    }

    /// Newer rows for `loadLatest`: the newest page plus whether the store
    /// still holds older rows beside it.
    func latestRows(sessionID: String, limit: Int) -> V2LocalTimelinePage? {
        guard let database = timelineStore(),
              let stored = try? database.latestRows(sessionID: sessionID, limit: max(1, limit)) else {
            return nil
        }
        let items = decodeRows(stored.rows)
        let hasMore: Bool
        if let first = items.first?.orderSeq {
            hasMore = (try? database.hasOlderRows(sessionID: sessionID,
                                                  beforeOrderSeq: first)) ?? false
        } else {
            hasMore = false
        }
        return V2LocalTimelinePage(items: items, hasMore: hasMore,
            cursor: stored.cursor, hasNewerRows: stored.hasNewerItems,
            rowGeneration: rowGeneration(sessionID))
    }

    /// Newest cached rows for the conversation outline, decoded here so the
    /// panel never decodes JSON on the main actor. `nil` means the row store is
    /// unavailable or holds none of this session's rows.
    func outlineItems(sessionID: String, limit: Int, byteBudget: Int) -> [V2TimelineItem]? {
        guard let database = timelineStore(),
              let stored = try? database.read(sessionID: sessionID, limit: max(1, limit),
                                              byteBudget: byteBudget),
              !stored.rows.isEmpty else { return nil }
        let items = decodeRows(stored.rows)
        return items.isEmpty ? nil : items
    }

    func cacheUsage() -> LocalCacheUsage {
        // The New Session draft's attachments are user work, but their bytes
        // still occupy the account's cache directory, so the Settings page
        // must see them.
        let legacy = legacyJSONBytes() + newSessionDraftBytes()
        guard let database = timelineStore(),
              let usage = try? database.cacheUsage() else {
            return LocalCacheUsage(bytes: legacy, sessions: 0)
        }
        return LocalCacheUsage(bytes: usage.bytes + legacy, sessions: usage.sessions)
    }

    private func legacyJSONBytes() -> Int64 {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return files.reduce(0) { total, file in
            guard file.lastPathComponent.hasPrefix("session-"),
                  let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
                return total
            }
            return total + Int64(size)
        }
    }

    /// Evicted/cleared sessions keep their metadata (drafts, queue,
    /// notification state) in the database. Their rows are gone, so the
    /// row generation moves on and any legacy JSON copy is removed so it
    /// cannot resurrect them — unless that copy is newer than the archive a
    /// successful database write landed: then it is a failed write's safety
    /// net holding the newest draft/queue/rows, which the metadata half does
    /// not know, so it stays for the next restore to import (2026-12-07).
    private func retireDroppedRows(_ ids: [String], database: TimelineDatabase) {
        for id in ids {
            bumpRowGeneration(id)
            retiredLegacyJSON.remove(id)
            if legacyJSONIsNewer(id, database: database) { continue }
            retireLegacyJSON(id)
        }
    }

    /// True when the session's JSON archive is newer than the last write the
    /// database confirmed. Such a file must not be deleted by a read or by
    /// cache maintenance: it is the only copy of what the failed write held.
    private func legacyJSONIsNewer(_ id: String, database: TimelineDatabase) -> Bool {
        guard let modified = try? url(sessionKey(id))
            .resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate else { return false }
        guard let writtenAt = try? database.writeStamp(sessionID: id) else { return false }
        return modified.timeIntervalSince1970 > writtenAt
    }

    private func rowGeneration(_ id: String) -> Int { rowGenerations[id] ?? 0 }
    private func bumpRowGeneration(_ id: String) { rowGenerations[id, default: 0] += 1 }

    /// Removes the session's legacy JSON files (`session-*`, `state-*`).
    private func retireLegacyJSON(_ id: String) {
        guard !retiredLegacyJSON.contains(id) else { return }
        try? FileManager.default.removeItem(at: url(sessionKey(id)))
        try? FileManager.default.removeItem(at: url(stateKey(id)))
        retiredLegacyJSON.insert(id)
    }

    /// Evicts whole sessions until the row store fits `limitBytes` (see
    /// `TimelineDatabase.evict`) and removes the legacy JSON cache of every
    /// evicted session so it cannot resurrect the rows on the next open —
    /// except a JSON newer than the database's last write (a failed write's
    /// safety net), which is kept for the next restore to import.
    @discardableResult
    func trimCache(to limitBytes: Int64, protecting protected: Set<String> = []) -> [String] {
        guard let database = timelineStore(),
              let evicted = try? database.evict(toFit: limitBytes, protecting: protected) else { return [] }
        retireDroppedRows(evicted, database: database)
        return evicted
    }

    @discardableResult
    func clearCache(keepingPinned: Bool = true) -> LocalCacheUsage {
        guard let database = timelineStore() else {
            // The row store is off: the legacy JSON cache is still the only
            // cache, so clearing it must work from Settings too.
            if let files = try? FileManager.default.contentsOfDirectory(at: directory,
                                                                        includingPropertiesForKeys: nil) {
                for file in files where file.lastPathComponent.hasPrefix("session-")
                    || file.lastPathComponent.hasPrefix("state-") {
                    try? FileManager.default.removeItem(at: file)
                }
            }
            return cacheUsage()
        }
        let cleared = (try? database.clearCache(keepingPinned: keepingPinned)) ?? []
        retireDroppedRows(cleared, database: database)
        return cacheUsage()
    }

    /// Enforces the user's cache limit (Automatic resolves against free
    /// disk) by whole-session eviction and returns the resulting usage.
    /// Runs at launch, on entering the background and when Settings changes
    /// the limit — never on the save path. `limitBytes` overrides the
    /// setting (tests). The image cache is a separate budget.
    @discardableResult
    func enforceCacheLimit(protecting protected: Set<String> = [],
                           limitBytes: Int64? = nil) -> LocalCacheUsage {
        let limit = limitBytes ?? LocalCachePolicy.effectiveLimit(freeBytes: Self.freeDiskBytes())
        // The draft bytes count against the same budget `cacheUsage` reports;
        // they are not evictable (user work), so the sessions yield instead.
        trimCache(to: max(0, limit - legacyJSONBytes() - newSessionDraftBytes()), protecting: protected)
        return cacheUsage()
    }

    /// Records that the user opened the session (eviction order).
    func markOpened(_ id: String, at date: Date) {
        guard valid, let database = timelineStore() else { return }
        try? database.markOpened(sessionID: id, at: date.timeIntervalSince1970)
    }

    private static func freeDiskBytes() -> Int64? {
        LocalCachePolicy.deviceFreeBytes()
    }

    /// Mirrors pin flags into the row store. The first sight of a session in
    /// a launch passes its pin when it is set (never a false downgrade), so a
    /// pin made on another device is reconciled even when this device never
    /// opened that session; later frames pass the changed pins. Values that
    /// already match are not rewritten.
    func updatePinned(_ values: [String: Bool]) {
        guard let database = timelineStore() else { return }
        try? database.setPinned(values)
    }

    func hasOlderRows(sessionID: String, beforeOrderSeq: Int) -> Bool {
        guard let database = timelineStore(),
              let value = try? database.hasOlderRows(sessionID: sessionID,
                                                     beforeOrderSeq: beforeOrderSeq) else {
            return false
        }
        return value
    }

    private func decodeRows(_ rows: [TimelineRow]) -> [V2TimelineItem] {
        rows.compactMap { row in
            guard let raw = try? JSONDecoder().decode(JSONValue.self, from: row.payload) else {
                return nil
            }
            return try? V2TimelineItem(json: raw)
        }
    }

    func saveDashboard(_ value: V2DashboardArchive) { write(value, key: "dashboard") }

    // MARK: - New Session draft

    /// The New Session page's pending attachments (see
    /// `V2NewSessionDraftArchive`). Kept beside the dashboard record in the
    /// account-scoped directory, so the same lifecycle covers it: sign-out
    /// removes the directory, and `cacheUsage` counts the bytes.
    func newSessionDraft() -> V2NewSessionDraftArchive? {
        read(newSessionDraftKey, as: V2NewSessionDraftArchive.self)
    }

    /// Why a New Session draft record reached (or did not reach) the disk.
    /// The draft keeps the full original bytes, so an image-heavy draft can
    /// legitimately exceed the per-record budget; the model turns `tooLarge`
    /// into a visible message instead of retrying the same payload forever.
    nonisolated enum NewSessionDraftWrite: Equatable {
        case saved
        case tooLarge
        case failed
    }

    @discardableResult
    func saveNewSessionDraft(_ value: V2NewSessionDraftArchive) -> NewSessionDraftWrite {
        guard valid else { return .failed }
        guard let bytes = try? JSONEncoder().encode(Envelope(version: 1, value: value)) else { return .failed }
        guard bytes.count <= recordByteLimit else { return .tooLarge }
        return writeEncoded(bytes, key: newSessionDraftKey) ? .saved : .failed
    }

    /// The user cleared or sent the draft. Unlike session drafts (which keep
    /// their metadata row even when evicted), this record has no other copy,
    /// so an empty draft removes the file instead of leaving a stale one.
    func removeNewSessionDraft() {
        guard valid else { return }
        try? FileManager.default.removeItem(at: url(newSessionDraftKey))
    }

    private func newSessionDraftBytes() -> Int64 {
        guard let size = try? url(newSessionDraftKey)
            .resourceValues(forKeys: [.fileSizeKey]).fileSize else { return 0 }
        return Int64(size)
    }

    /// A full save: every row of the archive's window plus its state. Used
    /// by tests and by callers without row-diff bookkeeping. With the row
    /// store available nothing is written to JSON any more; the JSON archive
    /// is only the fallback when the database cannot open.
    @discardableResult
    func saveSession(_ value: V2SessionArchive) -> Bool {
        guard valid, !removedSessions.contains(value.session.id) else { return false }
        let value = boundedActivity(value)
        if let database = timelineStore() {
            do { try database.upsert(value.timelineSnapshot()) }
            catch {
                Self.log.error("timeline write failed: \(String(describing: error), privacy: .public)")
                return writeSafetyNet(value)
            }
            retireLegacyJSON(value.session.id)
            return true
        }
        return saveJSON(value)
    }

    /// The row-diff save: writes the changed rows, deletes the rows proven
    /// gone and replaces the state half, all in one transaction. Returns nil
    /// when nothing was written, so the caller keeps its dirty marks and
    /// retries. A session removed (or a store closed) since the save was
    /// built answers "written": there is nothing left to retry.
    func saveSessionChanges(_ save: V2SessionSave) -> V2SessionSaveResult? {
        let id = save.archive.session.id
        guard valid, !removedSessions.contains(id) else {
            return V2SessionSaveResult(generation: rowGeneration(id), wroteAllRows: true)
        }
        let archive = boundedActivity(save.archive)
        if let database = timelineStore() {
            let generation = rowGeneration(id)
            let full = save.baseGeneration != generation
            var snapshot = full
                ? archive.timelineSnapshot()
                : archive.deltaTimelineSnapshot(changedRows: save.changedRows,
                                                deletedRowIDs: save.deletedRowIDs)
            snapshot.lastOpened = save.lastOpened
            do { try database.upsert(snapshot) }
            catch {
                Self.log.error("timeline row-diff write failed: \(String(describing: error), privacy: .public)")
                // The caller keeps its dirty marks and retries; meanwhile
                // the whole archive (drafts and queue included) is on disk.
                _ = writeSafetyNet(archive)
                return nil
            }
            retireLegacyJSON(id)
            return V2SessionSaveResult(generation: generation, wroteAllRows: full)
        }
        return saveJSON(archive)
            ? V2SessionSaveResult(generation: rowGeneration(id), wroteAllRows: true) : nil
    }

    /// A database write failed (disk full, I/O error): keep the whole
    /// archive as a JSON file so a kill before the retry loses nothing. The
    /// read path already prefers a JSON archive newer than the database row
    /// and imports it; the next successful database write retires it. The row
    /// generation moves on, so that write is a full window, never a diff
    /// against rows that may not have landed.
    private func writeSafetyNet(_ value: V2SessionArchive) -> Bool {
        bumpRowGeneration(value.session.id)
        return saveJSON(value)
    }

    /// The activity cache's byte budget needs encoded sizes, so it is
    /// applied here, off the main actor, right before serialization.
    private func boundedActivity(_ value: V2SessionArchive) -> V2SessionArchive {
        guard let cached = value.subAgentActivity, !cached.isEmpty else { return value }
        var value = value
        let cards = cached.mapValues { values in
            values.compactMap { try? V2TimelineItem(json: $0) }
        }
        let bounded = SubAgentActivityArchive.bounded(cards, limits: .default)
        value.subAgentActivity = bounded.isEmpty ? nil : bounded.mapValues { $0.map(\.raw) }
        return value
    }

    /// The JSON fallback for a store whose database cannot open: the whole
    /// archive in one file, as before the row store.
    private func saveJSON(_ value: V2SessionArchive) -> Bool {
        let key = sessionKey(value.session.id)
        // Rewriting an existing archive cannot exceed the session count; only a
        // new file or a byte-limit check needs the directory scan.
        let isNew = !FileManager.default.fileExists(atPath: url(key).path)
        guard write(value, key: key) else { return false }
        // A stale state-only file must not shadow the regenerated content.
        try? FileManager.default.removeItem(at: url(stateKey(value.session.id)))
        retiredLegacyJSON.remove(value.session.id)
        savesSinceTrim += 1
        if isNew || savesSinceTrim >= 20 { trim(); savesSinceTrim = 0 }
        return true
    }
    func removeSession(_ id: String) {
        removedSessions.insert(id)
        bumpRowGeneration(id)
        try? FileManager.default.removeItem(at: url(sessionKey(id)))
        try? FileManager.default.removeItem(at: url(stateKey(id)))
        if let database = timelineStore() {
            do { try database.removeSession(id) }
            catch { Self.log.error("timeline shadow delete failed: \(String(describing: error), privacy: .public)") }
        }
    }
    func close(removing: Bool) {
        valid = false
        // The New Session draft belongs to this account scope. Teardown is an
        // account boundary, and `removeNewSessionDraft` refuses once the store
        // is invalid, so an in-flight removal task would leave the record
        // (including its image bytes) behind for a cache that gets reused.
        try? FileManager.default.removeItem(at: url(newSessionDraftKey))
        do { try timelineDatabase?.close() }
        catch { Self.log.error("timeline database close failed: \(String(describing: error), privacy: .public)") }
        timelineDatabase = nil
        didOpenTimelineDatabase = false
        if removing { try? FileManager.default.removeItem(at: directory) }
    }
    /// Opens the row store lazily from the actor, never from the main actor.
    private func timelineStore() -> TimelineDatabase? {
        guard valid else { return nil }
        if !didOpenTimelineDatabase {
            didOpenTimelineDatabase = true
            guard timelineDatabaseEnabled else { return nil }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                timelineDatabase = try TimelineDatabase(
                    path: directory.appendingPathComponent("timeline.sqlite").path)
            } catch {
                timelineDatabase = nil
                // Do not latch a failed open: a full disk or a transient lock
                // must not leave the library (and its dashboard tables) dead
                // for the whole process.
                didOpenTimelineDatabase = false
                Self.log.error("timeline database open failed: \(String(describing: error), privacy: .public)")
            }
        }
        return timelineDatabase
    }
    private func read<Value: Codable>(_ key: String, as: Value.Type) -> Value? {
        guard valid else { return nil }
        let location = url(key)
        guard let size = try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= recordByteLimit,
              let bytes = try? Data(contentsOf: location),
              let envelope = try? JSONDecoder().decode(Envelope<Value>.self, from: bytes), envelope.version == 1 else { return nil }
        return envelope.value
    }
    @discardableResult
    private func write<Value: Codable>(_ value: Value, key: String) -> Bool {
        guard valid, let bytes = try? JSONEncoder().encode(Envelope(version: 1, value: value)), bytes.count <= recordByteLimit else { return false }
        return writeEncoded(bytes, key: key)
    }
    /// Writes an already-encoded envelope. A full/unavailable disk must not
    /// prevent reading or sending, so failures only report false.
    private func writeEncoded(_ bytes: Data, key: String) -> Bool {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var folder = directory; var values = URLResourceValues(); values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            #if os(iOS)
            try bytes.write(to: url(key), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try bytes.write(to: url(key), options: .atomic)
            #endif
            return true
        } catch {
            return false
        }
    }
    private func trim() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
        // A safety-net JSON written after a failed database write is newer
        // than the archive the database last landed; the count/size cap must
        // not delete it, or a burst of failed writes would drop the oldest
        // safety nets. The file name's digest maps back to its session's
        // write stamp.
        let writeStamps = legacyJSONWriteStamps()
        let sessions = files.filter { $0.lastPathComponent.hasPrefix("session-") }.sorted {
            (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                > (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        var bytes = 0
        for (index, file) in sessions.enumerated() {
            bytes += (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard index >= maximumSessions || bytes > 128 * 1024 * 1024 else { continue }
            if legacyJSONIsNewerThan(file, writeStamps: writeStamps) { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Write stamps of every session the row store knows, keyed by the file
    /// name a legacy JSON archive for it would have (`session-<digest>.json`).
    /// Uses the already-open store only: the JSON fallback path must not open
    /// a database just to trim.
    private func legacyJSONWriteStamps() -> [String: Double] {
        guard let database = timelineDatabase,
              let stamps = try? database.writeStamps() else { return [:] }
        var byFile: [String: Double] = [:]
        byFile.reserveCapacity(stamps.count)
        for (id, stamp) in stamps { byFile[sessionKey(id) + ".json"] = stamp }
        return byFile
    }

    private func legacyJSONIsNewerThan(_ file: URL, writeStamps: [String: Double]) -> Bool {
        guard let writtenAt = writeStamps[file.lastPathComponent] else {
            // With the row store open, a file it knows nothing about is the
            // only copy of that session — a failed first save (no metadata
            // row yet) or a pre-store archive waiting for its lazy import.
            // The cap must not delete it. Without the row store every file
            // is unstamped, and the cap still bounds the legacy JSON cache.
            return timelineDatabase != nil
        }
        guard let modified = try? file
            .resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate else { return false }
        return modified.timeIntervalSince1970 > writtenAt
    }

    private func sessionKey(_ id: String) -> String { "session-" + V2RestorationStore.digest(id) }
    /// A state-only archive an older build kept after eviction/clear. Still
    /// read (and then retired) so an upgrade keeps its drafts.
    private func stateKey(_ id: String) -> String { "state-" + V2RestorationStore.digest(id) }
    /// One record per account scope: the directory already carries the scope.
    private var newSessionDraftKey: String { "new-session-draft" }
    private func url(_ key: String) -> URL { directory.appendingPathComponent(key + ".json") }
}
