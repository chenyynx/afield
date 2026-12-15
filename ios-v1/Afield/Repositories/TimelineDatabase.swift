import Foundation
import GRDB
import AfieldData

/// One timeline row as stored in the local database. `payload` is the original
/// item JSON (`V2TimelineItem.raw`), so the row can be decoded back without a
/// second model.
nonisolated struct TimelineRow: Sendable, Equatable {
    let id: String
    let orderSeq: Int
    let updatedSeq: Int
    let payload: Data
}

/// The session metadata plus its rows. Built on the main actor from
/// `V2SessionArchive` and handed to the database actor.
nonisolated struct TimelineSnapshot: Sendable {
    let sessionID: String
    let cursor: String
    let hasOlderItems: Bool
    let hasNewerItems: Bool
    let excludesAgentChildren: Bool
    let pinned: Bool
    let lastAccess: Double
    let cacheBytes: Int64
    let stateBlob: Data
    let rows: [TimelineRow]
    /// Rows the window proved deleted (absent inside the span it covers).
    /// Removed in the same transaction as the upsert.
    var deletedRowIDs: [String] = []
    /// When the user last opened the session (seconds since 1970), or nil
    /// when the writer does not know. Stored as the max of the old and new
    /// value; a new row without one starts at `lastAccess`.
    var lastOpened: Double? = nil
}

nonisolated struct TimelineMeta: Sendable {
    let cursor: String
    let hasOlderItems: Bool
    let hasNewerItems: Bool
    let excludesAgentChildren: Bool
    let pinned: Bool
    let lastAccess: Double
    /// When this row last landed with a successful content write, or 0 for a
    /// row written before the stamp existed. Unlike `last_access`, reads and
    /// LRU touches never move it, so it can fence the JSON-vs-database
    /// freshness check (a failed write's safety-net JSON must not be
    /// mistaken for a stale leftover).
    let contentWrittenAt: Double
    let stateBlob: Data?

    /// The fence the JSON-vs-database check uses: the last successful content
    /// write, falling back to `last_access` for a row written before the
    /// stamp existed.
    var writeStamp: Double { contentWrittenAt > 0 ? contentWrittenAt : lastAccess }
}

