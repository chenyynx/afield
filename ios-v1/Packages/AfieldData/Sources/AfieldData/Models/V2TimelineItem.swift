import Foundation

// The wire model for one timeline row. Decoding is deliberately lenient for
// every field EXCEPT the three that anchor a row's identity and order —
// ``id``, ``sessionId`` and ``orderSeq`` are required and a row missing any of
// them fails to decode (and is dropped by the lossy array reader, never
// retried with a substituted value).
public enum V2TimelineItemType: String, Codable, Hashable, Sendable {
    case turnStart = "turn.start"
    case turnEnd = "turn.end"
    case message
    case reasoning
    case tool
    case fileChange = "file_change"
    case marker
    case artifact
    case attachment
    case system
    case unknown
}

public enum V2TimelineItemStatus: String, Codable, Hashable, Sendable {
    case pending
    case running
    case waitingApproval = "waiting_approval"
    case done
    case failed
    case cancelled
    case interrupted
    case hidden
    case unknown
}

public enum V2MessageRole: String, Codable, Hashable, Sendable {
    case user
    case assistant
    case system
    case tool
    case unknown
}

public struct V2TimelineItem: Decodable, Identifiable, Hashable, Sendable {
    /// Preserve extension fields and unknown wire kinds for diagnostic exports.
    public let raw: JSONValue
    public let id: V2TimelineItemID
    public let sessionId: V2SessionID
    public let turnId: V2TurnID?
    public let type: V2TimelineItemType
    public let status: V2TimelineItemStatus
    public let role: V2MessageRole?
    public let content: V2TimelineItemContent
    public let source: JSONValue
    public let orderSeq: Int
    public let revision: Int
    public let contentHash: String
    public let updatedSeq: Int
    public let createdAt: String
    public let updatedAt: String
    public let completedAt: String?
    /// Chat text for this item version: the message body without attachment
    /// markers, or the joined reasoning summaries. Derived once per decode so
    /// presentation ticks never rescan every reply.
    public let displayText: String

    enum CodingKeys: String, CodingKey {
        case id
        case sessionId
        case turnId
        case type
        case status
        case role
        case content
        case source
        case orderSeq
        case revision
        case contentHash
        case updatedSeq
        case createdAt
        case updatedAt
        case completedAt
    }

    public init(from decoder: Decoder) throws {
        try self.init(json: JSONValue(from: decoder))
    }

    /// Builds an item from an already parsed wire tree. `content` and `source`
    /// share that tree's storage; nothing is re-encoded or parsed twice.
    public init(json raw: JSONValue) throws {
        guard case .object = raw else {
            throw DecodingError.typeMismatch(Self.self, .init(codingPath: [], debugDescription: "Timeline item must be an object."))
        }
        func required(_ key: CodingKeys) throws -> String {
            guard let value = raw[key.rawValue]?.stringValue else {
                throw DecodingError.keyNotFound(key, .init(codingPath: [], debugDescription: "Missing '\(key.rawValue)' in timeline item."))
            }
            return value
        }
        self.raw = raw
        id = try required(.id)
        sessionId = try required(.sessionId)
        turnId = TimelineText.first(raw["source"]?["turnId"], raw["turnId"])
        type = raw["type"]?.stringValue.flatMap(V2TimelineItemType.init(rawValue:)) ?? .unknown
        status = raw["status"]?.stringValue.flatMap(V2TimelineItemStatus.init(rawValue:)) ?? .unknown
        role = raw["role"]?.stringValue.map { V2MessageRole(rawValue: $0) ?? .unknown }
        let rawContent = raw["content"].flatMap { $0 == .null ? nil : $0 } ?? .object([:])
        content = V2TimelineItemContent(type: type, rawContent: rawContent)
        source = raw["source"].flatMap { $0 == .null ? nil : $0 } ?? .object([:])
        // Required, never approximated: a row without orderSeq fails to decode
        // and the lossy array reader drops it instead of placing it wrong.
        guard let orderSeqValue = raw["orderSeq"]?.intValue else {
            throw DecodingError.keyNotFound(CodingKeys.orderSeq, .init(codingPath: [],
                debugDescription: "Missing 'orderSeq' in timeline item."))
        }
        orderSeq = orderSeqValue
        revision = raw["revision"]?.intValue ?? 1
        contentHash = raw["contentHash"]?.stringValue ?? ""
        updatedSeq = raw["updatedSeq"]?.intValue ?? 0
        createdAt = raw["createdAt"]?.stringValue ?? ""
        updatedAt = raw["updatedAt"]?.stringValue ?? createdAt
        completedAt = raw["completedAt"]?.stringValue
        let reasoning = type == .reasoning || type == .system && rawContent["kind"] == .string("reasoning")
        switch content {
        case let .message(value): displayText = TimelineText.message(value.text)
        case let .reasoning(value): displayText = TimelineText.reasoning(value.raw)
        case let .marker(value): displayText = reasoning ? TimelineText.reasoning(value.raw) : ""
        default: displayText = ""
        }
    }

