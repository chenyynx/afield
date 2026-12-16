import AfieldClientCore
import AfieldData
import Foundation
import Observation

/// A local mutation the library path mirrors into the local database. The
/// in-memory lists stay authoritative for the legacy path; `AppState` sets
/// `onMutation` only while the library is enabled.
nonisolated enum V2DashboardMutation: Sendable {
    case upsertSessions([V2SessionMeta])
    case removeSession(String)
    case upsertConnector(V2Connector)
    case replaceConnectors([V2Connector])
    case removeConnector(String)
    case upsertProject(V2Project)
    case replaceProjects([V2Project])
    case deleteProject(String)
}

/// Account-scoped list cache. HTTP, push and explicit mutations share a revision
/// fence, so a late read cannot replace a newer snapshot or user action.
@MainActor @Observable
final class V2DashboardRepository {
    let sidebarPreferences: ProjectSidebarPreferences
    private(set) var connectors: [V2Connector] = []
    private(set) var projects: [V2Project] = []
    private(set) var sessions: [V2SessionMeta] = []
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    private(set) var isFresh = false
    private(set) var error: String?
    private(set) var network = V2NetworkStatus()
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onMutation: ((V2DashboardMutation) -> Void)?
    /// HTTP refreshes go through `apply` too; the library path mirrors them
    /// into the local store so pull-to-refresh / retry are not dead ends.
    @ObservationIgnored var onSnapshot: (([V2Connector], [V2Project], [V2SessionMeta]) -> Void)?
    @ObservationIgnored var reconcile: (V2SessionMeta) -> V2SessionMeta = { $0 }
    @ObservationIgnored private let localStore: V2LocalStore?
    @ObservationIgnored private var persistenceTask: Task<Void, Never>?
    @ObservationIgnored private let service: V2DashboardService
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var isValid = true
    @ObservationIgnored private var projectGeneration = 0
    @ObservationIgnored private var projectRefreshTask: Task<Bool, Never>?
    @ObservationIgnored private var projectRefreshID: UUID?
    @ObservationIgnored private var projectRefreshGeneration: Int?
    @ObservationIgnored private var checkedMissingProjects: Set<String> = []
    /// Session → owning device lookup while the local dashboard library is the
    /// list source (its rows are not mirrored into `sessions`).
    @ObservationIgnored private var lookupSessions: [String: V2SessionMeta] = [:]
    /// Set by list mutations; loading-flag changes republish without a disk write.
    @ObservationIgnored private var isDirty = false

