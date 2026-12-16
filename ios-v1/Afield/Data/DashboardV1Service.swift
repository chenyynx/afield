import AfieldClientCore
import AfieldData
import Foundation
import MeshCall

/// Full dashboard rows emitted by the v1 session/project store.
/// `authoritative*DeviceIDs` names the devices whose rows were actually
/// loaded; other devices must keep the repository's held rows instead of
/// being treated as deleted. For sessions that means an admitted read
/// (`freshSessions`) and nothing else: stale rows and unread slices are
/// published, but they never authorize dropping what the repository shows.
nonisolated struct DashboardV1Snapshot: Sendable, Equatable {
    let projects: [V2Project]
    let sessions: [V2SessionMeta]
    let authoritativeSessionDeviceIDs: Set<String>
    let authoritativeProjectDeviceIDs: Set<String>
}

/// v1 dashboard read/write bridge: direct device-tunnel sessions + projects,
/// Control-plane fallback for offline/encrypted devices, per-device live
/// `watch_sessions`/`Device/watch` streams, and project/session mutations.
actor DashboardV1Service {
    private struct DeviceWatch {
        var sessions: Task<Void, Never>?
        var projects: Task<Void, Never>?
    }

    private struct RefreshTarget: Sendable {
        let id: String
        let online: Bool
        let deviceOS: String?
    }

    private enum FetchOutcome: Sendable {
        case direct(sessions: [AAPSession], projects: [ProjectsListResponseProjectRecord])
        case control(status: String, value: SessionListPayload?)
        /// Carries a short reason so the diagnostics log says why a device
        /// produced no rows (tunnel error, control-plane error, no result).
        case failed(String)
    }

    private let runtime: V1SessionRuntime
    private let accountID: String
    private var cache = DashboardV1SessionCache()
    private var connectorsByID: [String: V2Connector] = [:]
    private var deviceOrder: [String] = []
    private var staleProjects: [String: [V2Project]] = [:]
    private var staleSessions: [String: [V2SessionMeta]] = [:]
    /// Rows the dashboard repository still shows, per connector, as last told
    /// by `seedCached` / `refresh` / `noteHeldRows`. The service's own stale
    /// rows and cache slice can be dropped by a device-list update or emptied
    /// by a burst of delete frames while the list on screen is untouched; the
    /// guard must still know the list is not empty (b11 log: an empty frame was
    /// admitted with `held == 0` and 218 rows were cleared).
    private var heldRowCounts: [String: Int] = [:]
    private var freshProjects: Set<String> = []
    private var freshSessions: Set<String> = []
    /// Confirms an authoritative read that maps to zero sessions before it may
    /// replace rows the user already sees (see `admitAuthoritativeSessions`).
    private var emptyReadGuard = DashboardEmptyReadGuard()
    /// The last full refresh's inputs, kept so an unconfirmed empty read can be
    /// re-read on its own a few seconds later.
    private struct RefreshInputs: Sendable {
        let connectors: [V2Connector]
        let cachedProjects: [V2Project]
        let cachedSessions: [V2SessionMeta]
    }
    private var lastRefreshInputs: RefreshInputs?
    /// Devices whose last empty read is still waiting for its confirmation.
    private var unconfirmedEmptyDevices: Set<String> = []
    private var revalidationTask: Task<Void, Never>?
    private var revalidationAttempts = 0
    /// Bumped by every schedule and by `stop()`, so a task that was cancelled
    /// and resumes late cannot clear the reference to a newer one.
    private var revalidationGeneration = 0
    /// Longer than the guard's confirmation interval, so the re-read can
    /// confirm; short enough that a transient empty heals while the user is
    /// still looking at the list.
    private static let revalidationDelay = Duration.seconds(6)
    /// A device that keeps failing its re-reads must not turn into a poll loop.
    private static let maximumRevalidations = 3
    private var watches: [String: DeviceWatch] = [:]
    private var continuation: AsyncStream<DashboardV1Snapshot>.Continuation?
    private var continuationID: UUID?
    private var lastEmitted: DashboardV1Snapshot?

    init(runtime: V1SessionRuntime, accountID: String) {
        self.runtime = runtime
        self.accountID = accountID
    }

    // MARK: - Reads

    /// One-shot refresh for every known device. Devices that are offline or
    /// whose tunnel read fails keep the cached rows passed by the repository,
    /// so a dashboard snapshot never wipes an unreachable device's list.
    func refresh(
        connectors: [V2Connector],
        cachedProjects: [V2Project],
        cachedSessions: [V2SessionMeta]
    ) async -> DashboardV1Snapshot {
        updateConnectorSnapshot(connectors)
        lastRefreshInputs = RefreshInputs(
            connectors: connectors,
            cachedProjects: cachedProjects,
            cachedSessions: cachedSessions
        )
        noteHeldRows(cachedSessions)
        unconfirmedEmptyDevices.removeAll()
        let validIDs = Set(deviceOrder)
        // An empty device list says nothing about the rows the user sees (the
        // directory can answer empty for a moment): keep every device's state.
        if !connectors.isEmpty {
            cache.retainDevices(validIDs)
            staleProjects = staleProjects.filter { validIDs.contains($0.key) }
            staleSessions = staleSessions.filter { validIDs.contains($0.key) }
        } else {
            ClientDiagnosticsLog.shared.record(
                kind: "dashboard.v1.devices_empty",
                detail: ["source": "refresh", "held": String(cachedSessions.count)],
                dedupe: false)
        }

        let cachedProjectsByDevice = Dictionary(grouping: cachedProjects, by: \.connectorId)
        let cachedSessionsByDevice = Dictionary(grouping: cachedSessions, by: \.connectorId)

        let targets = connectors.map {
            RefreshTarget(id: $0.id, online: $0.status == .online, deviceOS: $0.deviceOs)
        }
        let runtime = self.runtime
        let outcomes = await withTaskGroup(of: (String, FetchOutcome).self) { group in
            for target in targets {
                group.addTask {
                    (target.id, await Self.fetch(runtime: runtime, target: target))
                }
            }
            var result: [String: FetchOutcome] = [:]
            for await (id, outcome) in group { result[id] = outcome }
            return result
        }

        freshProjects = []
        freshSessions = []
        for connector in connectors {
            let id = connector.id
            let cachedP = cachedProjectsByDevice[id] ?? []
            let cachedS = cachedSessionsByDevice[id] ?? []
            let hasCached = !cachedP.isEmpty || !cachedS.isEmpty
            if hasCached {
                staleProjects[id] = cachedP
                // An empty cached list must not turn into an empty stale array:
                // rows seeded earlier stay until a read replaces them.
                if !cachedS.isEmpty { staleSessions[id] = cachedS }
            } else {
                staleProjects.removeValue(forKey: id)
                staleSessions.removeValue(forKey: id)
            }
            guard let outcome = outcomes[id] else { continue }
            Self.recordFetchOutcome(outcome, deviceID: id, online: connector.status == .online)
            switch outcome {
            case let .direct(sessions, projects):
                _ = cache.applyDirect(deviceID: id, sessions: sessions, projects: projects)
                staleProjects.removeValue(forKey: id)
                freshProjects.insert(id)
                if !admitAuthoritativeSessions(deviceID: id, heldRows: cachedS, source: "direct") {
                    unconfirmedEmptyDevices.insert(id)
                }
            case let .control(status, value):
                switch status {
                case "ok":
                    _ = cache.applyControl(deviceID: id, status: status, value: value)
                    staleProjects.removeValue(forKey: id)
                    freshProjects.insert(id)
                    if !admitAuthoritativeSessions(deviceID: id, heldRows: cachedS, source: "control") {
                        unconfirmedEmptyDevices.insert(id)
                    }
                case "offline", "timeout":
                    _ = cache.applyControl(
                        deviceID: id,
                        status: status,
                        value: hasCached ? nil : value
                    )
                    if !hasCached, value != nil {
                        freshProjects.insert(id)
                        if !admitAuthoritativeSessions(deviceID: id, heldRows: cachedS, source: "control-digest") {
                            unconfirmedEmptyDevices.insert(id)
                        }
                    }
                default:
                    _ = cache.applyControl(deviceID: id, status: status, value: nil)
                }
            case .failed(_):
                break
            }
        }
        let snapshot = currentSnapshot()
        scheduleRevalidationIfNeeded()
        return snapshot
    }

    /// An empty read that is not authoritative yet is a question, not an
    /// answer: re-read those devices once the guard's interval has passed, so
    /// a transient empty heals by itself and a real empty is confirmed without
    /// the user pulling to refresh. Only while a consumer is attached; a
    /// backgrounded app has no reason to poll.
    private func scheduleRevalidationIfNeeded() {
        if unconfirmedEmptyDevices.isEmpty {
            revalidationAttempts = 0
            return
        }
        guard revalidationTask == nil, continuation != nil else { return }
        guard revalidationAttempts < Self.maximumRevalidations else { return }
        revalidationAttempts += 1
        revalidationGeneration += 1
        let generation = revalidationGeneration
        revalidationTask = Task { [weak self] in
            try? await Task.sleep(for: Self.revalidationDelay)
            await self?.revalidate(generation: generation)
        }
    }

    private func revalidate(generation: Int) async {
        guard generation == revalidationGeneration, !Task.isCancelled else { return }
        revalidationTask = nil
        guard let inputs = lastRefreshInputs else { return }
        ClientDiagnosticsLog.shared.record(
            kind: "dashboard.v1.revalidate",
            detail: [
                "devices": unconfirmedEmptyDevices.sorted().joined(separator: ","),
                "attempt": String(revalidationAttempts),
            ],
            dedupe: false)
        _ = await refresh(
            connectors: inputs.connectors,
            cachedProjects: inputs.cachedProjects,
            cachedSessions: inputs.cachedSessions
        )
        emitSnapshot()
    }

    private static func fetch(runtime: V1SessionRuntime, target: RefreshTarget) async -> FetchOutcome {
        if target.online {
            do {
                let sessionsClient = try await runtime.pool.aapSessions(for: target.id)
                let deviceClient = try await runtime.pool.deviceClient(for: target.id)
                async let sessionsTask = sessionsClient.getSessions()
                async let projectsTask = deviceClient.listProjects(includeArchived: true)
                let sessions = try await sessionsTask
                let projects = try await projectsTask
                return .direct(sessions: sessions.sessions, projects: projects.projects)
            } catch is CancellationError {
                return .failed("direct:cancelled")
            } catch {
                // Fall through to the Control-plane digest/placeholder, but
                // keep the reason: a silent empty list is what this log is for.
                ClientDiagnosticsLog.shared.record(
                    kind: "dashboard.v1.fetch_error",
                    detail: [
                        "device": target.id,
                        "stage": "direct",
                        "reason": Self.shortReason(error),
                    ],
                    dedupe: false)
            }
            if Task.isCancelled { return .failed("direct:cancelled") }
        }
        do {
            let results = try await runtime.control.listSessionsOnce(
                deviceIDs: [target.id],
                limitPerDevice: nil
            )
            if let result = results.first(where: { $0.deviceID == target.id }) {
                return .control(status: result.status, value: result.value)
            }
            return .failed("control:no-result")
        } catch is CancellationError {
            return .failed("control:cancelled")
        } catch {
            ClientDiagnosticsLog.shared.record(
                kind: "dashboard.v1.fetch_error",
                detail: [
                    "device": target.id,
                    "stage": "control",
                    "reason": Self.shortReason(error),
                ],
                dedupe: false)
            return .failed("control:" + Self.shortReason(error))
        }
    }

    private static func shortReason(_ error: any Error) -> String {
        String(describing: error).replacingOccurrences(of: "\n", with: " ").prefix(160).description
    }

    /// One diagnostics line per device read: which path answered and how many
    /// rows it carried. An empty list on screen is traced to this line.
    private static func recordFetchOutcome(_ outcome: FetchOutcome, deviceID: String, online: Bool) {
        var detail: [String: String] = ["device": deviceID, "online": online ? "1" : "0"]
        switch outcome {
        case let .direct(sessions, projects):
            detail["path"] = "direct"
            detail["sessions"] = String(sessions.count)
            detail["projects"] = String(projects.count)
        case let .control(status, value):
            detail["path"] = "control"
            detail["status"] = status
            detail["sessions"] = String(value?.sessions?.count ?? -1)
        case let .failed(reason):
            detail["path"] = "failed"
            detail["reason"] = reason
        }
        ClientDiagnosticsLog.shared.record(kind: "dashboard.v1.fetch", detail: detail, dedupe: false)
    }

    /// Decides whether an authoritative session read may replace the rows the
    /// user already sees, and returns whether it may. A read that maps to zero
    /// sessions while rows are held is only trusted once a later read confirms
    /// it: a transient empty read (failed tunnel, empty fallback payload, empty
    /// watch frame) must not wipe the list (device log:
    /// `dashboard.sessions.cleared held=218`). The caller re-reads an
    /// unconfirmed device (`scheduleRevalidationIfNeeded`).
    @discardableResult
    private func admitAuthoritativeSessions(
        deviceID: String,
        heldRows: [V2SessionMeta],
        source: String
    ) -> Bool {
        guard let connector = connectorsByID[deviceID] else { return true }
        let mapped = cache.mapped(
            deviceID: deviceID,
            connectorStatus: connector.status,
            accountID: accountID,
            deviceOS: connector.deviceOs
        ).sessions.count
        // The caller may pass no rows for a device the repository still shows
        // (a refresh that started before the list was restored): the guard
        // reads the repository's own count as a floor.
        let heldCount = max(heldRows.count, heldRowCounts[deviceID] ?? 0)
        if emptyReadGuard.admits(deviceID: deviceID, mappedCount: mapped, heldCount: heldCount) {
            staleSessions.removeValue(forKey: deviceID)
            freshSessions.insert(deviceID)
            return true
        }
        ClientDiagnosticsLog.shared.record(
            kind: "dashboard.v1.empty_read",
            detail: [
                "device": deviceID,
                "source": source,
                "held": String(heldCount),
            ],
            dedupe: false)
        // Unconfirmed empty read: keep the rows the user already sees. The
        // cache already holds the empty slice, so the stale rows are what the
        // next snapshot must publish.
        if !heldRows.isEmpty { staleSessions[deviceID] = heldRows }
        freshSessions.remove(deviceID)
        return false
    }

    /// One consumer stream of full snapshots. Re-attaching yields the current
    /// merged snapshot immediately so foregrounding catches up without waiting
    /// for the next change; detaching suspends the per-device watch loops.
    func updates() -> AsyncStream<DashboardV1Snapshot> {
        continuation?.finish()
        let id = UUID()
        var captured: AsyncStream<DashboardV1Snapshot>.Continuation!
        let stream = AsyncStream<DashboardV1Snapshot>(bufferingPolicy: .bufferingNewest(1)) { cont in
            captured = cont
        }
        continuation = captured
        continuationID = id
        captured.onTermination = { [weak self] _ in
            Task { await self?.detachContinuation(id) }
        }
        startWatchersIfAttached()
        if !deviceOrder.isEmpty {
            let snapshot = currentSnapshot()
            if !snapshot.authoritativeSessionDeviceIDs.isEmpty
                || !snapshot.authoritativeProjectDeviceIDs.isEmpty
            {
                lastEmitted = snapshot
                captured.yield(snapshot)
            }
        }
        return stream
    }

    private func detachContinuation(_ id: UUID) {
        guard continuationID == id else { return }
        continuation = nil
        continuationID = nil
        stopAllWatchers()
    }

    /// Seeds the offline fallback rows from the local dashboard cache so a
    /// live watch snapshot that lands before the first full refresh cannot
    /// drop a cached device that has not been reached yet.
    func seedCached(projects: [V2Project], sessions: [V2SessionMeta]) {
        for (id, values) in Dictionary(grouping: projects, by: \.connectorId) {
            staleProjects[id] = values
        }
        for (id, values) in Dictionary(grouping: sessions, by: \.connectorId) {
            staleSessions[id] = values
        }
        noteHeldRows(sessions)
    }

    /// What the dashboard list on screen holds, per connector. The repository
    /// reports it after every applied snapshot so the empty-read guard knows a
    /// list exists even when this service's own copy is gone.
    func noteHeldRows(_ sessions: [V2SessionMeta]) {
        heldRowCounts = Dictionary(grouping: sessions, by: \.connectorId).mapValues(\.count)
    }

    /// A device left the account: drop everything this service kept for it.
    func forgetDevices(_ ids: Set<String>) {
        for id in ids {
            staleProjects.removeValue(forKey: id)
            staleSessions.removeValue(forKey: id)
            heldRowCounts.removeValue(forKey: id)
            freshProjects.remove(id)
            freshSessions.remove(id)
            emptyReadGuard.forget(deviceID: id)
            unconfirmedEmptyDevices.remove(id)
            stopWatchers(for: id)
        }
        cache.retainDevices(Set(deviceOrder).subtracting(ids))
    }

    func setDevices(_ connectors: [V2Connector]) {
        // An empty list is a directory state, not a statement about the rows on
        // screen: explicit removals arrive through `forgetDevices`. Wiping here
        // made the next empty frame authoritative with nothing held.
        guard !connectors.isEmpty else {
            ClientDiagnosticsLog.shared.record(
                kind: "dashboard.v1.devices_empty",
                detail: ["source": "setDevices"],
                dedupe: false)
            return
        }
        updateConnectorSnapshot(connectors)
        let validIDs = Set(deviceOrder)
        cache.retainDevices(validIDs)
        emptyReadGuard.retain(devices: validIDs)
        staleProjects = staleProjects.filter { validIDs.contains($0.key) }
        staleSessions = staleSessions.filter { validIDs.contains($0.key) }
        let offlineIDs = Set(connectors.filter { $0.status != .online }.map(\.id))
        freshProjects.subtract(offlineIDs)
        freshSessions.subtract(offlineIDs)
        for id in Array(watches.keys) {
            let online = validIDs.contains(id) && connectorsByID[id]?.status == .online
            if !online { stopWatchers(for: id) }
        }
        startWatchersIfAttached()
    }

    func stop() {
        continuation?.finish()
        continuation = nil
        continuationID = nil
        stopAllWatchers()
        lastEmitted = nil
        emptyReadGuard.reset()
        revalidationGeneration += 1
        revalidationTask?.cancel()
        revalidationTask = nil
        revalidationAttempts = 0
        unconfirmedEmptyDevices.removeAll()
        lastRefreshInputs = nil
        heldRowCounts.removeAll()
    }

    // MARK: - Live streams

    private func updateConnectorSnapshot(_ connectors: [V2Connector]) {
        connectorsByID = Dictionary(uniqueKeysWithValues: connectors.map { ($0.id, $0) })
        deviceOrder = connectors.map(\.id)
    }

    private func startWatchersIfAttached() {
        guard continuation != nil else { return }
        for id in deviceOrder where connectorsByID[id]?.status == .online {
            startWatchers(for: id)
        }
    }

    private func startWatchers(for deviceID: String) {
        guard watches[deviceID] == nil else { return }
        let runtime = self.runtime
        let sessionsTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                let started = ContinuousClock.now
                do {
                    let client = try await runtime.pool.aapSessions(for: deviceID)
                    let stream = try await Self.sessionEvents(client)
                    for try await event in stream {
                        guard !Task.isCancelled else { break }
                        await self?.receiveSessionEvent(deviceID: deviceID, event: event)
                    }
                } catch is CancellationError {
                    break
                } catch {
                    if Task.isCancelled { break }
                }
                if Task.isCancelled { break }
                if ContinuousClock.now - started >= .seconds(5) { attempt = 0 }
                let delay = Self.retryDelay(attempt)
                attempt += 1
                do { try await Task.sleep(for: delay) } catch { break }
            }
        }
        let projectsTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                let started = ContinuousClock.now
                do {
                    let client = try await runtime.pool.deviceClient(for: deviceID)
                    let stream = try await Self.deviceEvents(client)
                    for try await event in stream {
                        guard !Task.isCancelled else { break }
                        await self?.receiveDeviceEvent(deviceID: deviceID, event: event)
                    }
                } catch is CancellationError {
                    break
                } catch {
                    if Task.isCancelled { break }
                }
                if Task.isCancelled { break }
                if ContinuousClock.now - started >= .seconds(5) { attempt = 0 }
                let delay = Self.retryDelay(attempt)
                attempt += 1
                do { try await Task.sleep(for: delay) } catch { break }
            }
        }
        watches[deviceID] = DeviceWatch(sessions: sessionsTask, projects: projectsTask)
    }

    private func stopWatchers(for deviceID: String) {
        guard let watch = watches.removeValue(forKey: deviceID) else { return }
        watch.sessions?.cancel()
        watch.projects?.cancel()
    }

    private func stopAllWatchers() {
        for id in Array(watches.keys) { stopWatchers(for: id) }
    }

    private func receiveSessionEvent(deviceID: String, event: AAPSessionsWatchEvent) {
        if event.type == "sessions_snapshot" {
            let incoming = event.sessions ?? []
            let held = max(
                staleSessions[deviceID]?.count ?? 0,
                cache.slice(for: deviceID)?.sessions.count ?? 0,
                heldRowCounts[deviceID] ?? 0
            )
            let admitted = incoming.isEmpty
                ? emptyReadGuard.admits(deviceID: deviceID, mappedCount: 0, heldCount: held)
                : true
            ClientDiagnosticsLog.shared.record(
                kind: "dashboard.v1.watch",
                detail: [
                    "device": deviceID,
                    "type": event.type,
                    "sessions": String(incoming.count),
                    "held": String(held),
                    "admitted": admitted ? "1" : "0",
                ],
                dedupe: false)
            if incoming.isEmpty {
                if !admitted {
                    ClientDiagnosticsLog.shared.record(
                        kind: "dashboard.v1.empty_read",
                        detail: [
                            "device": deviceID,
                            "source": "watch",
                            "held": String(held),
                        ],
                        dedupe: false)
                    // A transient empty watch frame must not wipe the list.
                    unconfirmedEmptyDevices.insert(deviceID)
                    scheduleRevalidationIfNeeded()
                    return
                }
                unconfirmedEmptyDevices.remove(deviceID)
            } else {
                _ = emptyReadGuard.admits(deviceID: deviceID, mappedCount: incoming.count, heldCount: 0)
                unconfirmedEmptyDevices.remove(deviceID)
            }
        }
        let hadStale = staleSessions[deviceID] != nil
        if event.type == "sessions_snapshot" {
            staleSessions.removeValue(forKey: deviceID)
            freshSessions.insert(deviceID)
        }
        let changed = cache.applyWatchEvent(deviceID: deviceID, event: event)
        if event.type == "session_deleted", cache.slice(for: deviceID)?.sessions.isEmpty == true {
            // The last row of the device just left through delete frames.
            ClientDiagnosticsLog.shared.record(
                kind: "dashboard.v1.watch",
                detail: ["device": deviceID, "type": "session_deleted", "slice": "0"],
                dedupe: false)
        }
        if changed || hadStale { emitSnapshot() }
    }

    private func receiveDeviceEvent(deviceID: String, event: DeviceWatchEvent) {
        guard event.type == "snapshot" || event.type == "projects_updated",
              let projects = event.projects else { return }
        let hadStale = staleProjects[deviceID] != nil
        staleProjects.removeValue(forKey: deviceID)
        freshProjects.insert(deviceID)
        let changed = cache.applyProjects(deviceID: deviceID, projects: projects)
        if changed || hadStale { emitSnapshot() }
    }

    private static func retryDelay(_ attempt: Int) -> Duration {
        let base = 1 << min(attempt, 4)
        return .seconds(min(base, 15))
    }

    private static func sessionEvents(
        _ client: AAPSessionsClient
    ) async throws -> AsyncThrowingStream<AAPSessionsWatchEvent, any Error> {
        let stream = try await client.watchSessions(summaryOnly: true)
        return AsyncThrowingStream<AAPSessionsWatchEvent, any Error> { continuation in
            let task = Task {
                do {
                    for try await event in stream {
                        try Task.checkCancellation()
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    if Task.isCancelled { continuation.finish() }
                    else { continuation.finish(throwing: error) }
                }
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
                Task { await stream.cancel() }
            }
        }
    }

    private static func deviceEvents(
        _ client: DeviceClient
    ) async throws -> AsyncThrowingStream<DeviceWatchEvent, any Error> {
        let stream = try await client.watch()
        return AsyncThrowingStream<DeviceWatchEvent, any Error> { continuation in
            let task = Task {
                do {
                    for try await event in stream {
                        try Task.checkCancellation()
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    if Task.isCancelled { continuation.finish() }
                    else { continuation.finish(throwing: error) }
                }
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
                Task { await stream.cancel() }
            }
        }
    }

    // MARK: - Snapshot

    private func currentSnapshot() -> DashboardV1Snapshot {
        var projects: [V2Project] = []
        var sessions: [V2SessionMeta] = []
        var authoritativeSessions: Set<String> = []
        var authoritativeProjects: Set<String> = []
        for id in deviceOrder {
            guard let connector = connectorsByID[id] else { continue }
            let mapped = cache.mapped(
                deviceID: id,
                connectorStatus: connector.status,
                accountID: accountID,
                deviceOS: connector.deviceOs
            )
            let hasProjectAuthority = freshProjects.contains(id) || staleProjects[id] != nil
            if hasProjectAuthority { authoritativeProjects.insert(id) }
            if freshProjects.contains(id) {
                projects.append(contentsOf: mapped.projects)
            } else if let stale = staleProjects[id] {
                projects.append(contentsOf: stale)
            } else {
                projects.append(contentsOf: mapped.projects)
            }
            // Authority to drop the rows the repository shows belongs to an
            // admitted read and to nothing else. Stale rows, an emptied slice
            // or a slice this service never read are all states it can publish
            // from, but none of them may replace the list on screen: b14
            // cleared 218 rows from a snapshot that claimed authority with
            // zero sessions before any read had answered.
            let hasSessionAuthority = freshSessions.contains(id)
            if hasSessionAuthority { authoritativeSessions.insert(id) }
            let before = sessions.count
            if freshSessions.contains(id) {
                sessions.append(contentsOf: mapped.sessions)
            } else if let stale = staleSessions[id] {
                sessions.append(contentsOf: stale.map {
                    $0.connectorStatus == connector.status
                        ? $0
                        : $0.v1Patched(connectorStatus: connector.status)
                })
            } else {
                sessions.append(contentsOf: mapped.sessions)
            }
            if sessions.count == before,
               staleSessions[id] != nil || cache.hasSlice(deviceID: id) {
                // This device has state and publishes no row: say what it has.
                ClientDiagnosticsLog.shared.record(
                    kind: "dashboard.v1.empty_publish",
                    detail: [
                        "device": id,
                        "fresh": freshSessions.contains(id) ? "1" : "0",
                        "stale": String(staleSessions[id]?.count ?? -1),
                        "slice": String(cache.slice(for: id)?.sessions.count ?? -1),
                        "mapped": String(mapped.sessions.count),
                    ],
                    dedupe: false)
            }
        }
        return DashboardV1Snapshot(
            projects: projects,
            sessions: sessions,
            authoritativeSessionDeviceIDs: authoritativeSessions,
            authoritativeProjectDeviceIDs: authoritativeProjects
        )
    }

    private func emitSnapshot() {
        guard let continuation else { return }
        let snapshot = currentSnapshot()
        // No device has loaded data yet: an empty snapshot here would wipe
        // the rows restored from the dashboard cache. Wait for a watch frame
        // or refresh result to make at least one device authoritative.
        if snapshot.authoritativeSessionDeviceIDs.isEmpty
            && snapshot.authoritativeProjectDeviceIDs.isEmpty
        {
            return
        }
        if snapshot == lastEmitted { return }
        lastEmitted = snapshot
        continuation.yield(snapshot)
    }

    // MARK: - Writes

    func setSessionPinned(
        sessionID: String,
        connectorID: String,
        pinned: Bool
    ) async throws -> WorkbenchSessionMeta {
        do {
            let client = try await runtime.pool.deviceClient(for: connectorID)
            return try await client.setSessionPinned(sessionID: sessionID, pinned: pinned)
        } catch {
            throw Self.map(error)
        }
    }

    func setSessionArchived(
        sessionID: String,
        connectorID: String,
        archived: Bool
    ) async throws -> WorkbenchSessionMeta {
        do {
            let client = try await runtime.pool.deviceClient(for: connectorID)
            return try await client.setSessionArchived(
                sessionID: sessionID,
                archived: archived,
                alsoAgent: false
            )
        } catch {
            throw Self.map(error)
        }
    }

    func markSessionRead(
        sessionID: String,
        connectorID: String,
        unread: Bool? = false
    ) async throws -> WorkbenchSessionMeta {
        do {
            let client = try await runtime.pool.deviceClient(for: connectorID)
            return try await client.markSessionRead(sessionID: sessionID, unread: unread)
        } catch {
            throw Self.map(error)
        }
    }

    func listProjectRecords(connectorID: String) async throws -> [ProjectsListResponseProjectRecord] {
        do {
            let client = try await runtime.pool.deviceClient(for: connectorID)
            return try await client.listProjects(includeArchived: true).projects
        } catch {
            throw Self.map(error)
        }
    }

    /// Resolves (ensuring when absent) the persistent project for a session
    /// workspace path without going through the legacy project API.
    func resolveProject(
        connectorID: String,
        path: String,
        deviceOS: String?,
        sessions: [V2SessionMeta]
    ) async throws -> V2Project {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ProjectWorkspacePath.key(trimmed, deviceOS: deviceOS) != nil else {
            throw V2BusinessError.workspaceFilesUnavailable(message: String(localized: "请输入设备上的完整绝对路径。"))
        }
        let records = try await listProjectRecords(connectorID: connectorID)
        let mapper = AapDashboardMapper()
        let folded = SidebarTree.projectCwdOf(trimmed)
        let keys = [trimmed, folded].compactMap { ProjectWorkspacePath.key($0, deviceOS: deviceOS) }
        if let existing = records.first(where: { record in
            guard !record.archived, !record.cwd.isEmpty,
                  let recordKey = ProjectWorkspacePath.key(record.cwd, deviceOS: deviceOS) else { return false }
            return keys.contains(recordKey)
        }) {
            return mapper.mapProject(
                existing,
                connectorID: connectorID,
                accountID: accountID,
                sessions: sessions
            )
        }
        let mappedActive = records.filter { !$0.archived }.map {
            mapper.mapProject($0, connectorID: connectorID, accountID: accountID, sessions: [])
        }
        let name = ProjectWorkspacePath.availableName(
            ProjectWorkspacePath.name(trimmed),
            projects: mappedActive
        )
        let created = try await ensureProject(connectorID: connectorID, cwd: trimmed, name: name)
        return mapper.mapProject(
            created,
            connectorID: connectorID,
            accountID: accountID,
            sessions: sessions
        )
    }

    func ensureProject(
        connectorID: String,
        cwd: String,
        name: String?
    ) async throws -> ProjectRecord {
        do {
            let client = try await runtime.pool.deviceClient(for: connectorID)
            return try await client.ensureProject(cwd: cwd, name: name)
        } catch {
            throw Self.map(error)
        }
    }

    func updateProject(
        connectorID: String,
        id: String,
        name: String?,
        pinned: Bool?,
        archived: Bool?
    ) async throws -> ProjectRecord {
        do {
            let client = try await runtime.pool.deviceClient(for: connectorID)
            return try await client.updateProject(
                id: id,
                name: name,
                pinned: pinned,
                archived: archived
            )
        } catch {
            throw Self.map(error)
        }
    }

    func deleteProject(connectorID: String, id: String) async throws -> Bool {
        do {
            let client = try await runtime.pool.deviceClient(for: connectorID)
            return try await client.deleteProject(id: id).deleted
        } catch {
            throw Self.map(error)
        }
    }

    private static func map(_ error: Error) -> Error {
        if error is CancellationError { return error }
        let message = ControlDeviceError(error).message
        if !message.isEmpty {
            return V2ClientFailure(kind: .rejected, message: message)
        }
        return V2ClientFailure(error)
    }
}