    /// Identity fields reject a changed item before any tree walk. Unchanged
    /// items carried between projections share their wire tree's storage, so
    /// the final `raw` comparison is an identity check rather than a deep walk.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.revision == rhs.revision && lhs.updatedSeq == rhs.updatedSeq
            && lhs.contentHash == rhs.contentHash && lhs.status == rhs.status && lhs.orderSeq == rhs.orderSeq
            && lhs.raw == rhs.raw
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(revision)
        hasher.combine(updatedSeq)
        hasher.combine(contentHash)
    }

    /// The projection's single ordering rule for two versions of one row: a
    /// newer revision wins, and an equal revision is broken by the newer durable
    /// sequence.
    public func supersedes(_ other: V2TimelineItem) -> Bool {
        revision > other.revision || (revision == other.revision && updatedSeq >= other.updatedSeq)
    }

    /// Whether this row is the server's summary of a large tool payload
    /// (`deferActivity` window read).
    public var isDeferred: Bool { raw["content"]?["deferred"] == .bool(true) }

    /// The per-call usage block in this item's content, wherever the
    /// connector attached it.
    public var usage: V2MessageUsage? { content.raw["usage"].flatMap(V2MessageUsage.init(rawValue:)) }
}

public enum V2TimelineItemContent: Hashable, Sendable {
    case message(V2MessageContent)
    case reasoning(V2ReasoningContent)
    case tool(V2ToolContent)
    case fileChange(V2FileChangeContent)
    case marker(V2MarkerContent)
    case artifact(V2ArtifactContent)
    case attachment(V2AttachmentContent)
    case unknown(JSONValue)

    public init(type: V2TimelineItemType, rawContent: JSONValue) {
        switch type {
        case .turnStart, .turnEnd, .system:
            self = .marker(V2MarkerContent(rawContent: rawContent))
        case .message:
            self = .message(V2MessageContent(rawContent: rawContent))
        case .reasoning:
            self = .reasoning(V2ReasoningContent(rawContent: rawContent))
        case .tool:
            self = .tool(V2ToolContent(rawContent: rawContent))
        case .fileChange:
            self = .fileChange(V2FileChangeContent(rawContent: rawContent))
        case .marker:
            self = .marker(V2MarkerContent(rawContent: rawContent))
        case .artifact:
            self = .artifact(V2ArtifactContent(rawContent: rawContent))
        case .attachment:
            self = .attachment(V2AttachmentContent(rawContent: rawContent))
        case .unknown:
            self = .unknown(rawContent)
        }
    }

    /// The raw wire content of whichever carrier kind this is — the shared
    /// source for fields the connector may stamp on any item kind.
    public var raw: JSONValue {
        switch self {
        case let .message(value): value.raw
        case let .reasoning(value): value.raw
        case let .tool(value): value.raw
        case let .fileChange(value): value.raw
        case let .marker(value): value.raw
        case let .artifact(value): value.raw
        case let .attachment(value): value.raw
        case let .unknown(value): value
        }
    }
}

public struct V2AttachmentContent: Hashable, Sendable {
    public let fileId: V2AttachmentID?
    public let name: String?
    public let mediaType: String?
    public let size: Int?
    public let openUrl: String?
    public let downloadUrl: String?
    public let raw: JSONValue

    public init(rawContent: JSONValue) {
        fileId = rawContent["fileId"]?.stringValue ?? rawContent["id"]?.stringValue
        name = rawContent["name"]?.stringValue
        mediaType = rawContent["mediaType"]?.stringValue ?? rawContent["mimeType"]?.stringValue
        size = rawContent["size"]?.v2IntValue
        openUrl = rawContent["openUrl"]?.stringValue
        downloadUrl = rawContent["downloadUrl"]?.stringValue
        raw = rawContent
    }
}

public struct V2MessageContent: Hashable, Sendable {
    public let text: String
    public let format: String?
    public let attachments: [V2AttachmentContent]
    public let raw: JSONValue

    public init(rawContent: JSONValue) {
        text = ["text", "content", "message", "rawText"].compactMap { rawContent[$0]?.stringValue }.first { !$0.isEmpty } ?? ""
        format = rawContent["format"]?.stringValue
        attachments = rawContent["attachments"]?.arrayValue?.map(V2AttachmentContent.init(rawContent:)) ?? []
        raw = rawContent
    }

    public init(text: String, format: String? = nil, attachments: [V2AttachmentContent] = [], raw: JSONValue) {
        self.text = text
        self.format = format
        self.attachments = attachments
        self.raw = raw
    }

    /// The usage block, when this message carries one — other runtimes and
    /// pre-feature history omit it.
    public var usage: V2MessageUsage? { raw["usage"].flatMap(V2MessageUsage.init(rawValue:)) }
}

