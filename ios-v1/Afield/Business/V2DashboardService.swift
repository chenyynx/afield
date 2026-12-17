import AfieldClientCore
import AfieldData
import Foundation

struct V2DashboardData: Hashable {
    let connectors: [V2Connector]
    let projects: [V2Project]
    let sessions: [V2SessionMeta]
}

/// A reference type on purpose: the repository and the app hold the same
/// service, and the v1 store, AAP bridge and session lookup are wired onto it
/// after construction. As a struct those three assignments landed on a copy
/// the repository never saw, so every `V2DashboardRepository.refresh()` took
/// the "no v1 store" branch — an empty session list that claimed authority
/// for every connector — and cleared the dashboard on launch and on every
/// pull-to-refresh (b15 log: `dashboard.sessions.cleared {held:218,
/// incoming:0}` with no v1 read in the log at all).
final class V2DashboardService {
    let deviceDirectory: ControlDeviceDirectory
    let accountID: String
    let projectAPI: V2ProjectAPI
    let sessionAPI: any V2SessionAPIProtocol
    let realtimeAPI: any V2RealtimeAPIProtocol
    /// AAP bridge for v1 session mutations (rename/reads/writes).
    var aap: AapSessionService? = nil
    /// v1 dashboard store: sessions + projects + live watch + metadata writes.
    var v1: DashboardV1Service? = nil
    /// Resolves the current dashboard row for a session so v1 mutation
    /// responses can be patched onto the full v2 metadata shape.
    var sessionLookup: ((V2SessionID) -> V2SessionMeta?)? = nil

    init(
        deviceDirectory: ControlDeviceDirectory,
        accountID: String,
        projectAPI: V2ProjectAPI,
        sessionAPI: any V2SessionAPIProtocol,
        realtimeAPI: any V2RealtimeAPIProtocol
    ) {
        self.deviceDirectory = deviceDirectory
        self.accountID = accountID
        self.projectAPI = projectAPI
        self.sessionAPI = sessionAPI
        self.realtimeAPI = realtimeAPI
    }

    /// Reads the durable dashboard resources. v1 Control devices come from the
    /// shared `ControlDeviceDirectory`; the v1 store returns the projection of
    /// its per-device merge state (v3 model), including the connectors with
    /// their projected presence.
    func load(
        cachedProjects: [V2Project] = [],
        cachedSessions: [V2SessionMeta] = []
    ) async throws -> V2DashboardData {
        let devices = try await deviceDirectory.refresh()
        let connectors = devices.map {
            DeviceConnectorMapper.connector(from: $0, accountID: accountID)
        }
        if let v1 {
            let snapshot = await v1.refresh(
                connectors: connectors,
                cachedProjects: cachedProjects,
                cachedSessions: cachedSessions
            )
            return V2DashboardData(
                connectors: snapshot.connectors,
                projects: snapshot.projects,
                sessions: snapshot.sessions
            )
        }
        return V2DashboardData(connectors: connectors, projects: [], sessions: [])
    }

    func markRead(sessionIds: [V2SessionID]) async throws -> [V2SessionMeta] {
        try validateSessionIds(sessionIds)
        if let v1 {
            var updated: [V2SessionMeta] = []
            for id in sessionIds {
                let meta = try lookup(id)
                let receipt = try await v1.markSessionRead(
                    sessionID: id,
                    connectorID: meta.connectorId,
                    unread: false
                )
                updated.append(meta.applyingWorkbenchMeta(receipt))
            }
            return updated
        }
        return try await sessionAPI.markRead(sessionIds: sessionIds).sessions
    }

    func renameSession(sessionId: V2SessionID, title: String) async throws -> V2SessionMeta {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { throw V2BusinessError.emptySessionTitle }
        if let v1 {
            // v3: `DeviceClient.renameSession(sessionID:title:alsoAgent: true)`
            // (`ios-v3/.../AppModel.swift:850-858`); the connector also
            // broadcasts `session_upsert`, so the list converges on the same
            // title even without the receipt patch below.
            let meta = try lookup(sessionId)
            let receipt = try await v1.setSessionTitle(
                sessionID: sessionId,
                connectorID: meta.connectorId,
                title: trimmedTitle,
                alsoAgent: true
            )
            return meta.applyingWorkbenchMeta(receipt)
        }
        let request = V2SessionMetaPatchRequest(
            title: trimmedTitle,
            pinned: nil,
            archived: nil
        )
        return try await sessionAPI.patchSessionMeta(sessionId: sessionId, request: request).session
    }