/// GRDB-backed row store. Owned by `V2LocalStore` and only ever called from its
/// actor, so no database work runs on the main actor.
nonisolated final class TimelineDatabase {
    /// Internal so the dashboard-library extension (same module, separate
    /// file) can run its own reads/writes through the same pool.
    let pool: DatabasePool

    init(path: String) throws {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA busy_timeout = 1000")
            // DatabasePool prepares reader connections too; these pragmas are
            // writable-connection only and fail with SQLITE_READONLY otherwise.
            if !db.configuration.readonly {
                try db.execute(sql: "PRAGMA synchronous = NORMAL")
                // New databases reclaim deleted rows instead of growing
                // forever; databases created before this need one VACUUM.
                try db.execute(sql: "PRAGMA auto_vacuum = FULL")
            }
        }
        pool = try DatabasePool(path: path, configuration: configuration)
        try Self.migrator.migrate(pool)
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_timeline_store") { db in
            try db.create(table: "session_meta") { table in
                table.column("session_id", .text).primaryKey()
                table.column("cursor", .text).notNull()
                table.column("has_older", .boolean).notNull()
                table.column("has_newer", .boolean).notNull()
                table.column("excludes_agent_children", .boolean).notNull().defaults(to: false)
                table.column("last_access", .double).notNull()
                table.column("pinned", .boolean).notNull().defaults(to: false)
                table.column("cache_bytes", .integer).notNull().defaults(to: 0)
                table.column("state_blob", .blob)
            }
            try db.create(table: "timeline_items") { table in
                table.column("session_id", .text).notNull()
                table.column("item_id", .text).notNull()
                table.column("order_seq", .integer).notNull()
                table.column("updated_seq", .integer).notNull()
                table.column("payload", .blob).notNull()
                table.primaryKey(["session_id", "item_id"])
            }
            try db.create(index: "timeline_items_window",
                          on: "timeline_items", columns: ["session_id", "order_seq"])
            try db.create(table: "schema_state") { table in
                table.column("key", .text).primaryKey()
                table.column("value", .blob)
            }
        }
        migrator.registerMigration("v2_dashboard_library") { db in
            try db.create(table: "dashboard_sessions") { table in
                table.column("session_id", .text).primaryKey()
                table.column("connector_id", .text).notNull()
                table.column("archived", .boolean).notNull().defaults(to: false)
                table.column("updated_seq", .integer).notNull().defaults(to: 0)
                table.column("payload", .blob).notNull()
            }
            try db.create(index: "dashboard_sessions_connector",
                          on: "dashboard_sessions", columns: ["connector_id"])
            try db.create(table: "dashboard_connectors") { table in
                table.column("id", .text).primaryKey()
                table.column("payload", .blob).notNull()
            }
            try db.create(table: "dashboard_projects") { table in
                table.column("id", .text).primaryKey()
                table.column("connector_id", .text).notNull()
                table.column("payload", .blob).notNull()
            }
            try db.create(index: "dashboard_projects_connector",
                          on: "dashboard_projects", columns: ["connector_id"])
            try db.create(table: "dashboard_meta") { table in
                table.column("key", .text).primaryKey()
                table.column("value", .text).notNull()
            }
        }
        migrator.registerMigration("v1_last_opened") { db in
            // Whole-session eviction orders by when the user last opened a
            // session, not by when a save last touched it. Existing rows
            // start from their last access.
            try db.alter(table: "session_meta") { table in
                table.add(column: "last_opened", .double).notNull().defaults(to: 0)
            }
            try db.execute(sql: "UPDATE session_meta SET last_opened = last_access")
        }
        migrator.registerMigration("v4_content_written_at") { db in
            // The JSON-vs-database freshness fence. `last_access` moves when a
            // read touches the LRU, so it cannot prove the database holds the
            // newest archive; this stamp moves only with a successful upsert.
            // Existing rows: their last access is the closest available
            // evidence of that write. Reads keep touching `last_access` for
            // the LRU order, but the freshness check no longer reads it, so a
            // touch cannot make a newer safety-net JSON look stale.
            try db.alter(table: "session_meta") { table in
                table.add(column: "content_written_at", .double).notNull().defaults(to: 0)
            }
            try db.execute(sql: "UPDATE session_meta SET content_written_at = last_access")
        }
        migrator.registerMigration("v5_local_state_only") { db in
            // G1: the raw AAP snapshot cache owns conversation content; mapped
            // timeline rows are stale duplicates. Keep only the local state
            // half of each saved archive (drafts, queue, previews, SubAgent
            // activity) and recompute the cacheable byte columns.
            try db.execute(sql: "DELETE FROM timeline_items")
            let ids = try String.fetchAll(db, sql: "SELECT session_id FROM session_meta")
            for id in ids {
                let data = try Data.fetchOne(db, sql: """
                    SELECT state_blob FROM session_meta WHERE session_id = ?
                    """, arguments: [id])
                if let data,
                   var archive = try? JSONDecoder().decode(V2SessionArchive.self, from: data) {
                    archive = archive.localStateOnly()
                    if let encoded = try? JSONEncoder().encode(archive) {
                        try db.execute(sql: """
                            UPDATE session_meta
                            SET state_blob = ?, cursor = '', has_older = 0, has_newer = 0
                            WHERE session_id = ?
                            """, arguments: [encoded, id])
                    }
                } else {
                    try db.execute(sql: """
                        UPDATE session_meta
                        SET state_blob = NULL, cursor = '', has_older = 0, has_newer = 0
                        WHERE session_id = ?
                        """, arguments: [id])
                }
                try Self.updateCacheBytes(db, sessionID: id)
            }
        }
        return migrator
    }

    /// Full replacement. Used for migrations/tests only; normal saves must
    /// upsert, because a slid in-memory window does not mean the rows outside
    /// it were deleted.
    func replace(_ snapshot: TimelineSnapshot) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM timeline_items WHERE session_id = ?",
                           arguments: [snapshot.sessionID])
            try Self.upsertRows(db, snapshot)
            try Self.upsertMeta(db, snapshot)
            try Self.updateCacheBytes(db, sessionID: snapshot.sessionID)
        }
    }

    /// Normal save: upsert the snapshot's rows and metadata without deleting
    /// rows that are merely outside the current in-memory window. A row-diff
    /// save carries only the changed rows plus the rows proven deleted; the
    /// metadata (cursor, state) lands in the same transaction as the rows it
    /// covers, so a kill can never leave a cursor ahead of its rows.
    func upsert(_ snapshot: TimelineSnapshot) throws {
        try pool.write { db in
            for id in snapshot.deletedRowIDs {
                try db.execute(sql: """
                    DELETE FROM timeline_items WHERE session_id = ? AND item_id = ?
                    """, arguments: [snapshot.sessionID, id])
            }
            try Self.upsertRows(db, snapshot)
            try Self.upsertMeta(db, snapshot)
            try Self.updateCacheBytes(db, sessionID: snapshot.sessionID)
        }
    }

    private static func upsertRows(_ db: Database, _ snapshot: TimelineSnapshot) throws {
        for row in snapshot.rows {
            try db.execute(sql: """
                INSERT INTO timeline_items
                    (session_id, item_id, order_seq, updated_seq, payload)
                VALUES
                    (:sessionID, :itemID, :orderSeq, :updatedSeq, :payload)
                ON CONFLICT(session_id, item_id) DO UPDATE SET
                    order_seq = excluded.order_seq,
                    updated_seq = excluded.updated_seq,
                    payload = excluded.payload
                WHERE excluded.updated_seq >= timeline_items.updated_seq
                """, arguments: [
                    "sessionID": snapshot.sessionID,
                    "itemID": row.id,
                    "orderSeq": row.orderSeq,
                    "updatedSeq": row.updatedSeq,
                    "payload": row.payload,
                ])
        }
    }

    /// A save never carries the pin flag: `pinned` has a single writer,
    /// `setPinned` (a local pin/unpin or the dashboard reconciliation). An
    /// archive's `session.pinned` can lag a pin made on another device (the
    /// projection only sees it on the next metadata frame), and writing it
    /// here flipped the column back — then eviction and "Clear cache" treated
    /// the session as unpinned. The INSERT half still seeds a brand-new row
    /// from the archive, since there is no stored value to keep.
    /// `writtenAt` is the v4 content-write stamp; a conflict updates it only
    /// when this save actually lands.
    private static func upsertMeta(_ db: Database, _ snapshot: TimelineSnapshot,
                                   writtenAt: Double = Date().timeIntervalSince1970) throws {
        try db.execute(sql: """
            INSERT INTO session_meta
                (session_id, cursor, has_older, has_newer,
                 excludes_agent_children, last_access, pinned, cache_bytes, state_blob,
                 last_opened, content_written_at)
            VALUES
                (:sessionID, :cursor, :hasOlder, :hasNewer,
                 :excludesAgentChildren, :lastAccess, :pinned, :cacheBytes, :stateBlob,
                 COALESCE(:lastOpened, :lastAccess), :writtenAt)
            ON CONFLICT(session_id) DO UPDATE SET
                cursor = excluded.cursor,
                has_older = excluded.has_older,
                has_newer = excluded.has_newer,
                excludes_agent_children = excluded.excludes_agent_children,
                last_access = excluded.last_access,
                cache_bytes = excluded.cache_bytes,
                state_blob = excluded.state_blob,
                last_opened = MAX(session_meta.last_opened,
                                  COALESCE(:lastOpened, session_meta.last_opened)),
                content_written_at = excluded.content_written_at
            """, arguments: [
                "sessionID": snapshot.sessionID,
                "cursor": snapshot.cursor,
                "hasOlder": snapshot.hasOlderItems,
                "hasNewer": snapshot.hasNewerItems,
                "excludesAgentChildren": snapshot.excludesAgentChildren,
                "lastAccess": snapshot.lastAccess,
                "pinned": snapshot.pinned,
                "cacheBytes": snapshot.cacheBytes,
                "stateBlob": snapshot.stateBlob,
                "lastOpened": snapshot.lastOpened,
                "writtenAt": writtenAt,
            ])
    }

    /// `byteBudget` bounds the decoded payload, not just the row count: one
    /// 1.2 MB tool output can outweigh hundreds of short messages. The newest
    /// row is always kept.
    func read(sessionID: String, limit: Int,
              byteBudget: Int = .max) throws -> (meta: TimelineMeta, rows: [TimelineRow])? {
        try pool.read { db in
            guard let metaRow = try Row.fetchOne(db, sql: """
                SELECT cursor, has_older, has_newer, excludes_agent_children,
                       pinned, last_access, state_blob, content_written_at
                FROM session_meta WHERE session_id = ?
                """, arguments: [sessionID]) else { return nil }
            let meta = TimelineMeta(
                cursor: metaRow["cursor"],
                hasOlderItems: metaRow["has_older"],
                hasNewerItems: metaRow["has_newer"],
                excludesAgentChildren: metaRow["excludes_agent_children"],
                pinned: metaRow["pinned"],
                lastAccess: metaRow["last_access"],
                contentWrittenAt: metaRow["content_written_at"],
                stateBlob: metaRow["state_blob"])
            let newestFirst = try Row.fetchAll(db, sql: """
                SELECT item_id, order_seq, updated_seq, payload
                FROM timeline_items
                WHERE session_id = ?
                ORDER BY order_seq DESC, item_id DESC
                LIMIT ?
                """, arguments: [sessionID, max(1, limit)]).map { row in
                    TimelineRow(id: row["item_id"],
                                orderSeq: row["order_seq"],
                                updatedSeq: row["updated_seq"],
                                payload: row["payload"])
                }
            var kept: [TimelineRow] = []
            var bytes = 0
            kept.reserveCapacity(newestFirst.count)
            for row in newestFirst {
                if byteBudget < Int.max, !kept.isEmpty,
                   bytes + row.payload.count > byteBudget { break }
                bytes += row.payload.count
                kept.append(row)
            }
            return (meta: meta, rows: Array(kept.reversed()))
        }
    }

    /// The archive metadata blob only, without its rows. The open path uses it
    /// to decide whether the runtime state must be read separately.
    func savedStateBlob(sessionID: String) throws -> Data? {
        try pool.read { db in
            try Data.fetchOne(db, sql: """
                SELECT state_blob FROM session_meta WHERE session_id = ?
                """, arguments: [sessionID])
        }
    }

    func olderRows(sessionID: String, beforeOrderSeq: Int, limit: Int) throws -> [TimelineRow] {
        try pool.read { db in
            Array(try Row.fetchAll(db, sql: """
                SELECT item_id, order_seq, updated_seq, payload
                FROM timeline_items
                WHERE session_id = ? AND order_seq < ?
                ORDER BY order_seq DESC, item_id DESC
                LIMIT ?
                """, arguments: [sessionID, beforeOrderSeq, max(1, limit)])
                .map(Self.timelineRow)
                .reversed())
        }
    }

    /// Newest rows plus the two metadata fields the local-first latest path
    /// needs. Deliberately does not read `state_blob`: a return-to-bottom must
    /// not decode drafts/previews just to decide whether the page is current.
    func latestRows(sessionID: String, limit: Int) throws
        -> (cursor: String, hasNewerItems: Bool, rows: [TimelineRow])? {
        try pool.read { db in
            guard let meta = try Row.fetchOne(db, sql: """
                SELECT cursor, has_newer FROM session_meta WHERE session_id = ?
                """, arguments: [sessionID]) else { return nil }
            let rows = try Row.fetchAll(db, sql: """
                SELECT item_id, order_seq, updated_seq, payload
                FROM timeline_items
                WHERE session_id = ?
                ORDER BY order_seq DESC, item_id DESC
                LIMIT ?
                """, arguments: [sessionID, max(1, limit)])
                .map(Self.timelineRow)
                .reversed()
            return (cursor: meta["cursor"], hasNewerItems: meta["has_newer"],
                    rows: Array(rows))
        }
    }

    private static func timelineRow(_ row: Row) -> TimelineRow {
        TimelineRow(id: row["item_id"], orderSeq: row["order_seq"],
                    updatedSeq: row["updated_seq"], payload: row["payload"])
    }

    /// The pin column's only writer. `values` is the changed pins of a
    /// metadata frame, plus pins newly seen as set (a first sight never
    /// downgrades; see `V2SessionRepository.applyMetadata`). Only rows whose
    /// stored value differs are rewritten, and a session with no row yet is
    /// left alone — its first save seeds the pin from the archive.
    func setPinned(_ values: [String: Bool]) throws {
        guard !values.isEmpty else { return }
        try pool.write { db in
            for (id, pinned) in values {
                try db.execute(sql: """
                    UPDATE session_meta SET pinned = ?
                    WHERE session_id = ? AND pinned != ?
                    """, arguments: [pinned, id, pinned])
            }
        }
    }

    /// Records that the user opened the session. Only ever moves forward,
    /// and never touches `last_access` or `content_written_at` (the LRU and
    /// the JSON-vs-database freshness check read those).
    func markOpened(sessionID: String, at timestamp: Double) throws {
        try pool.write { db in
            try db.execute(sql: """
                UPDATE session_meta SET last_opened = MAX(last_opened, ?) WHERE session_id = ?
                """, arguments: [timestamp, sessionID])
        }
    }

    /// The same fence `TimelineMeta.writeStamp` exposes, for a caller that
    /// only has the session id (cache eviction): the last successful content
    /// write, falling back to `last_access` for a row written before the
    /// stamp existed. Nil when the store holds no metadata for the session.
    func writeStamp(sessionID: String) throws -> Double? {
        try pool.read { db in
            try Double.fetchOne(db, sql: """
                SELECT CASE WHEN content_written_at > 0 THEN content_written_at
                            ELSE last_access END
                FROM session_meta WHERE session_id = ?
                """, arguments: [sessionID])
        }
    }

    /// Every session's write stamp, keyed by session id. Cache trimming needs
    /// all of them at once to tell a safety-net JSON (newer than its
    /// session's last write) from a stale leftover.
    func writeStamps() throws -> [String: Double] {
        try pool.read { db in
            var stamps: [String: Double] = [:]
            let rows = try Row.fetchAll(db, sql: """
                SELECT session_id,
                       CASE WHEN content_written_at > 0 THEN content_written_at
                            ELSE last_access END AS stamp
                FROM session_meta
                """)
            stamps.reserveCapacity(rows.count)
            for row in rows { stamps[row["session_id"]] = row["stamp"] }
            return stamps
        }
    }

    func lastOpened(sessionID: String) throws -> Double? {
        try pool.read { db in
            try Double.fetchOne(db, sql: """
                SELECT last_opened FROM session_meta WHERE session_id = ?
                """, arguments: [sessionID])
        }
    }

    /// Refreshes the LRU timestamp only: it never proves a write landed, so
    /// `content_written_at` stays put.
    func touch(sessionID: String, at timestamp: Double) throws {
        try pool.write { db in
            try db.execute(sql: """
                UPDATE session_meta SET last_access = ? WHERE session_id = ?
                """, arguments: [timestamp, sessionID])
        }
    }

    /// True when the store holds at least one row older than `beforeOrderSeq`.
    /// The window read only returns the newest rows; this is the cheap
    /// `EXISTS` query the paging path uses to know whether to read disk next.
    func hasOlderRows(sessionID: String, beforeOrderSeq: Int) throws -> Bool {
        try pool.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(
                    SELECT 1 FROM timeline_items
                    WHERE session_id = ? AND order_seq < ?
                )
                """, arguments: [sessionID, beforeOrderSeq]) ?? false
        }
    }

    func cacheUsage() throws -> LocalCacheUsage {
        try pool.read { db in
            let bytes = try Int64.fetchOne(db, sql: """
                SELECT COALESCE(SUM(cache_bytes), 0) FROM session_meta
                """) ?? 0
            let sessions = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM session_meta WHERE cache_bytes > 0
                """) ?? 0
            return LocalCacheUsage(bytes: bytes, sessions: sessions)
        }
    }

    /// `evict(toFit:protecting:)` with nothing protected by the caller.
    func trim(to limitBytes: Int64) throws -> [String] {
        try evict(toFit: limitBytes, protecting: [])
    }

    /// Evicts whole sessions, the one opened longest ago first (falling back
    /// to the last access for a session never marked opened), until the byte
    /// budget fits. There is no per-session row cap: a session is cached
    /// whole or not at all, so its oldest pages never silently vanish from
    /// disk while the window still says they exist.
    ///
    /// Never evicted: pinned sessions, the `protected` ids (open, streaming,
    /// dirty or loading sessions the caller knows about), and sessions whose
    /// saved state holds user work — a draft, draft attachments, a pending or
    /// a queued send — whose attachment previews eviction would strip.
    /// Eviction drops rows, SubAgent activity and previews; the metadata
    /// (drafts, queue, notification state) stays. Returns the evicted ids.
    func evict(toFit limitBytes: Int64, protecting protected: Set<String>) throws -> [String] {
        try pool.write { db in
            var total = try Int64.fetchOne(db, sql: """
                SELECT COALESCE(SUM(cache_bytes), 0) FROM session_meta
                """) ?? 0
            guard total > limitBytes else { return [] }
            // Ids and sizes only: the state blobs are read one at a time for
            // the sessions actually considered.
            let candidates = try Row.fetchAll(db, sql: """
                SELECT session_id, cache_bytes FROM session_meta
                WHERE pinned = 0 AND cache_bytes > 0
                ORDER BY CASE WHEN last_opened > 0 THEN last_opened ELSE last_access END ASC,
                         last_access ASC, session_id ASC
                """)
            var evicted: [String] = []
            for row in candidates {
                guard total > limitBytes else { break }
                let id: String = row["session_id"]
                let bytes: Int64 = row["cache_bytes"]
                guard !protected.contains(id) else { continue }
                let state = try Data.fetchOne(db, sql: """
                    SELECT state_blob FROM session_meta WHERE session_id = ?
                    """, arguments: [id])
                if let state, Self.holdsUserWork(state) { continue }
                try Self.stripCacheableState(db, sessionID: id)
                try db.execute(sql: "DELETE FROM timeline_items WHERE session_id = ?",
                               arguments: [id])
                // Keep the meta (drafts/queue) but flag that the window is no
                // longer complete, so an online open re-reads it (the bounded
                // snapshot) instead of presenting an empty timeline.
                try db.execute(sql: """
                    UPDATE session_meta SET cache_bytes = 0, has_older = 1
                    WHERE session_id = ?
                    """, arguments: [id])
                total -= bytes
                evicted.append(id)
            }
            return evicted
        }
    }

    /// The fields of a saved `V2SessionArchive` that carry user work. Every
    /// one is optional here so a blob that predates a field (or is not an
    /// archive at all) decodes as "no user work".
    private nonisolated struct UserWorkProbe: Decodable {
        let draft: String?
        let draftAttachments: [JSONValue]?
        let pending: [JSONValue]?
        let queued: [JSONValue]?
    }

    static func holdsUserWork(_ state: Data) -> Bool {
        guard let probe = try? JSONDecoder().decode(UserWorkProbe.self, from: state) else {
            return false
        }
        return !(probe.draft ?? "").isEmpty
            || !(probe.draftAttachments ?? []).isEmpty
            || !(probe.pending ?? []).isEmpty
            || !(probe.queued ?? []).isEmpty
    }

    /// Drops cached rows, activity and previews while keeping drafts, queued
    /// messages and notification state. Returns the cleared session IDs.
    func clearCache(keepingPinned: Bool) throws -> [String] {
        try pool.write { db in
            let sql = keepingPinned
                ? "SELECT session_id, state_blob FROM session_meta WHERE pinned = 0"
                : "SELECT session_id, state_blob FROM session_meta"
            let rows = try Row.fetchAll(db, sql: sql)
            var cleared: [String] = []
            for row in rows {
                let id: String = row["session_id"]
                try Self.stripCacheableState(db, sessionID: id)
                try db.execute(sql: """
                    UPDATE session_meta SET cache_bytes = 0, has_older = 1
                    WHERE session_id = ?
                    """, arguments: [id])
                try db.execute(sql: "DELETE FROM timeline_items WHERE session_id = ?",
                               arguments: [id])
                cleared.append(id)
            }
            return cleared
        }
    }

    /// Removes the cacheable halves of the state blob (SubAgent activity and
    /// attachment previews) while keeping drafts, queued messages and
    /// notification state.
    private static func stripCacheableState(_ db: Database, sessionID: String) throws {
        guard let state = try Data.fetchOne(db, sql: """
            SELECT state_blob FROM session_meta WHERE session_id = ?
            """, arguments: [sessionID]),
              var archive = try? JSONDecoder().decode(V2SessionArchive.self, from: state) else {
            return
        }
        archive.subAgentActivity = nil
        archive.previews = nil
        guard let stripped = try? JSONEncoder().encode(archive) else { return }
        try db.execute(sql: """
            UPDATE session_meta SET state_blob = ? WHERE session_id = ?
            """, arguments: [stripped, sessionID])
    }

    private static func updateCacheBytes(_ db: Database, sessionID: String) throws {
        let payload = try Int64.fetchOne(db, sql: """
            SELECT COALESCE(SUM(length(payload)), 0) FROM timeline_items
            WHERE session_id = ?
            """, arguments: [sessionID]) ?? 0
        var extra: Int64 = 0
        if let state = try Data.fetchOne(db, sql: """
            SELECT state_blob FROM session_meta WHERE session_id = ?
            """, arguments: [sessionID]),
           let archive = try? JSONDecoder().decode(V2SessionArchive.self, from: state) {
            if let activity = archive.subAgentActivity,
               let bytes = try? JSONEncoder().encode(activity) {
                extra += Int64(bytes.count)
            }
            if let previews = archive.previews,
               let bytes = try? JSONEncoder().encode(previews) {
                extra += Int64(bytes.count)
            }
        }
        try db.execute(sql: """
            UPDATE session_meta SET cache_bytes = ? WHERE session_id = ?
            """, arguments: [payload + extra, sessionID])
    }

    func rowCount(sessionID: String) throws -> Int {
        try pool.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM timeline_items WHERE session_id = ?
                """, arguments: [sessionID]) ?? 0
        }
    }

    func rowIDs(sessionID: String) throws -> [String] {
        try pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT item_id FROM timeline_items
                WHERE session_id = ? ORDER BY order_seq, item_id
                """, arguments: [sessionID])
        }
    }

    func removeSession(_ sessionID: String) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM timeline_items WHERE session_id = ?",
                           arguments: [sessionID])
            try db.execute(sql: "DELETE FROM session_meta WHERE session_id = ?",
                           arguments: [sessionID])
        }
    }

    func close() throws {
        try pool.close()
    }
}
