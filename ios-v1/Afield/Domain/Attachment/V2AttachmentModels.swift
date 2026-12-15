import Foundation
import AfieldData

nonisolated struct V2AttachmentReference: Codable, Identifiable, Hashable, Sendable {
    let fileId: V2AttachmentID
    let sessionId: V2SessionID
    let name: String
    let mediaType: String
    let size: Int
    /// Original image pixel dimensions, EXIF orientation corrected. Optional:
    /// older servers omit them and non-image attachments may never have them.
    var width: Int? = nil
    var height: Int? = nil
    let sha256: String
    let createdAt: String
    let downloadUrl: String
    let openUrl: String
    /// Device-local attachment path for v1 AAP uploads (`save_attachment` or
    /// the Drive fetch). Empty legacy references leave this nil.
    var path: String? = nil

    var id: V2AttachmentID { fileId }
}

nonisolated struct V2AttachmentDownload: Decodable, Hashable {
    let fileId: V2AttachmentID
    let sessionId: V2SessionID
    let path: String
    let name: String
    let size: Int
    let sha256: String
    let contentBase64: String
    let createdAt: String
    let serverTime: String
}

extension V2AttachmentContent {
    /// Original image pixel dimensions reported by the server (`width`/`height`
    /// in the attachment payload, EXIF orientation corrected) — never a display
    /// size; each surface maps them to its own clamped layout. Only positive
    /// whole numbers qualify; anything else falls back to local decoding.
    var serverPixelSize: CGSize? {
        guard let width = raw["width"]?.v2PositivePixelValue,
              let height = raw["height"]?.v2PositivePixelValue else { return nil }
        return CGSize(width: CGFloat(width), height: CGFloat(height))
    }
}

nonisolated struct V2AttachmentUploadResponse: Decodable, Hashable {
    let attachments: [V2AttachmentReference]
    let serverTime: String
}

/// create-and-start returns timeline attachment metadata, not the upload DTO.
nonisolated struct V2CreatedAttachment: Codable, Hashable, Sendable {
    let fileId: String
    let name: String
    let mediaType: String
    let size: Int
    let sha256: String
    /// Present for v1 AAP uploads: the path of the bytes on the device.
    var path: String? = nil

    func reference(sessionID: String) -> V2AttachmentReference {
        if let path {
            return .init(fileId: path, sessionId: sessionID, name: name, mediaType: mediaType, size: size,
                sha256: sha256, createdAt: "", downloadUrl: "", openUrl: "", path: path)
        }
        // These are the same session-scoped routes returned by the upload API.
        let path = "/api/v2/sessions/" + sessionID.v2URLPathComponentEncoded + "/attachments/" + fileId.v2URLPathComponentEncoded
        return .init(fileId: fileId, sessionId: sessionID, name: name, mediaType: mediaType, size: size,
            sha256: sha256, createdAt: "", downloadUrl: path, openUrl: path + "/open")
    }
}