    func setSessionPinned(sessionId: V2SessionID, pinned: Bool) async throws -> V2SessionMeta {
        if let v1 {
            let meta = try lookup(sessionId)
            let receipt = try await v1.setSessionPinned(
                sessionID: sessionId,
                connectorID: meta.connectorId,
                pinned: pinned
            )
            return meta.applyingWorkbenchMeta(receipt)
        }
        let request = V2SessionMetaPatchRequest(
            title: nil,
            pinned: pinned,
            archived: nil
        )
        return try await sessionAPI.patchSessionMeta(sessionId: sessionId, request: request).session
    }

    func archive(sessionIds: [V2SessionID]) async throws -> [V2SessionMeta] {
        try await setSessionsArchived(sessionIds, archived: true)
    }

    func unarchive(sessionIds: [V2SessionID]) async throws -> [V2SessionMeta] {
        try await setSessionsArchived(sessionIds, archived: false)
    }

    private func setSessionsArchived(
        _ sessionIds: [V2SessionID],
        archived: Bool
    ) async throws -> [V2SessionMeta] {
        try validateSessionIds(sessionIds)
        if let v1 {
            var updated: [V2SessionMeta] = []
            updated.reserveCapacity(sessionIds.count)
            for id in sessionIds {
                let meta = try lookup(id)
                let receipt = try await v1.setSessionArchived(
                    sessionID: id,
                    connectorID: meta.connectorId,
                    archived: archived
                )
                updated.append(meta.applyingWorkbenchMeta(receipt))
            }
            return updated
        }
        return if archived {
            try await sessionAPI.archive(sessionIds: sessionIds).sessions
        } else {
            try await sessionAPI.unarchive(sessionIds: sessionIds).sessions
        }
    }

    // MARK: - v1 projects

    func listProjectRecords(connectorID: V2ConnectorID) async throws -> [ProjectsListResponseProjectRecord] {
        guard let v1 else {
            throw V2ClientFailure(kind: .unavailable, message: String(localized: "项目服务不可用。"))
        }
        return try await v1.listProjectRecords(connectorID: connectorID)
    }

    func ensureProject(
        connectorID: V2ConnectorID,
        cwd: String,
        name: String?
    ) async throws -> ProjectRecord {
        guard let v1 else {
            throw V2ClientFailure(kind: .unavailable, message: String(localized: "项目服务不可用。"))
        }
        return try await v1.ensureProject(connectorID: connectorID, cwd: cwd, name: name)
    }

    func updateProject(
        connectorID: V2ConnectorID,
        id: String,
        name: String? = nil,
        pinned: Bool? = nil,
        archived: Bool? = nil
    ) async throws -> ProjectRecord {
        guard let v1 else {
            throw V2ClientFailure(kind: .unavailable, message: String(localized: "项目服务不可用。"))
        }
        return try await v1.updateProject(
            connectorID: connectorID,
            id: id,
            name: name,
            pinned: pinned,
            archived: archived
        )
    }

    func deleteProject(connectorID: V2ConnectorID, id: String) async throws -> Bool {
        guard let v1 else {
            throw V2ClientFailure(kind: .unavailable, message: String(localized: "项目服务不可用。"))
        }
        return try await v1.deleteProject(connectorID: connectorID, id: id)
    }

    private func lookup(_ id: V2SessionID) throws -> V2SessionMeta {
        guard let meta = sessionLookup?(id) else {
            throw V2ClientFailure(kind: .unavailable, message: String(localized: "无法确定会话所在设备。"))
        }
        return meta
    }

    private func validateSessionIds(_ sessionIds: [V2SessionID]) throws {
        if sessionIds.isEmpty { throw V2BusinessError.emptySessionSelection }
        if sessionIds.count > 200 { throw V2BusinessError.tooManySessions }
    }
}
