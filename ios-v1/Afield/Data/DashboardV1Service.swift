import AfieldClientCore
import AfieldData
import Foundation
import MeshCall

/// One projected dashboard state: the connectors with their projected
/// presence, the visible projects and the merged sessions in the v3 global
/// order. Nothing here is "authority" — the repository replaces its lists with
/// this projection, which is derived from the per-device `SessionMerger`
/// slices exactly the way web-v3 renders `getMergedSessions(mergeState)`.
nonisolated struct DashboardV1Snapshot: Sendable, Equatable {
    let connectors: [V2Connector]
    let projects: [V2Project]
    let sessions: [V2SessionMeta]
}

/// v1 dashboard store following the upstream v3 model: one `SessionMerger`
/// merge state with a slice per device, fed by Control-plane fanout results
/// (`list_sessions` stream, `list_sessions_once` fallback) for normal devices,
/// direct device-tunnel reads for activated encrypted devices, and per-device
/// `watch_sessions` / `Device.watch` streams. The frozen v2 views are a pure
/// projection of that state.
actor DashboardV1Service {
    private struct DeviceWatch {
        var sessions: Task<Void, Never>?
        var projects: Task<Void, Never>?
    }

    private enum TunnelOutcome: Sendable {
        case direct(sessions: [AAPSession], projects: [ProjectsListResponseProjectRecord])
        case failed(String)
    }

    private let runtime: V1SessionRuntime
    private let accountID: String
    private var cache = DashboardV1SessionCache()
    private var connectorsByID: [String: V2Connector] = [:]
    private var deviceOrder: [String] = []
    /// Restored project rows per device, standing in until the device's
    /// persistent records are read (watch snapshot or `list_projects`).
    private var seededProjects: [String: [V2Project]] = [:]
    private var watches: [String: DeviceWatch] = [:]
    private var continuation: AsyncStream<DashboardV1Snapshot>.Continuation?
    private var continuationID: UUID?
    private var lastEmitted: DashboardV1Snapshot?

    init(runtime: V1SessionRuntime, accountID: String) {
        self.runtime = runtime
        self.accountID = accountID
    }

    // MARK: - Reads

    /// Refreshes every known device. Normal devices get one Control-plane
    /// fanout stream (`list_sessions`; `list_sessions_once` when the stream
    /// fails); activated encrypted devices are read directly over their
    /// tunnel. Each result is applied as its own `SessionMergeEvent`
    /// (Rule 1 `ok` replaces that device's slice, Rule 3 non-ok keeps it
    /// stale), so one unreachable device can never empty another's list.
    func refresh(
        connectors: [V2Connector],
        cachedProjects: [V2Project],
        cachedSessions: [V2SessionMeta]
    ) async -> DashboardV1Snapshot {
        seedCached(projects: cachedProjects, sessions: cachedSessions)
        guard !connectors.isEmpty else {
            // An empty device list is a directory state, not a statement about
            // the rows on screen: keep the current merge state (explicit
            // removals arrive through `forgetDevices`).
            ClientDiagnosticsLog.shared.record(
                kind: "dashboard.v1.devices_empty",
                detail: ["source": "refresh", "held": String(cachedSessions.count)],
                dedupe: false)
            return currentSnapshot()
        }
        updateConnectorSnapshot(connectors)
        let validIDs = Set(deviceOrder)
        cache.retainDevices(validIDs)
        seededProjects = seededProjects.filter { validIDs.contains($0.key) }

        let runtime = self.runtime
        let normalIDs = connectors.filter { !$0.isEncrypted }.map(\.id)
        let encryptedOnlineIDs = connectors.filter { $0.isEncrypted && $0.status == .online }.map(\.id)
        let projectIDs = connectors.filter { !$0.isEncrypted && $0.status == .online }.map(\.id)

        async let controlResults = Self.fetchControl(runtime: runtime, deviceIDs: normalIDs)
        async let tunnelOutcomes = Self.fetchTunnel(runtime: runtime, deviceIDs: encryptedOnlineIDs)
        async let projectResults = Self.fetchProjects(runtime: runtime, deviceIDs: projectIDs)
        let results = await controlResults
        let outcomes = await tunnelOutcomes
        let projects = await projectResults

        for result in results {
            let id = result.deviceID
            guard connectorsByID[id] != nil else { continue }
            Self.recordFetch(
                path: "control",
                deviceID: id,
                online: connectorsByID[id]?.status == .online,
                status: result.status,
                sessions: result.value?.sessions?.count ?? -1
            )
            _ = cache.applyControl(deviceID: id, status: result.status, value: result.value)
        }
        for id in encryptedOnlineIDs {
            guard let outcome = outcomes[id] else { continue }
            switch outcome {
            case let .direct(sessions, records):
                Self.recordFetch(
                    path: "direct",
                    deviceID: id,
                    online: true,
                    status: "ok",
                    sessions: sessions.count
                )
                _ = cache.applyDirect(deviceID: id, sessions: sessions, projects: records)
            case let .failed(reason):
                Self.recordFetch(
                    path: "failed",
                    deviceID: id,
                    online: true,
                    status: reason,
                    sessions: -1
                )
                // Rule 3: a failed tunnel read keeps the cached slice as stale.
                _ = cache.applyControl(deviceID: id, status: "error", value: nil)
            }
        }
        for (id, records) in projects {
            _ = cache.applyProjects(deviceID: id, projects: records)
        }
        // Rule 3: an offline device keeps its slice as stale.
        for connector in connectors where connector.status != .online {
            _ = cache.applyControl(deviceID: connector.id, status: "offline", value: nil)
        }
        return currentSnapshot()
    }

    /// One Control-plane fanout read for the normal devices: the
    /// `list_sessions` stream (one `DeviceSessionResult` per device as it
    /// arrives), falling back to `list_sessions_once` when the stream fails.
    /// An unreachable control plane yields no results — existing slices stay.
    private static func fetchControl(
        runtime: V1SessionRuntime,
        deviceIDs: [String]
    ) async -> [DeviceSessionResult] {
        guard !deviceIDs.isEmpty else { return [] }
        do {
            let stream = try await runtime.control.listSessions(
                deviceIDs: deviceIDs,
                limitPerDevice: nil
            )
            var results: [DeviceSessionResult] = []
            for try await result in stream {
                if Task.isCancelled { break }
                results.append(result)
            }
            return results
        } catch is CancellationError {
            return []
        } catch {
            ClientDiagnosticsLog.shared.record(
                kind: "dashboard.v1.fetch_error",
                detail: ["stage": "control", "reason": Self.shortReason(error)],
                dedupe: false)
        }
        if Task.isCancelled { return [] }
        do {
            let once = try await runtime.control.listSessionsOnce(
                deviceIDs: deviceIDs,
                limitPerDevice: nil
            )
            return once.map {
                DeviceSessionResult(
                    deviceID: $0.deviceID,
                    status: $0.status,
                    value: $0.value,
                    error: $0.error
                )
            }
        } catch is CancellationError {
            return []
        } catch {
            ClientDiagnosticsLog.shared.record(
                kind: "dashboard.v1.fetch_error",
                detail: ["stage": "control_once", "reason": Self.shortReason(error)],
                dedupe: false)
            return []
        }
    }

    private static func fetchTunnel(
        runtime: V1SessionRuntime,
        deviceIDs: [String]
    ) async -> [String: TunnelOutcome] {
        guard !deviceIDs.isEmpty else { return [:] }
        return await withTaskGroup(of: (String, TunnelOutcome).self) { group in
            for id in deviceIDs {
                group.addTask {
                    (id, await Self.fetchTunnelDevice(runtime: runtime, deviceID: id))
                }
            }
            var outcomes: [String: TunnelOutcome] = [:]
            for await (id, outcome) in group { outcomes[id] = outcome }
            return outcomes
        }
    }

    private static func fetchTunnelDevice(
        runtime: V1SessionRuntime,
        deviceID: String
    ) async -> TunnelOutcome {
        do {
            let sessionsClient = try await runtime.pool.aapSessions(for: deviceID)
            let deviceClient = try await runtime.pool.deviceClient(for: deviceID)
            async let sessionsTask = sessionsClient.getSessions()
            async let projectsTask = deviceClient.listProjects(includeArchived: true)
            let sessions = try await sessionsTask
            let projects = try await projectsTask
            return .direct(sessions: sessions.sessions, projects: projects.projects)
        } catch is CancellationError {
            return .failed("direct:cancelled")
        } catch {
            ClientDiagnosticsLog.shared.record(
                kind: "dashboard.v1.fetch_error",
                detail: [
                    "device": deviceID,
                    "stage": "direct",
                    "reason": Self.shortReason(error),
                ],
                dedupe: false)
            return .failed("direct:" + Self.shortReason(error))
        }
    }

    /// Persistent project records of the online normal devices
    /// (`afield.v1.Device/list_projects`). Failures keep the last known rows.
    private static func fetchProjects(
        runtime: V1SessionRuntime,
        deviceIDs: [String]
    ) async -> [String: [ProjectsListResponseProjectRecord]] {
        guard !deviceIDs.isEmpty else { return [:] }
        return await withTaskGroup(of: (String, [ProjectsListResponseProjectRecord]?).self) { group in
            for id in deviceIDs {
                group.addTask {
                    do {
                        let client = try await runtime.pool.deviceClient(for: id)
                        let records = try await client.listProjects(includeArchived: true).projects
                        return (id, records)
                    } catch is CancellationError {
                        return (id, nil)
                    } catch {
                        ClientDiagnosticsLog.shared.record(
                            kind: "dashboard.v1.fetch_error",
                            detail: [
                                "device": id,
                                "stage": "projects",
                                "reason": Self.shortReason(error),
                            ],
                            dedupe: false)
                        return (id, nil)
                    }
                }
            }
            var results: [String: [ProjectsListResponseProjectRecord]] = [:]
            for await (id, records) in group {
                if let records { results[id] = records }
            }
            return results
        }
    }

    private static func shortReason(_ error: any Error) -> String {
        String(describing: error).replacingOccurrences(of: "\n", with: " ").prefix(160).description
    }

    /// One diagnostics line per device read: which path answered and how many
    /// rows it carried. An empty list on screen is traced to this line.
    private static func recordFetch(
        path: String,
        deviceID: String,
        online: Bool,
        status: String,
        sessions: Int
    ) {
        ClientDiagnosticsLog.shared.record(
            kind: "dashboard.v1.fetch",
            detail: [
                "device": deviceID,
                "online": online ? "1" : "0",
                "path": path,
                "status": status,
                "sessions": String(sessions),
            ],
            dedupe: false)
    }

    /// One consumer stream of full projections. Re-attaching yields the current
    /// projection immediately so foregrounding catches up without waiting for
    /// the next change; detaching suspends the per-device watch loops.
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
            lastEmitted = snapshot
            captured.yield(snapshot)
        }
        return stream
    }

    private func detachContinuation(_ id: UUID) {
        guard continuationID == id else { return }
        continuation = nil
        continuationID = nil
        stopAllWatchers()
    }

    /// Seeds the per-device merge slices and project rows from the restored
    /// local dashboard cache (v3 `createSessionMergeState`): cached rows start
    /// offline + stale until a live read replaces the slice or keeps it stale.
    func seedCached(projects: [V2Project], sessions: [V2SessionMeta]) {
        for (id, values) in Dictionary(grouping: projects, by: \.connectorId) where seededProjects[id] == nil {
            seededProjects[id] = values
        }
        for (id, values) in Dictionary(grouping: sessions, by: \.connectorId) {
            cache.seed(deviceID: id, sessions: values.map { MergedSessionItem(meta: $0) })
        }
    }

    /// A device left the account: drop everything this service kept for it.
    func forgetDevices(_ ids: Set<String>) {
        for id in ids {
            seededProjects.removeValue(forKey: id)
            stopWatchers(for: id)
        }
        cache.forgetDevices(ids)
    }

    func setDevices(_ connectors: [V2Connector]) {
        // An empty list is a directory state, not a statement about the rows on
        // screen: explicit removals arrive through `forgetDevices`.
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
        seededProjects = seededProjects.filter { validIDs.contains($0.key) }
        for connector in connectors where connector.status != .online {
            _ = cache.applyControl(deviceID: connector.id, status: "offline", value: nil)
        }
        for id in Array(watches.keys) {
            let online = validIDs.contains(id) && connectorsByID[id]?.status == .online
            if !online { stopWatchers(for: id) }
        }
        startWatchersIfAttached()
        emitSnapshot()
    }

    func stop() {
        continuation?.finish()
        continuation = nil
        continuationID = nil
        stopAllWatchers()
        lastEmitted = nil
        seededProjects.removeAll()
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

    /// One `watch_sessions` frame (v3 `applyDeviceSessionsWatchEvent`): a
    /// snapshot replaces the device's slice, upsert/delete modify it.
    private func receiveSessionEvent(deviceID: String, event: AAPSessionsWatchEvent) {
        if event.type == "sessions_snapshot" {
            ClientDiagnosticsLog.shared.record(
                kind: "dashboard.v1.watch",
                detail: [
                    "device": deviceID,
                    "type": event.type,
                    "sessions": String(event.sessions?.count ?? 0),
                ],
                dedupe: false)
        }
        let changed = cache.applyWatchEvent(deviceID: deviceID, event: event)
        if event.type == "session_deleted", cache.slice(for: deviceID)?.sessions.isEmpty == true {
            ClientDiagnosticsLog.shared.record(
                kind: "dashboard.v1.watch",
                detail: ["device": deviceID, "type": "session_deleted", "slice": "0"],
                dedupe: false)
        }
        if changed { emitSnapshot() }
    }

    private func receiveDeviceEvent(deviceID: String, event: DeviceWatchEvent) {
        guard event.type == "snapshot" || event.type == "projects_updated",
              let projects = event.projects else { return }
        if cache.applyProjects(deviceID: deviceID, projects: projects) { emitSnapshot() }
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

    // MARK: - Projection

    /// The device's presence as the dashboard shows it: an `ok` slice means
    /// the device answered, so it is online; every other slice state
    /// (seeded/offline/timeout/error) keeps the directory's presence — a
    /// seeded cached slice must not make an online device look offline.
    private func projectedConnectorStatus(_ connector: V2Connector) -> V2ConnectorPresence {
        cache.deviceStatus(deviceID: connector.id) == "ok" ? .online : connector.status
    }

    private func connector(_ connector: V2Connector, withStatus status: V2ConnectorPresence) -> V2Connector {
        guard connector.status != status else { return connector }
        return V2Connector(
            id: connector.id,
            userId: connector.userId,
            name: connector.name,
            connectorKind: connector.connectorKind,
            deviceOs: connector.deviceOs,
            status: status,
            lastSeenAt: connector.lastSeenAt,
            createdAt: connector.createdAt,
            updatedAt: connector.updatedAt,
            color: connector.color,
            connectorVersion: connector.connectorVersion,
            modeHint: connector.modeHint,
            e2ePublicKeyHint: connector.e2ePublicKeyHint,
            ownership: connector.ownership,
            shareId: connector.shareId,
            shareRole: connector.shareRole,
            sharedAt: connector.sharedAt,
            ownerUserId: connector.ownerUserId,
            ownerDisplayName: connector.ownerDisplayName,
            summary: connector.summary
        )
    }

    /// Pure projection of the merge state (v3 `getMergedSessions` +
    /// `getMergedProjects`): no authority sets, no hidden held rows.
    private func currentSnapshot() -> DashboardV1Snapshot {
        var connectors: [V2Connector] = []
        var statusByDevice: [String: V2ConnectorPresence] = [:]
        var deviceOSByDevice: [String: String] = [:]
        var projects: [V2Project] = []
        for id in deviceOrder {
            guard let connector = connectorsByID[id] else { continue }
            let status = projectedConnectorStatus(connector)
            connectors.append(self.connector(connector, withStatus: status))
            statusByDevice[id] = status
            if let os = connector.deviceOs { deviceOSByDevice[id] = os }
            if cache.hasProjectRecords(deviceID: id) {
                let mapped = cache.mapped(
                    deviceID: id,
                    connectorStatus: status,
                    accountID: accountID,
                    deviceOS: connector.deviceOs
                )
                projects.append(contentsOf: mapped.projects)
            } else if let seeded = seededProjects[id] {
                projects.append(contentsOf: seeded)
            }
        }
        let sessions = cache.mergedMappedSessions(
            deviceIDs: deviceOrder,
            connectorStatusByDevice: statusByDevice,
            deviceOSByDevice: deviceOSByDevice
        )
        return DashboardV1Snapshot(
            connectors: connectors,
            projects: projects,
            sessions: sessions
        )
    }

    private func emitSnapshot() {
        guard let continuation, !deviceOrder.isEmpty else { return }
        let snapshot = currentSnapshot()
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

    /// Rename a session the way upstream v3 does — `afield.v1.Device/rename_session`
    /// with `also_agent: true` (`ios-v3/.../AppModel.swift:850-858`): the
    /// connector stores the title in Afield metadata and also asks the agent to
    /// rename its own conversation, falling back to the metadata title when the
    /// agent cannot.
    func setSessionTitle(
        sessionID: String,
        connectorID: String,
        title: String,
        alsoAgent: Bool = true
    ) async throws -> WorkbenchSessionMeta {
        do {
            let client = try await runtime.pool.deviceClient(for: connectorID)
            return try await client.renameSession(
                sessionID: sessionID,
                title: title,
                alsoAgent: alsoAgent
            )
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
