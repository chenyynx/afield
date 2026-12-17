import AfieldClientCore
import Foundation
import AfieldData
import MeshCall

struct V2SessionDetailService {
    let sessionAPI: any V2SessionAPIProtocol
    let runtimeAPI: any V2RuntimeAPIProtocol
    let realtimeAPI: any V2RealtimeAPIProtocol
    /// AAP-backed session bridge. Nil keeps the legacy `/api/v2` path intact
    /// (tests/fallback); the signed-in v1 client supplies it.
    let aap: AapSessionService?
    /// Changes data over the v1 `afield.v1.Device` tunnel (M2 #10). Nil keeps
    /// the legacy `/api/v2` changes path (tests/fallback).
    let changesV1: ChangesV1Service?

    init(
        sessionAPI: any V2SessionAPIProtocol,
        runtimeAPI: any V2RuntimeAPIProtocol,
        realtimeAPI: any V2RealtimeAPIProtocol,
        aap: AapSessionService? = nil,
        changesV1: ChangesV1Service? = nil
    ) {
        self.sessionAPI = sessionAPI
        self.runtimeAPI = runtimeAPI
        self.realtimeAPI = realtimeAPI
        self.aap = aap
        self.changesV1 = changesV1
    }

    /// The visible timeline is opt-in to main-agent rows only: a latest window
    /// made entirely of SubAgent child rows would render blank (L2.1). The
    /// parameter stays explicit so a caller that needs the raw window can say so.
    func load(
        sessionId: V2SessionID,
        itemLimit: Int = 100,
        excludeAgentChildren: Bool = true,
        deferActivity: Bool = true
    ) async throws -> V2SessionSnapshot {
        try validatePageSize(itemLimit)
        if let aap {
            return try await aap.loadSnapshot(sessionID: sessionId)
        }
        return try await sessionAPI.snapshot(
            sessionId: sessionId,
            limit: itemLimit,
            excludeAgentChildren: excludeAgentChildren,
            deferActivity: deferActivity
        )
    }

    /// Raw-snapshot seed for offline/cold-open restore (G1 offline content
    /// owner). Nil when no cached snapshot exists for the session.
    func cachedSnapshot(sessionId: V2SessionID) async -> AapOfflineSnapshot? {
        guard let aap else { return nil }
        return await aap.offlineSnapshot(sessionID: sessionId)
    }

    /// The workspace's branch diff for the Changes sheet. Unwraps the RPC
    /// envelope once, so every caller sees either a payload or an error.
    ///
    /// AAP sessions read changes from the connector over the v1 device tunnel
    /// (`get_changes`); the legacy `/api/v2` route is never used for them.
    func changes(
        sessionId: V2SessionID,
        query: V2SessionChangesQuery = .branchDefault,
        connectorID: V2ConnectorID? = nil
    ) async throws -> V2SessionChanges {
        if aap != nil {
            guard let changesV1, let connectorID, !connectorID.isEmpty else {
                throw SessionChangesUnavailable()
            }
            do {
                return try await changesV1.changes(connectorId: connectorID, sessionId: sessionId, query: query)
            } catch {
                throw Self.changesV1Error(error, query: query)
            }
        }
        let response: V2SessionChangesResponse
        do {
            response = try await sessionAPI.sessionChanges(
                sessionId: sessionId,
                query: query
            )
        } catch let error as HTTPError where error.statusCode == 404 {
            throw Self.changesNotFound(error, query: query)
        }
        if let error = response.error, !response.ok { throw error }
        guard response.ok, let result = response.result else {
            throw SessionChangesUnavailable()
        }
        return result
    }

