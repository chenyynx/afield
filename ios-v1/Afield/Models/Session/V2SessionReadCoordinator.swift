import Foundation

/// Account-scoped read progress against the v1 boolean `afield/unread` flag.
/// The connector also clears unread when its session `watch` subscriber opens;
/// this coordinator marks the visible session read explicitly (so list taps
/// clear immediately) and keeps the optimistic read projection until the
/// device publishes `unread == false` or a new unread turn arrives.
@MainActor
final class V2SessionReadCoordinator {
    var onChange: ((V2SessionID) -> Void)?
    private let send: (V2SessionID) async throws -> Void
    private let sleep: (Duration) async throws -> Void
    private var records: [V2SessionID: Record] = [:]
    private var visibleSessionID: V2SessionID?
    private var isActive = true
    private var isOnline = true
    private var isValid = true

    init(send: @escaping (V2SessionID) async throws -> Void,
         sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.send = send
        self.sleep = sleep
    }

    /// Only authoritative metadata enters here.
    func ingest(_ session: V2SessionMeta) -> V2SessionMeta {
        guard isValid else { return session }
        let record = records[session.id] ?? Record(latestMeta: session)
        records[session.id] = record
        record.latestMeta = session
        if !session.unread {
            record.pendingRead = false
            record.acknowledged = false
            record.requiresNewTrigger = false
        } else if record.acknowledged {
            // A fresh unread arrived after our mark-read was acknowledged:
            // start a new read cycle instead of hiding the new turn.
            record.acknowledged = false
            record.pendingRead = false
        }
        if visibleSessionID == session.id { synchronizeVisible(notify: false) }
        return project(session)
    }

    /// Applies the optimistic read projection to a row published from storage.
    func project(_ session: V2SessionMeta) -> V2SessionMeta {
        guard isValid, let record = records[session.id], record.pendingRead else { return session }
        return session.v1Patched(unread: false)
    }

    /// The latest authoritative row projected with the local optimistic read
    /// state (used by AppState when the coordinator state changes).
    func projectedMeta(for id: V2SessionID) -> V2SessionMeta? {
        guard isValid, let record = records[id] else { return nil }
        return record.pendingRead
            ? record.latestMeta.v1Patched(unread: false)
            : record.latestMeta
    }

    func setVisibleSession(_ id: V2SessionID?) {
        visibleSessionID = id
        if let id { records[id]?.requiresNewTrigger = false }
        synchronizeVisible()
    }

    func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        if !active { records.values.forEach(stop) }
        else { synchronizeVisible() }
    }

    func updateConnectivity(_ network: V2NetworkStatus) {
        let online = network.availability != .offline
        guard isOnline != online else { return }
        isOnline = online
        if !online { records.values.forEach(stop) }
        else { synchronizeVisible() }
    }

    func invalidate() {
        isValid = false
        records.values.forEach(stop)
        records.removeAll()
        visibleSessionID = nil
        onChange = nil
    }

    private func synchronizeVisible(notify: Bool = true) {
        guard isValid, isActive, isOnline,
              let id = visibleSessionID,
              let record = records[id] else { return }
        guard record.latestMeta.unread, !record.pendingRead, !record.acknowledged,
              record.task == nil, !record.requiresNewTrigger else { return }
        record.pendingRead = true
        if notify { onChange?(id) }
        let generation = record.generation
        record.task = Task { [weak self] in
            await self?.synchronize(record, generation: generation)
        }
    }

    private func synchronize(_ record: Record, generation: UUID) async {
        defer { if record.generation == generation { record.task = nil } }
        var attempt = 0
        var firstRequest = true
        while isCurrent(record, generation: generation), isValid, isActive, isOnline,
              (firstRequest || visibleSessionID == record.id),
              record.latestMeta.unread, !record.acknowledged {
            firstRequest = false
            do {
                try await send(record.id)
                guard isCurrent(record, generation: generation) else { return }
                record.acknowledged = true
                record.pendingRead = true
                return
            } catch {
                guard isCurrent(record, generation: generation) else { return }
                guard V2ClientFailure(error).permitsAutomaticReconnect else {
                    record.pendingRead = false
                    record.requiresNewTrigger = true
                    onChange?(record.id)
                    return
                }
                guard isActive, isOnline, visibleSessionID == record.id else { return }
                do { try await sleep(.seconds(min(1 << min(attempt, 4), 15))) }
                catch { return }
                attempt += 1
            }
        }
    }

    private func isCurrent(_ record: Record, generation: UUID) -> Bool {
        isValid && !Task.isCancelled && records[record.id] === record && record.generation == generation
    }

    private func stop(_ record: Record) {
        record.generation = UUID()
        record.task?.cancel()
        record.task = nil
    }

    private final class Record {
        let id: V2SessionID
        var latestMeta: V2SessionMeta
        var pendingRead = false
        var acknowledged = false
        var requiresNewTrigger = false
        var generation = UUID()
        var task: Task<Void, Never>?

        init(latestMeta: V2SessionMeta) {
            self.id = latestMeta.id
            self.latestMeta = latestMeta
        }
    }
}