    init(service: V2DashboardService, localStore: V2LocalStore? = nil, scope: V2ClientScope? = nil, defaults: UserDefaults = .standard) {
        self.service = service; self.localStore = localStore
        sidebarPreferences = ProjectSidebarPreferences(scope: scope, defaults: defaults)
    }
    func restoreCache() async {
        guard let localStore, isValid, !hasLoaded else { return }
        // The local dashboard library is the normal source; the JSON archive
        // is the legacy fallback/migration seed. Reading the library first
        // makes a cold launch show its rows and resolve session→device before
        // the first network snapshot.
        var restored: (connectors: [V2Connector], projects: [V2Project], sessions: [V2SessionMeta])?
        if let rows = await localStore.dashboardRows(),
           !(rows.connectors.isEmpty && rows.projects.isEmpty && rows.sessions.isEmpty) {
            restored = (rows.connectors, rows.projects, rows.sessions)
        } else if let value = await localStore.dashboard() {
            restored = (value.connectors, value.projects, value.sessions)
        }
        guard let restored, isValid, !hasLoaded else { return }
        connectors = restored.connectors; projects = restored.projects; sessions = restored.sessions.map(reconcile)
        hasLoaded = true; isFresh = false
        lookupSessions = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        if let v1 = service.v1 {
            await v1.seedCached(projects: projects, sessions: sessions)
        }
        onChange?()
    }
    func flushCache() async {
        persistenceTask?.cancel(); persistenceTask = nil
        guard isValid, hasLoaded, isDirty, let localStore else { return }
        isDirty = false
        await localStore.saveDashboard(.init(connectors: connectors, projects: projects, sessions: sessions,
            pages: []))
    }
    private func changed(persist: Bool = true) {
        onChange?()
        if persist { isDirty = true }
        guard isValid, hasLoaded, isDirty, localStore != nil, persistenceTask == nil else { return }
        persistenceTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            await self?.flushCache()
        }
    }
    var canWrite: Bool { isValid && isFresh && network.availability != .offline }
    func updateNetwork(_ network: V2NetworkStatus) { self.network = network }

    func refresh() async {
        guard isValid, network.availability != .offline, !isLoading else { return }
        generation += 1
        let revision = generation
        isLoading = true; error = nil; changed(persist: false)
        defer { isLoading = false; changed(persist: false) }
        do {
            let data = try await service.load(cachedProjects: projects, cachedSessions: sessions)
            guard isValid, revision == generation, !Task.isCancelled else { return }
            let validConnectorIDs = Set(data.connectors.map(\.id))
            apply(
                connectors: data.connectors,
                projects: keepingHeldProjects(
                    data.projects,
                    authoritative: data.authoritativeProjectDeviceIDs,
                    validConnectorIDs: validConnectorIDs
                ),
                sessions: keepingHeldSessions(
                    data.sessions,
                    authoritative: data.authoritativeSessionDeviceIDs,
                    validConnectorIDs: validConnectorIDs
                )
            )
        } catch {
            if isValid, revision == generation, !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    func apply(_ snapshot: V2DashboardSnapshot) {
        guard isValid, snapshot.type == "dashboard.snapshot" else { return }
        apply(connectors: snapshot.connectors, projects: snapshot.projects, sessions: snapshot.sessions)
    }

    /// Library path: connectors stay mirrored (small, low-frequency) because
    /// the services' online checks and the project editor's guard read them.
    /// Sessions/projects are not mirrored — views read the library.
    func noteLibraryConnectors(_ connectors: [V2Connector]) {
        guard isValid else { return }
        if self.connectors != connectors { self.connectors = connectors }
        if !isFresh { isFresh = true }
    }

    /// Library path: the snapshot went to the local database, not the
    /// in-memory lists. Only the scalar state the rest of the app reads is
    /// updated here; list data comes back through `DashboardLibrary`.
    func noteLibrarySnapshot() {
        guard isValid else { return }
        if !hasLoaded { hasLoaded = true }
        if !isFresh { isFresh = true }
        if error != nil { error = nil }
    }

    /// Applies a live v1 dashboard snapshot without re-reading the device
    /// directory. Keeps the same merge/read-coordinator/library ingest path as
    /// a pull-to-refresh. Rows for devices the v1 store has no loaded data
    /// for yet are preserved: an early empty snapshot must not clear the
    /// restored/held list.
    func applyLive(
        projects incomingProjects: [V2Project],
        sessions incomingSessions: [V2SessionMeta],
        authoritativeSessionDeviceIDs: Set<String>,
        authoritativeProjectDeviceIDs: Set<String>
    ) {
        guard isValid else { return }
        let validConnectorIDs = Set(connectors.map(\.id))
        apply(
            connectors: connectors,
            projects: keepingHeldProjects(
                incomingProjects,
                authoritative: authoritativeProjectDeviceIDs,
                validConnectorIDs: validConnectorIDs
            ),
            sessions: keepingHeldSessions(
                incomingSessions,
                authoritative: authoritativeSessionDeviceIDs,
                validConnectorIDs: validConnectorIDs
            )
        )
    }

    private func keepingHeldSessions(
        _ incoming: [V2SessionMeta],
        authoritative: Set<String>,
        validConnectorIDs: Set<String>
    ) -> [V2SessionMeta] {
        let incomingIDs = Set(incoming.map(\.id))
        // An empty connector list is a directory state, not proof that every
        // device is gone (removals arrive through `removeConnector`): with
        // nothing valid every held row would be dropped at once.
        let valid = validConnectorIDs.isEmpty ? Set(sessions.map(\.connectorId)) : validConnectorIDs
        // Rows whose connector is not in the current list are cleanup for a
        // device that left while the app was closed — but only a snapshot that
        // carries rows proves the directory and the read are live. An empty
        // snapshot proves nothing, so it must not drop them (b11: 218 rows
        // cleared by an empty snapshot with one connector in the list).
        let dropUnknownConnectors = !incoming.isEmpty
        let kept = sessions.filter {
            (valid.contains($0.connectorId) || !dropUnknownConnectors)
                && !authoritative.contains($0.connectorId)
                && !incomingIDs.contains($0.id)
        }
        if kept.isEmpty, !sessions.isEmpty, incoming.isEmpty {
            // The list is about to be emptied: say on what grounds, so the next
            // log names the path instead of only the symptom (b11: 218 rows
            // cleared with no read of the v1 service in the log at all).
            ClientDiagnosticsLog.shared.record(
                kind: "dashboard.sessions.held_dropped",
                detail: [
                    "held": String(sessions.count),
                    "authoritative": authoritative.sorted().joined(separator: ","),
                    "valid": validConnectorIDs.sorted().joined(separator: ","),
                    "heldConnectors": Set(sessions.map(\.connectorId)).sorted().joined(separator: ","),
                ],
                dedupe: false)
        }
        return kept.isEmpty ? incoming : incoming + kept
    }

    private func keepingHeldProjects(
        _ incoming: [V2Project],
        authoritative: Set<String>,
        validConnectorIDs: Set<String>
    ) -> [V2Project] {
        let incomingIDs = Set(incoming.map(\.id))
        let kept = projects.filter {
            validConnectorIDs.contains($0.connectorId)
                && !authoritative.contains($0.connectorId)
                && !incomingIDs.contains($0.id)
        }
        return kept.isEmpty ? incoming : incoming + kept
    }

    func sessionMeta(id: V2SessionID) -> V2SessionMeta? {
        sessions.first { $0.id == id } ?? lookupSessions[id]
    }

    /// Mirrors the local dashboard library's current rows for session→device
    /// lookup only. Library-mode lists stay owned by the library; this keeps
    /// AAP context resolution working before the first network snapshot.
    func noteLibrarySessions(_ values: [V2SessionMeta]) {
        lookupSessions = Dictionary(values.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    private func apply(connectors: [V2Connector], projects: [V2Project], sessions incoming: [V2SessionMeta]) {
#if AFIELD_TIMELINE_PROBE
        let probeStart = CFAbsoluteTimeGetCurrent()
#endif
        generation += 1; projectGeneration += 1
        var mutated = !hasLoaded
        if self.connectors != connectors { self.connectors = connectors; mutated = true }
        if self.projects != projects { self.projects = projects; mutated = true }
#if AFIELD_TIMELINE_PROBE
        let probePre = CFAbsoluteTimeGetCurrent()
#endif
        let merged = DashboardMerge.apply(
            held: sessions,
            incoming: incoming,
            validConnectorIDs: Set(connectors.map(\.id)),
            reconcile: reconcile)
        if !sessions.isEmpty, merged.isEmpty {
            ClientDiagnosticsLog.shared.record(
                kind: "dashboard.sessions.cleared",
                detail: [
                    "held": String(sessions.count),
                    "incoming": String(incoming.count),
                    "connectors": String(connectors.count),
                ],
                dedupe: true)
        }
#if AFIELD_TIMELINE_PROBE
        let probeMerge = CFAbsoluteTimeGetCurrent()
#endif
        if sessions != merged { sessions = merged; mutated = true }
        // The v1 service's empty-read guard has to know what the list on screen
        // holds: its own copy of the rows can be gone while these are not.
        let heldNow = sessions
        let v1 = service.v1
        Task { await v1?.noteHeldRows(heldNow) }
        if !hasLoaded { hasLoaded = true }
        if !isFresh { isFresh = true }
        if error != nil { error = nil }
        changed(persist: mutated); refreshMissingProjects()
        onSnapshot?(self.connectors, self.projects, sessions)
#if AFIELD_TIMELINE_PROBE
        // One dashboard snapshot lands about once a second; the Devices scroll
        // hitches (b1717/b1718) sat exactly on those landings. Break the cost
        // down so the next round can name the segment instead of the stack.
        let probeTotal = (CFAbsoluteTimeGetCurrent() - probeStart) * 1000
        if probeTotal >= 3 {
            ClientDiagnosticsLog.shared.record(
                kind: "dashboard.apply.slow",
                detail: [
                    "ms": String(format: "%.1f", probeTotal),
                    "pre": String(format: "%.1f", (probePre - probeStart) * 1000),
                    "merge": String(format: "%.1f", (probeMerge - probePre) * 1000),
                    "tail": String(format: "%.1f", (CFAbsoluteTimeGetCurrent() - probeMerge) * 1000),
                    "changed": mutated ? "1" : "0",
                    "sessions": String(incoming.count),
                    "held": String(sessions.count),
                ],
                dedupe: false)
        }
#endif
    }

    /// The project list is shared by all expanded groups and refreshed independently
    /// from sessions when a mutation or an unknown binding requires it.
    @discardableResult func refreshProjects() async -> Bool {
        guard isValid, network.availability != .offline else { return false }
        if let task = projectRefreshTask, projectRefreshGeneration == projectGeneration { return await task.value }
        let revision = projectGeneration
        let requestID = UUID()
        let task = Task { [weak self] () -> Bool in
            guard let self else { return false }
            if self.service.v1 != nil {
                var mappedByConnector: [String: [V2Project]] = [:]
                var succeeded: Set<V2ConnectorID> = []
                let mapper = AapDashboardMapper()
                for connector in self.connectors where connector.status == .online {
                    do {
                        let records = try await self.service.listProjectRecords(connectorID: connector.id)
                        mappedByConnector[connector.id] = records.filter { !$0.archived }.map {
                            mapper.mapProject(
                                $0,
                                connectorID: connector.id,
                                accountID: self.service.accountID,
                                sessions: self.sessions
                            )
                        }
                        succeeded.insert(connector.id)
                    } catch is CancellationError {
                        return false
                    } catch {
                        continue
                    }
                }
                guard self.isValid, self.projectGeneration == revision, !Task.isCancelled else { return false }
                if !succeeded.isEmpty {
                    let kept = self.projects.filter { !succeeded.contains($0.connectorId) }
                    let refreshed = self.connectors.filter { succeeded.contains($0.id) }.flatMap {
                        mappedByConnector[$0.id] ?? []
                    }
                    self.generation += 1
                    self.projects = kept + refreshed
                    self.error = nil
                    self.changed()
                    self.onMutation?(.replaceProjects(self.projects))
                    return true
                }
                return false
            }
            do {
                let response = try await service.projectAPI.list()
                guard isValid, projectGeneration == revision, !Task.isCancelled else { return false }
                generation += 1
                projects = response.projects; error = nil; changed()
                onMutation?(.replaceProjects(response.projects))
                return true
            } catch {
                if isValid, projectGeneration == revision, !Task.isCancelled { self.error = error.localizedDescription }
                return false
            }
        }
        projectRefreshTask = task; projectRefreshID = requestID; projectRefreshGeneration = revision
        let refreshed = await task.value
        if projectRefreshID == requestID { projectRefreshTask = nil; projectRefreshID = nil; projectRefreshGeneration = nil }
        return refreshed
    }

    private func refreshMissingProjects() {
        guard isValid, isFresh, network.availability != .offline else { return }
        let projectIDs = Set(projects.map(\.id))
        let missingBindings = Set(sessions.compactMap { session -> String? in
            if session.id.hasPrefix("local:") { return nil }
            if let id = session.projectId { return projectIDs.contains(id) ? nil : "project:\(id)" }
            return "session:\(session.id)"
        })
        checkedMissingProjects.formIntersection(missingBindings)
        let missing = missingBindings.subtracting(checkedMissingProjects)
        guard !missing.isEmpty else { return }
        checkedMissingProjects.formUnion(missing)
        Task { [weak self] in
            guard let self else { return }
            if !(await refreshProjects()), isValid { checkedMissingProjects.subtract(missing) }
        }
    }

    func upsert(_ values: [V2SessionMeta]) {
        guard isValid else { return }
        generation += 1; mergeSessions(values); changed(); refreshMissingProjects()
        onMutation?(.upsertSessions(values))
    }

    /// Applies a locally projected read state without treating it as new
    /// authoritative device metadata (the read coordinator keeps the
    /// authoritative `unread`/ack state and re-projects on failure/revert).
    func upsertReadProjection(_ values: [V2SessionMeta]) {
        guard isValid, !values.isEmpty else { return }
        generation += 1
        sessions = DashboardMerge.upsert(held: sessions, incoming: values, reconcile: { $0 })
        changed()
        onMutation?(.upsertSessions(values))
    }

    func setSessionPinned(sessionId: V2SessionID, pinned: Bool) async throws -> V2SessionMeta {
        try requireWritable()
        return try await service.setSessionPinned(sessionId: sessionId, pinned: pinned)
    }

    func setSessionsArchived(sessionIds: [V2SessionID], archived: Bool) async throws -> [V2SessionMeta] {
        try requireWritable()
        return if archived {
            try await service.archive(sessionIds: sessionIds)
        } else {
            try await service.unarchive(sessionIds: sessionIds)
        }
    }
    func removeLocalSession(_ id: String) {
        guard id.hasPrefix("local:") else { return }
        sessions.removeAll { $0.id == id }; changed()
        onMutation?(.removeSession(id))
    }

    func upsertConnector(_ connector: V2Connector) {
        guard isValid else { return }
        generation += 1
        connectors.removeAll { $0.id == connector.id }; connectors.append(connector)
        changed()
        onMutation?(.upsertConnector(connector))
    }

    /// Replaces the connector list from the v1 Control device directory. The
    /// project/session lists stay untouched except for presence stamps on the
    /// affected device's session rows; device removals go through
    /// `removeConnector` first so their rows are pruned with them.
    func applyConnectors(_ values: [V2Connector]) {
        guard isValid else { return }
        let connectorsChanged = connectors != values
        if connectorsChanged {
            generation += 1; connectors = values
            // The device status the views and the session context read.
            ClientDiagnosticsLog.shared.record(
                kind: "dashboard.v1.connectors",
                detail: ["devices": values.map { "\($0.id.prefix(8)):\($0.status.rawValue)" }.joined(separator: ",")],
                dedupe: false)
        }
        var statusUpdated: [V2SessionMeta] = []
        let statusByID = Dictionary(uniqueKeysWithValues: values.map { ($0.id, $0.status) })
        for index in sessions.indices {
            let meta = sessions[index]
            guard let status = statusByID[meta.connectorId], meta.connectorStatus != status else { continue }
            let updated = meta.v1Patched(connectorStatus: status)
            sessions[index] = updated
            statusUpdated.append(updated)
        }
        let stateChanged = !hasLoaded || !isFresh || error != nil
        if !hasLoaded { hasLoaded = true }
        if !isFresh { isFresh = true }
        if error != nil { error = nil }
        if connectorsChanged || stateChanged || !statusUpdated.isEmpty {
            changed(persist: connectorsChanged || !statusUpdated.isEmpty)
        }
        if connectorsChanged { onMutation?(.replaceConnectors(values)) }
        if !statusUpdated.isEmpty { onMutation?(.upsertSessions(statusUpdated)) }
    }
    func removeConnector(_ id: String) {
        guard isValid else { return }
        generation += 1; projectGeneration += 1
        connectors.removeAll { $0.id == id }; projects.removeAll { $0.connectorId == id }
        sessions.removeAll { $0.connectorId == id }; changed()
        onMutation?(.removeConnector(id))
    }

    func createProject(name: String, connectorID: String, path: String, reusing projectID: String? = nil) async throws -> V2Project {
        try requireWritable()
        guard let connector = connectors.first(where: { $0.id == connectorID && $0.status == .online }) else {
            throw URLError(.notConnectedToInternet)
        }
        let os = connector.deviceOs
        guard let key = ProjectWorkspacePath.key(path, deviceOS: os) else {
            throw V2BusinessError.workspaceFilesUnavailable(message: String(localized: "请输入设备上的完整绝对路径。"))
        }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if service.v1 != nil {
            let records = try await service.listProjectRecords(connectorID: connectorID)
            try requireWritable()
            guard connectors.contains(where: { $0.id == connectorID && $0.status == .online }) else {
                throw URLError(.notConnectedToInternet)
            }
            let mapper = AapDashboardMapper()
            let mapped = records.filter { !$0.archived }.map {
                mapper.mapProject($0, connectorID: connectorID, accountID: service.accountID, sessions: sessions)
            }
            if let existing = records.first(where: {
                !$0.cwd.isEmpty && ProjectWorkspacePath.key($0.cwd, deviceOS: os) == key
            }) {
                let existingProject = mapper.mapProject(existing, connectorID: connectorID, accountID: service.accountID, sessions: sessions)
                if !existing.archived, existing.name != name, existing.id != projectID {
                    throw ProjectReuseRequired(project: existingProject)
                }
                let updated = try await service.updateProject(
                    connectorID: connectorID,
                    id: existing.id,
                    name: name.isEmpty ? existing.name : name,
                    pinned: nil,
                    archived: false
                )
                try requireValid()
                let project = mapper.mapProject(updated, connectorID: connectorID, accountID: service.accountID, sessions: sessions)
                upsertProject(project)
                await refreshProjects()
                return project
            }
            let available = ProjectWorkspacePath.availableName(name, projects: mapped)
            let created = try await service.ensureProject(
                connectorID: connectorID,
                cwd: path.trimmingCharacters(in: .whitespacesAndNewlines),
                name: available
            )
            try requireValid()
            let project = mapper.mapProject(created, connectorID: connectorID, accountID: service.accountID, sessions: sessions)
            upsertProject(project)
            await refreshProjects()
            return project
        }
        let latest = try await service.projectAPI.list()
        try requireWritable()
        guard connectors.contains(where: { $0.id == connectorID && $0.status == .online }) else { throw URLError(.notConnectedToInternet) }
        projects = latest.projects; changed()
        onMutation?(.replaceProjects(latest.projects))
        let existing = latest.projects.first { $0.connectorId == connectorID && ProjectWorkspacePath.key($0.workspacePath, deviceOS: os) == key }
        if let existing, existing.name != name, existing.id != projectID {
            throw ProjectReuseRequired(project: existing)
        }
        // The manual form uses the server's workspace upsert, including when an
        // automatic project already owns the directory. It must become manual.
        let response = try await service.projectAPI.create(.init(name: ProjectWorkspacePath.availableName(name, projects: latest.projects, ignoring: existing?.id),
            connectorId: connectorID, workspacePath: existing?.workspacePath ?? path.trimmingCharacters(in: .whitespacesAndNewlines),
            manuallyCreated: true))
        try requireValid()
        upsertProject(response.project)
        await refreshProjects()
        return response.project
    }
    func updateProject(_ id: String, name: String? = nil, pinned: Bool? = nil) async throws {
        try requireWritable()
        if service.v1 != nil {
            guard let project = projects.first(where: { $0.id == id }) else {
                throw V2ClientFailure(kind: .unavailable, message: String(localized: "项目不存在或已删除。"))
            }
            let updated = try await service.updateProject(
                connectorID: project.connectorId,
                id: id,
                name: name,
                pinned: pinned,
                archived: nil
            )
            try requireValid()
            let mapped = AapDashboardMapper().mapProject(
                updated,
                connectorID: project.connectorId,
                accountID: service.accountID,
                sessions: sessions
            )
            upsertProject(mapped)
            await refreshProjects()
            return
        }
        let response = try await service.projectAPI.update(id, .init(name: name, pinned: pinned))
        try requireValid(); upsertProject(response.project)
        await refreshProjects()
    }
    func deleteProject(_ id: String) async throws {
        try requireWritable()
        if service.v1 != nil {
            guard let project = projects.first(where: { $0.id == id }) else {
                throw V2ClientFailure(kind: .unavailable, message: String(localized: "项目不存在或已删除。"))
            }
            if sessions.contains(where: { $0.projectId == id && $0.hidden != true }) {
                throw V2ClientFailure(kind: .rejected, message: String(localized: "只有没有会话的项目可以删除。"))
            }
            let deleted = try await service.deleteProject(connectorID: project.connectorId, id: id)
            try requireValid()
            guard deleted else {
                throw V2ClientFailure(kind: .unavailable, message: String(localized: "项目不存在或已删除。"))
            }
            generation += 1; projectGeneration += 1; projects.removeAll { $0.id == id }
            var detached: [V2SessionMeta] = []
            for index in sessions.indices where sessions[index].projectId == id {
                sessions[index].projectId = nil
                detached.append(sessions[index])
            }
            changed(); await refreshProjects()
            onMutation?(.deleteProject(id))
            if !detached.isEmpty { onMutation?(.upsertSessions(detached)) }
            return
        }
        try await service.projectAPI.delete(id)
        try requireValid()
        generation += 1; projectGeneration += 1; projects.removeAll { $0.id == id }
        var detached: [V2SessionMeta] = []
        for index in sessions.indices where sessions[index].projectId == id {
            sessions[index].projectId = nil
            detached.append(sessions[index])
        }
        changed(); await refreshProjects()
        onMutation?(.deleteProject(id))
        if !detached.isEmpty { onMutation?(.upsertSessions(detached)) }
    }
    func archiveProject(_ id: String, archived: Bool) async throws {
        try requireWritable()
        if let v1 = service.v1 {
            guard projects.contains(where: { $0.id == id }) else {
                throw V2ClientFailure(kind: .unavailable, message: String(localized: "项目不存在或已删除。"))
            }
            let targets = sessions.filter { $0.projectId == id && $0.archived == !archived }
            if !targets.isEmpty {
                var updated: [V2SessionMeta] = []
                updated.reserveCapacity(targets.count)
                for meta in targets {
                    let receipt = try await v1.setSessionArchived(
                        sessionID: meta.id,
                        connectorID: meta.connectorId,
                        archived: archived
                    )
                    updated.append(meta.applyingWorkbenchMeta(receipt))
                }
                try requireValid()
                upsert(updated)
            }
            await refreshProjects()
            return
        }
        let response = try await service.projectAPI.archiveSessions(id, archived: archived)
        try requireValid(); upsert(response.sessions)
        // Counts and manuallyCreated are server-owned and can change on archive-all.
        await refreshProjects()
    }

    /// Mapping context for a session owned by a paired device. AAP calls need
    /// the owning device id; the project binding and live presence come from
    /// the same dashboard snapshot the list UI reads.
    func aapMappingContext(sessionID: String) -> AapMappingContext? {
        guard let meta = sessionMeta(id: sessionID) else { return nil }
        let presence = connectors.first(where: { $0.id == meta.connectorId })?.status ?? meta.connectorStatus
        return AapMappingContext(
            deviceID: meta.connectorId,
            projectID: meta.projectId,
            connectorStatus: presence,
            serverTime: ""
        )
    }

    func invalidate() {
        persistenceTask?.cancel(); persistenceTask = nil
        isValid = false; generation += 1; onChange = nil
        projectRefreshTask?.cancel(); projectRefreshTask = nil; projectRefreshID = nil
        checkedMissingProjects = []
        sessions = []; connectors = []; projects = []
        lookupSessions.removeAll()
    }
    func upsertProject(_ project: V2Project) {
        guard isValid else { return }
        if let old = projects.first(where: { $0.id == project.id }), old.updatedAt > project.updatedAt { return }
        generation += 1; projectGeneration += 1
        projects.removeAll { $0.id == project.id }; projects.append(project); changed()
        onMutation?(.upsertProject(project))
    }
    private func mergeSessions(_ incoming: [V2SessionMeta]) {
        sessions = DashboardMerge.upsert(held: sessions, incoming: incoming, reconcile: reconcile)
    }
    private func requireValid() throws { if !isValid || Task.isCancelled { throw CancellationError() } }
    private func requireWritable() throws {
        try requireValid()
        if network.availability == .offline { throw URLError(.notConnectedToInternet) }
    }
}