    /// A failed v1 changes read: an old connector without the RPC says the
    /// page is unavailable; a `scope=turn` read of a turn the connector no
    /// longer holds says that turn is gone; any other error keeps its message.
    static func changesV1Error(_ error: Error, query: V2SessionChangesQuery? = nil) -> any Error {
        if let mesh = error as? MeshCallError {
            if mesh.code == .methodNotFound {
                return SessionChangesUnavailable()
            }
            if mesh.code == ErrorCode("not_found"), query?.scope == "turn",
               mesh.message.localizedCaseInsensitiveContains("turn not found") {
                return SessionTurnChangesGone()
            }
            return V2RuntimeError(code: mesh.code.rawValue, message: mesh.message)
        }
        return error
    }

    /// What a 404 from the changes endpoint means to the sheet.
    ///
    /// Only the server's `turn not found` on a `scope=turn` read is "that
    /// turn is gone"; any other 404 (a deleted session's `session not
    /// found`, a server that predates the endpoint) keeps the original
    /// reading, so a missing session is never shown as an aged-out turn.
    static func changesNotFound(_ error: HTTPError, query: V2SessionChangesQuery) -> any Error {
        if query.scope == "turn", Self.serverDetail(error) == "turn not found" {
            return SessionTurnChangesGone()
        }
        // A server that predates the endpoint answers 404; say so instead
        // of surfacing a bare "Not Found".
        return SessionChangesUnavailable()
    }

    /// FastAPI's `{"detail": "<text>"}`; the decoded message when the detail
    /// is not a plain string.
    private static func serverDetail(_ error: HTTPError) -> String? {
        guard case let .server(_, message, detail) = error else { return nil }
        return detail?.stringValue ?? message
    }

    /// The scope menu's data. Every way of not having it — a server or
    /// connector that predates it, a failed read — is `.unsupported`: the
    /// menu is an enhancement, never a reason to fail the sheet.
    func changeScopes(sessionId: V2SessionID, connectorID: V2ConnectorID? = nil) async -> V2SessionChangeScopes {
        if aap != nil {
            guard let changesV1, let connectorID, !connectorID.isEmpty else { return .unsupported }
            return await changesV1.scopes(connectorId: connectorID, sessionId: sessionId)
        }
        do {
            let response = try await sessionAPI.sessionChangeScopes(sessionId: sessionId)
            guard response.ok, let result = response.result else { return .unsupported }
            return result
        } catch {
            return .unsupported
        }
    }

    func loadOlderItems(
        sessionId: V2SessionID,
        beforeOrderSeq: Int,
        limit: Int = 100,
        excludeAgentChildren: Bool = true,
        deferActivity: Bool = true
    ) async throws -> V2SessionTimelinePage {
        try validatePageSize(limit)
        if let aap {
            // The v2 `limit` counts rows; AAP history pages are bounded by
            // whole turns. v3's page is `HISTORY_PAGE_MAX_TURNS` (10), capped
            // at 25 — not a row-count conversion.
            return try await aap.loadOlder(
                sessionID: sessionId,
                beforeOrderSeq: beforeOrderSeq,
                maxTurns: AapSessionService.historyPageMaxTurns
            )
        }
        return try await sessionAPI.timelineHistory(
            sessionId: sessionId,
            beforeOrderSeq: beforeOrderSeq,
            limit: limit,
            excludeAgentChildren: excludeAgentChildren,
            deferActivity: deferActivity
        )
    }

    /// `pageBy=turn` history read; see `V2SessionAPIProtocol.timelineHistoryByTurn`.
    func loadOlderTurns(
        sessionId: V2SessionID,
        beforeOrderSeq: Int,
        turns: Int,
        fallbackLimit: Int
    ) async throws -> V2SessionTimelinePage {
        try validatePageSize(fallbackLimit)
        if let aap {
            return try await aap.loadOlder(
                sessionID: sessionId,
                beforeOrderSeq: beforeOrderSeq,
                maxTurns: turns
            )
        }
        return try await sessionAPI.timelineHistoryByTurn(
            sessionId: sessionId, beforeOrderSeq: beforeOrderSeq,
            turns: turns, fallbackLimit: fallbackLimit)
    }

