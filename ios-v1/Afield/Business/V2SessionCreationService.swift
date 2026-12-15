import Foundation

struct V2SessionCreationService {
    let sessionAPI: any V2SessionAPIProtocol
    /// AAP bridge for v1 session creation; nil keeps the legacy `/api/v2` path.
    var aap: AapSessionService? = nil

    /// Encodes initial attachments inline because no session-scoped upload resource exists before creation.
    func createAndStart(
        connectorId: V2ConnectorID,
        projectId: String,
        runtime: V2RuntimeID,
        runtimeId: V2RuntimeID? = nil,
        title: String?,
        cwd: String?,
        content: String,
        selections: [V2RuntimeSelectionScope: V2SelectionID],
        attachments: [V2LocalAttachment],
        clientMessageId: String
    ) async throws -> V2SessionCreateResponse {
        let normalizedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedContent.isEmpty, attachments.isEmpty {
            throw V2BusinessError.emptyMessage
        }
        if attachments.count > 10 {
            throw V2BusinessError.tooManyAttachments(maximum: 10)
        }
        for attachment in attachments where attachment.data.isEmpty {
            throw V2BusinessError.emptyAttachment(name: attachment.name)
        }
        if let aap {
            return try await aap.createAndStart(
                connectorId: connectorId,
                projectId: projectId,
                agent: runtime,
                title: title,
                cwd: cwd,
                content: normalizedContent,
                selections: selections,
                attachments: attachments,
                clientMessageId: clientMessageId
            )
        }
        let inlineAttachments = try attachments.map { attachment in
            if attachment.data.isEmpty {
                throw V2BusinessError.emptyAttachment(name: attachment.name)
            }
            return V2InlineAttachment(
                fileId: attachment.fileId,
                name: attachment.name,
                mediaType: attachment.mediaType,
                size: attachment.data.count,
                width: attachment.pixelWidth,
                height: attachment.pixelHeight,
                sha256: attachment.sha256,
                contentBase64: attachment.data.base64EncodedString()
            )
        }
        return try await sessionAPI.createAndStartSession(
            request: V2SessionCreateAndStartRequest(
                connectorId: connectorId,
                projectId: projectId,
                runtime: runtime,
                runtimeId: runtimeId,
                title: title,
                cwd: cwd,
                content: normalizedContent,
                selections: selections,
                attachments: inlineAttachments,
                clientMessageId: clientMessageId
            )
        )
    }

    func bindExisting(
        connectorId: V2ConnectorID,
        projectId: String,
        runtime: V2RuntimeID,
        runtimeId: V2RuntimeID? = nil,
        externalSessionId: String,
        title: String?,
        cwd: String?,
        selections: [V2RuntimeSelectionScope: V2SelectionID]
    ) async throws -> V2SessionCreateResponse {
        if aap != nil {
            throw V2ClientFailure(kind: .rejected, message: String(localized: "当前版本不支持绑定已有会话。"))
        }
        return try await sessionAPI.createSession(
            request: V2SessionCreateRequest(
                connectorId: connectorId,
                projectId: projectId,
                runtime: runtime,
                runtimeId: runtimeId,
                externalSessionId: externalSessionId,
                title: title,
                cwd: cwd,
                selections: selections
            )
        )
    }
}
