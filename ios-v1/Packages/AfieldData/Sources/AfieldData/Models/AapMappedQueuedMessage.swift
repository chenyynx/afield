import Foundation

/// One server-side queued prompt mapped onto the v2 message content shape the
/// frozen queue UI renders. The app mirrors these rows into its send queue as
/// non-drainable, server-owned entries; identity comes from the AAP queue id.
public struct AapMappedQueuedMessage: Codable, Hashable, Sendable, Identifiable {
    /// Marker carried on every mapped AAP queue row. The app keeps server-owned
    /// rows out of local persistence and local send semantics by this origin.
    public static let serverOrigin = "server"

    public let id: String
    public let clientMsgID: String?
    /// v2 message content (`kind`, `format`, `text`, `attachments`, `parts`,
    /// `command`) produced by the same mapping helper as timeline user rows.
    public let content: JSONValue
    public let createdAt: String
    public let origin: String

    public init(
        id: String,
        clientMsgID: String? = nil,
        content: JSONValue,
        createdAt: String,
        origin: String = "server"
    ) {
        self.id = id
        self.clientMsgID = clientMsgID
        self.content = content
        self.createdAt = createdAt
        self.origin = origin
    }
}