    func latestItems(
        sessionId: V2SessionID,
        limit: Int = 100,
        excludeAgentChildren: Bool = true,
        deferActivity: Bool = true
    ) async throws -> V2SessionTimelinePage {
        try validatePageSize(limit)
        if let aap {
            return try await aap.latestPage(sessionID: sessionId, limit: limit)
        }
        return try await sessionAPI.latestTimeline(
            sessionId: sessionId,
            limit: limit,
            excludeAgentChildren: excludeAgentChildren,
            deferActivity: deferActivity
        )
    }

    /// One row's complete payload, for replacing a deferred summary in place.
    /// The caller owns the placement rules; this only performs the read.
    func timelineItem(sessionId: V2SessionID, itemId: V2TimelineItemID) async throws -> V2TimelineItem {
        if let aap {
            return try await aap.timelineItem(sessionID: sessionId, itemID: itemId)
        }
        return try await sessionAPI.timelineItem(sessionId: sessionId, itemId: itemId)
    }

    /// C3: one card's child rows for the SubAgent panel. Only asked for when
    /// the window itself was read main-only; a 422 from an older server is
    /// left for the caller to treat as "unsupported".
    func childrenItems(
        sessionId: V2SessionID,
        parentItemId: String,
        beforeOrderSeq: Int? = nil,
        limit: Int = 100
    ) async throws -> V2SessionTimelinePage {
        try validatePageSize(limit)
        if let aap {
            return try await aap.childrenPage(
                sessionID: sessionId,
                parentItemID: parentItemId,
                beforeOrderSeq: beforeOrderSeq,
                limit: limit
            )
        }
        return try await sessionAPI.timelineChildren(
            sessionId: sessionId,
            parentItemId: parentItemId,
            beforeOrderSeq: beforeOrderSeq,
            limit: limit
        )
    }

    func refreshRuntimeState(sessionId: V2SessionID) async throws -> V2RuntimeState {
        if let aap {
            return try await aap.runtimeState(sessionID: sessionId)
        }
        return try await runtimeAPI.state(sessionId: sessionId).state
    }

    func sendMessage(
        sessionId: V2SessionID,
        content: String,
        attachmentIds: [V2AttachmentID],
        clientMessageId: String
    ) async throws -> V2RuntimeActionResponse {
        let normalizedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if attachmentIds.count > 10 { throw V2BusinessError.tooManyAttachments(maximum: 10) }
        if normalizedContent.isEmpty, attachmentIds.isEmpty {
            throw V2BusinessError.emptyMessage
        }
        if let aap {
            return try await aap.sendMessage(
                sessionID: sessionId,
                content: normalizedContent,
                attachmentIDs: attachmentIds,
                clientMessageID: clientMessageId,
                delivery: .auto
            )
        }
        return try await runtimeAPI.sendMessage(
            sessionId: sessionId,
            request: V2RuntimeMessageSendRequest(
                content: normalizedContent,
                attachments: attachmentIds.map { V2AttachmentSendReference(fileId: $0) },
                clientMessageId: clientMessageId
            )
        ).requireSuccess()
    }

    func steer(
        sessionId: V2SessionID,
        content: String,
        attachmentIds: [V2AttachmentID],
        clientMessageId: String
    ) async throws -> V2RuntimeActionResponse {
        let normalizedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if attachmentIds.count > 10 { throw V2BusinessError.tooManyAttachments(maximum: 10) }
        if normalizedContent.isEmpty, attachmentIds.isEmpty {
            throw V2BusinessError.emptyMessage
        }
        if let aap {
            return try await aap.sendMessage(
                sessionID: sessionId,
                content: normalizedContent,
                attachmentIDs: attachmentIds,
                clientMessageID: clientMessageId,
                delivery: .steer
            )
        }
        return try await runtimeAPI.steer(
            sessionId: sessionId,
            request: V2RuntimeSteerRequest(
                content: normalizedContent,
                attachments: attachmentIds.map { V2AttachmentSendReference(fileId: $0) },
                clientMessageId: clientMessageId
            )
        ).requireSuccess()
    }

