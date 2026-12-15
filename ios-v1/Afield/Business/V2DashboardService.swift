import AfieldClientCore
import Foundation

struct V2DashboardData: Hashable {
    let connectors: [V2Connector]
    let projects: [V2Project]
    let sessions: [V2SessionMeta]
}

struct V2DashboardService {
    let deviceDirectory: ControlDeviceDirectory
    let accountID: String
    let projectAPI: V2ProjectAPI
    let sessionAPI: any V2SessionAPIProtocol
    let realtimeAPI: any V2RealtimeAPIProtocol
    /// AAP bridge for v1 session mutations (rename first; list/project writes
    /// are wired in F3).
    var aap: AapSessionService? = nil

    /// Reads the durable dashboard resources. v1 Control devices come from the
    /// shared `ControlDeviceDirectory`; projects and sessions are still
    /// `/api/v2`-only and are wired to v1 `DeviceClient`/`aap.v1.Sessions` in F3.
    func load() async throws -> V2DashboardData {
        let devices = try await deviceDirectory.refresh()
        return V2DashboardData(
            connectors: devices.map {
                DeviceConnectorMapper.connector(from: $0, accountID: accountID)
            },
            projects: [],
            sessions: []
        )
    }

    func markRead(sessionIds: [V2SessionID]) async throws -> [V2SessionMeta] {
        try validateSessionIds(sessionIds)
        return try await sessionAPI.markRead(sessionIds: sessionIds).sessions
    }

    func renameSession(sessionId: V2SessionID, title: String) async throws -> V2SessionMeta {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { throw V2BusinessError.emptySessionTitle }
        if let aap {
            return try await aap.renameSession(sessionID: sessionId, title: trimmedTitle)
        }
        let request = V2SessionMetaPatchRequest(
            title: trimmedTitle,
            pinned: nil,
            archived: nil
        )
        return try await sessionAPI.patchSessionMeta(sessionId: sessionId, request: request).session
    }

    func setSessionPinned(sessionId: V2SessionID, pinned: Bool) async throws -> V2SessionMeta {
        let request = V2SessionMetaPatchRequest(
            title: nil,
            pinned: pinned,
            archived: nil
        )
        return try await sessionAPI.patchSessionMeta(sessionId: sessionId, request: request).session
    }

    func archive(sessionIds: [V2SessionID]) async throws -> [V2SessionMeta] {
        try validateSessionIds(sessionIds)
        return try await sessionAPI.archive(sessionIds: sessionIds).sessions
    }

    func unarchive(sessionIds: [V2SessionID]) async throws -> [V2SessionMeta] {
        try validateSessionIds(sessionIds)
        return try await sessionAPI.unarchive(sessionIds: sessionIds).sessions
    }

    private func validateSessionIds(_ sessionIds: [V2SessionID]) throws {
        if sessionIds.isEmpty {
            throw V2BusinessError.emptySessionSelection
        }
        if sessionIds.count > 200 { throw V2BusinessError.tooManySessions }
    }
}