/// Per-API-call token usage the connector attaches to a timeline item's
/// content (context-usage-ring §1.1): camelCase counters, not a turn total.
/// The engine's self-reported `model` and `contextWindow` ride along when the
/// connector knows them (§8 v1), so the ring's window travels with the
/// measurement that produced it instead of being inferred from the session's
/// nominal catalog entry.
public struct V2MessageUsage: Hashable, Sendable {
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheReadTokens: Int
    public let cacheCreationTokens: Int
    /// The engine's self-reported model id — nil when unreported.
    public let model: String?
    /// The engine's self-reported context window — nil when unreported.
    public let contextWindow: Int?

    public init(inputTokens: Int, outputTokens: Int, cacheReadTokens: Int, cacheCreationTokens: Int,
         model: String? = nil, contextWindow: Int? = nil) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheCreationTokens = cacheCreationTokens
        self.model = model
        self.contextWindow = contextWindow
    }

    public var contextTokens: Int { inputTokens + outputTokens + cacheReadTokens + cacheCreationTokens }

    /// A missing sub-key reads 0 (the wire omits absent counters); a present
    /// value that is not a whole number invalidates the whole object, so a
    /// malformed frame never shows a partly-guessed count. The key name
    /// `usage` is not ours alone — an agent-call card carries subagent totals
    /// (`tokens` / `toolCalls` / `durationMs`) under it — so the object must
    /// hold at least one of this shape's counters; anything else is rejected
    /// rather than read as a zeroed context. The engine-stamped `model` and
    /// `contextWindow` neither satisfy that gate nor break it: a missing or
    /// malformed value reads nil for that field alone, counters intact.
    public init?(rawValue: JSONValue) {
        guard let object = rawValue.objectValue else { return nil }
        let knownKeys = ["inputTokens", "outputTokens", "cacheReadTokens", "cacheCreationTokens"]
        guard knownKeys.contains(where: { object[$0] != nil }) else { return nil }
        func count(_ key: String) -> Int? {
            guard let value = object[key] else { return 0 }
            return value.intValue
        }
        guard let inputTokens = count("inputTokens"), let outputTokens = count("outputTokens"),
              let cacheReadTokens = count("cacheReadTokens"), let cacheCreationTokens = count("cacheCreationTokens")
        else { return nil }
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheCreationTokens = cacheCreationTokens
        // Strict `.string` — an empty id names no model.
        if case let .string(value)? = object["model"], !value.isEmpty {
            model = value
        } else {
            model = nil
        }
        contextWindow = object["contextWindow"]?.intValue
    }
}

public struct V2ReasoningContent: Hashable, Sendable {
    public let text: String
    public let summary: String?
    public let raw: JSONValue

    public init(rawContent: JSONValue) {
        text = rawContent["text"]?.stringValue ?? ""
        summary = rawContent["summary"]?.stringValue
        raw = rawContent
    }
}

public struct V2ToolContent: Hashable, Sendable {
    public let name: String?
    public let input: JSONValue?
    public let output: JSONValue?
    public let raw: JSONValue

    public init(rawContent: JSONValue) {
        name = rawContent["name"]?.stringValue ?? rawContent["toolName"]?.stringValue
        input = rawContent["input"]
        output = rawContent["output"]
        raw = rawContent
    }
}

public struct V2FileChangeContent: Hashable, Sendable {
    public let path: String?
    public let action: String?
    public let patch: String?
    public let changes: [JSONValue]
    public let raw: JSONValue

    public init(rawContent: JSONValue) {
        path = rawContent["path"]?.stringValue
        action = rawContent["action"]?.stringValue
        patch = rawContent["patch"]?.stringValue
        changes = rawContent["changes"]?.arrayValue ?? []
        raw = rawContent
    }
}

public struct V2MarkerContent: Hashable, Sendable {
    public let title: String
    public let subtitle: String?
    public let variant: String?
    public let raw: JSONValue

    public init(rawContent: JSONValue) {
        title = rawContent["title"]?.stringValue ?? rawContent["text"]?.stringValue ?? "Event"
        subtitle = rawContent["subtitle"]?.stringValue ?? rawContent["description"]?.stringValue
        variant = rawContent["variant"]?.stringValue
        raw = rawContent
    }
}

public struct V2ArtifactContent: Hashable, Sendable {
    public let title: String?
    public let mediaType: String?
    public let url: String?
    public let raw: JSONValue

    public init(rawContent: JSONValue) {
        title = rawContent["title"]?.stringValue ?? rawContent["name"]?.stringValue
        mediaType = rawContent["mediaType"]?.stringValue ?? rawContent["mimeType"]?.stringValue
        url = rawContent["url"]?.stringValue ?? rawContent["openUrl"]?.stringValue
        raw = rawContent
    }
}