    func interrupt(sessionId: V2SessionID, preserveBackground: Bool = false) async throws -> V2RuntimeActionResponse {
        if let aap {
            return try await aap.interrupt(sessionID: sessionId)
        }
        return try await runtimeAPI.interrupt(sessionId: sessionId, preserveBackground: preserveBackground).requireSuccess()
    }

    /// Stops one SubAgent task (§A3). The result's `stopped` flag is not an
    /// error path: an unknown task id is a fact (the card converges from its
    /// own events), not a failure to surface.
    func stopSubagent(sessionId: V2SessionID, taskId: String) async throws -> V2RuntimeActionResponse {
        if let aap {
            return try await aap.stopSubagent(sessionID: sessionId, taskID: taskId)
        }
        return try await runtimeAPI.stopSubagent(sessionId: sessionId, taskId: taskId).requireSuccess()
    }

    func updateSelection(
        sessionId: V2SessionID,
        scope: V2RuntimeSelectionScope,
        selectionId: V2SelectionID?
    ) async throws -> V2RuntimeState? {
        if let aap {
            return try await aap.setSelection(
                sessionID: sessionId,
                scope: scope,
                selectionID: selectionId
            )
        }
        let response = try await runtimeAPI.updateSelections(
            sessionId: sessionId,
            request: V2RuntimeSelectionUpdateRequest(selections: [scope: selectionId])
        )
        guard response.ok else {
            throw V2RuntimeError(code: response.connectorResult?["error"]?["code"]?.stringValue,
                message: response.connectorResult?["error"]?["message"]?.stringValue ?? String(localized: "The runtime did not accept this selection."))
        }
        return response.state
    }

    /// Opens the session push channel after obtaining a single-use ticket.
    func updates(
        sessionId: V2SessionID,
        clientId: String
    ) async throws -> AsyncThrowingStream<V2SessionEvent, Error> {
        if let aap {
            return try await aap.updates(sessionID: sessionId, clientId: clientId)
        }
        let ticket = try await realtimeAPI.ticket(clientId: clientId, scope: .session(sessionId))
        return try realtimeAPI.sessionEvents(sessionId: sessionId, ticket: ticket.ticket)
    }

    func recover(
        sessionId: V2SessionID,
        after cursor: String
    ) async throws -> V2EventRecoveryResponse {
        if let aap {
            return try await aap.recover(sessionID: sessionId, after: cursor)
        }
        return try await realtimeAPI.recover(sessionId: sessionId, after: cursor)
    }

    func setTakeover(sessionId: V2SessionID, enabled: Bool) async throws -> V2SessionMeta {
        if aap != nil {
            throw V2ClientFailure(kind: .rejected, message: String(localized: "此会话不支持接管切换。"))
        }
        return try await sessionAPI.setTakeover(sessionId: sessionId, enabled: enabled).session
    }

    func sync(sessionId: V2SessionID) async throws -> V2RuntimeActionResponse {
        if let aap {
            _ = try await aap.loadSnapshot(sessionID: sessionId, trackQueued: false)
            return V2RuntimeActionResponse(ok: true, result: nil, error: nil)
        }
        return try await sessionAPI.sync(sessionId: sessionId).requireSuccess()
    }

    func cancelQueued(sessionId: V2SessionID, queueID: String) async throws {
        guard let aap else {
            throw V2ClientFailure(kind: .rejected, message: String(localized: "此会话不支持取消排队消息。"))
        }
        do {
            try await aap.cancelQueued(sessionID: sessionId, queueID: queueID)
        } catch {
            // The queue id already drained or was cancelled elsewhere: the
            // desired state (not queued) holds, so the cancel is a success.
            if QueueCancelOutcome.meansAlreadyGone(error) { return }
            throw error
        }
    }

