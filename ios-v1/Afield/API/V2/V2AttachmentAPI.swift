import Foundation

protocol V2AttachmentAPIProtocol {
    func upload(sessionId: V2SessionID, files: [HTTPUploadFile]) async throws -> V2AttachmentUploadResponse
    func download(sessionId: V2SessionID, fileId: V2AttachmentID) async throws -> V2AttachmentDownload
}

struct V2AttachmentAPI: V2AttachmentAPIProtocol {
    let transport: any HTTPTransport

    func upload(
        sessionId: V2SessionID,
        files: [HTTPUploadFile]
    ) async throws -> V2AttachmentUploadResponse {
        let request = HTTPUploadRequest<V2AttachmentUploadResponse>(
            path: "/sessions/\(sessionId.v2URLPathComponentEncoded)/attachments",
            files: files
        )
        return try await transport.upload(request)
    }

    func download(sessionId: V2SessionID, fileId: V2AttachmentID) async throws -> V2AttachmentDownload {
        let request = HTTPRequest<EmptyRequestBody, V2AttachmentDownload>(
            method: .get,
            path: "/sessions/\(sessionId.v2URLPathComponentEncoded)/attachments/\(fileId.v2URLPathComponentEncoded)"
        )
        // The response is the whole file base64-inlined (up to ~33 MiB for a
        // 25 MiB attachment), so it belongs on the transfer session; the
        // interactive 90s resource ceiling kills slow-link downloads and the
        // read retry then starts over from byte zero.
        return try await transport.sendTransfer(request)
    }
}
