import Foundation

struct V2AttachmentService {
    let attachmentAPI: any V2AttachmentAPIProtocol
    /// Streams the raw byte route. Kept a separate dependency so existing call
    /// sites (and their stubs) that only upload/download JSON are unaffected;
    /// the image path wires the real transport in production.
    let transport: (any HTTPTransport)?
    /// AAP bridge for v1 uploads (`save_attachment` / Drive transfer); nil
    /// keeps the legacy `/api/v2` upload path intact.
    let aap: AapSessionService?
    /// v1 device file reads for attachment originals stored by device path.
    let deviceFiles: DeviceFilesV1Service?

    /// `transport` defaults to nil so the existing JSON-only call sites and
    /// their stubs keep compiling unchanged; `downloadFile` requires it.
    init(
        attachmentAPI: any V2AttachmentAPIProtocol,
        transport: (any HTTPTransport)? = nil,
        aap: AapSessionService? = nil,
        deviceFiles: DeviceFilesV1Service? = nil
    ) {
        self.attachmentAPI = attachmentAPI
        self.transport = transport
        self.aap = aap
        self.deviceFiles = deviceFiles
    }

    /// Uploads user-selected bytes to the server's session-scoped attachment store.
    func upload(
        sessionId: V2SessionID,
        attachments: [V2LocalAttachment]
    ) async throws -> [V2AttachmentReference] {
        if attachments.isEmpty { throw V2BusinessError.emptyAttachmentSelection }
        if attachments.count > 5 {
            throw V2BusinessError.tooManyAttachments(maximum: 5)
        }
        for attachment in attachments {
            if attachment.data.isEmpty {
                throw V2BusinessError.emptyAttachment(name: attachment.name)
            }
            if attachment.data.count > 25 * 1024 * 1024 { throw V2BusinessError.attachmentTooLarge(name: attachment.name) }
        }
        if let aap {
            var references: [V2AttachmentReference] = []
            for attachment in attachments {
                references.append(try await aap.uploadAttachment(sessionID: sessionId, attachment: attachment))
            }
            return references
        }
        let files = try attachments.map { attachment in
            HTTPUploadFile(
                fieldName: "files",
                fileName: attachment.name,
                mediaType: attachment.mediaType,
                data: attachment.data,
                pixelWidth: attachment.pixelWidth,
                pixelHeight: attachment.pixelHeight
            )
        }
        return try await attachmentAPI.upload(sessionId: sessionId, files: files).attachments
    }

    func download(sessionId: V2SessionID, fileId: V2AttachmentID) async throws -> Data {
        if let aap {
            // AAP attachments live on the owning device; a missing device or
            // path is an explicit failure, never a legacy `/api/v2` fallback.
            guard let deviceFiles else {
                throw V2ClientFailure(kind: .unavailable, message: String(localized: "当前会话不支持下载附件。"))
            }
            guard !fileId.isEmpty else {
                throw V2ClientFailure(kind: .invalidResponse, message: String(localized: "附件路径无效。"))
            }
            guard let deviceID = await aap.connectorID(for: sessionId) else {
                throw V2ClientFailure(kind: .unavailable, message: String(localized: "无法确定会话所在设备，暂时无法下载附件。"))
            }
            return try await deviceFiles.downloadData(connectorId: deviceID, path: fileId)
        }
        let response = try await attachmentAPI.download(sessionId: sessionId, fileId: fileId)
        guard let data = Data(base64Encoded: response.contentBase64) else {
            throw HTTPError.decoding(message: String(localized: "The attachment content is not valid Base64 data."))
        }
        return data
    }

    /// Streams the original bytes to a temporary file over the raw byte route
    /// (`/open`), skipping the base64 JSON envelope the `download` path uses.
    /// The transport applies the same-origin check, bearer token, same-origin
    /// redirect follow and streaming-to-disk that workspace downloads already
    /// use, so a large image never lands in memory whole.
    func downloadFile(openUrl: String) async throws -> URL {
        guard let transport else { throw HTTPError.invalidResponse }
        guard let url = URL(string: openUrl) else {
            throw HTTPError.invalidRequestURL(path: openUrl)
        }
        return try await transport.download(url)
    }
}