    func promoteQueued(
        sessionId: V2SessionID,
        queueID: String,
        mode: AapPromoteMode
    ) async throws -> AAPSendResult {
        guard let aap else {
            throw V2ClientFailure(kind: .rejected, message: String(localized: "此会话不支持提前发送排队消息。"))
        }
        return try await aap.promoteQueued(sessionID: sessionId, queueID: queueID, mode: mode)
    }

    func rename(sessionId: V2SessionID, title: String) async throws -> V2SessionMeta {
        guard let aap else {
            throw V2ClientFailure(kind: .rejected, message: String(localized: "此会话不支持重命名。"))
        }
        return try await aap.renameSession(sessionID: sessionId, title: title)
    }

    func fork(
        sessionId: V2SessionID,
        uptoTurnID: String? = nil,
        title: String? = nil
    ) async throws -> V2SessionMeta {
        guard let aap else {
            throw V2ClientFailure(kind: .rejected, message: String(localized: "此会话不支持创建分支。"))
        }
        return try await aap.forkSession(sessionID: sessionId, uptoTurnID: uptoTurnID, title: title)
    }

    func rewind(
        sessionId: V2SessionID,
        afterTurnID: String?,
        mode: AapRewindMode? = nil
    ) async throws -> String {
        guard let aap else {
            throw V2ClientFailure(kind: .rejected, message: String(localized: "此会话不支持回退。"))
        }
        return try await aap.rewindSession(sessionID: sessionId, afterTurnID: afterTurnID, mode: mode)
    }

    /// Recovery replays durable data only. Refresh ephemeral runtime facts separately.
    func liveState(sessionId: V2SessionID) async throws -> V2SessionLiveState {
        if let aap {
            return try await aap.liveState(sessionID: sessionId)
        }
        async let state = runtimeAPI.state(sessionId: sessionId)
        async let capabilities = runtimeAPI.capabilities(sessionId: sessionId)
        async let notices = runtimeAPI.notices(sessionId: sessionId)
        return try await V2SessionLiveState(
            state: state.state, capabilities: capabilities.capabilitySet, notices: notices.notices
        )
    }

    /// The runtime state alone. A window restored from disk without one needs
    /// it to judge the cached turn; capabilities and notices still arrive with
    /// the connection's full live read.
    func runtimeState(sessionId: V2SessionID) async throws -> V2RuntimeState {
        if let aap {
            return try await aap.runtimeState(sessionID: sessionId)
        }
        return try await runtimeAPI.state(sessionId: sessionId).state
    }

    /// The runtime's live context-window answer (`summary` for the ring,
    /// `full` for the sheet's per-category pass).
    func contextUsage(
        sessionId: V2SessionID,
        detail: V2ContextUsageDetail
    ) async throws -> V2ContextUsage {
        if let aap {
            return try await aap.contextUsage(sessionID: sessionId, detail: detail)
        }
        return try await runtimeAPI.contextUsage(sessionId: sessionId, detail: detail).usage
    }

    func catalogs(sessionId: V2SessionID, scopes: Set<String>? = nil) async throws -> V2SessionCatalogs {
        if let aap {
            return try await aap.catalogs(sessionID: sessionId, scopes: scopes)
        }
        async let model = scopes?.contains("model") != false
            ? runtimeAPI.modelCatalog(sessionId: sessionId).catalog
            : V2ModelCatalog(runtime: "", revision: 0, models: [])
        async let permission = scopes?.contains("permission") != false
            ? runtimeAPI.permissionCatalog(sessionId: sessionId).catalog
            : V2PermissionCatalog(runtime: "", revision: 0, permissions: [])
        return try await V2SessionCatalogs(model: model, permission: permission)
    }

    private func validatePageSize(_ limit: Int) throws {
        if !(1...500).contains(limit) {
            throw V2BusinessError.invalidPageSize
        }
    }
}
