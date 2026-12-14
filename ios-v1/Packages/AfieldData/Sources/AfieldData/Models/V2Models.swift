import Foundation
import MeshCall

// Standalone copies of the v2 client model shapes the AAP mapper targets.
// Derived from ios-v1/Afield/Domain (V2SessionMeta / V2TimelineItem /
// V2SessionTimeline / V2Runtime* / V2ContextUsage) so the mapping layer can be
// built and golden-tested in a Swift package on macOS CI without compiling the
// app target. Slice A consolidates the app onto these definitions.

public typealias V2SessionID = String
public typealias V2ConnectorID = String
public typealias V2RuntimeID = String
public typealias V2TimelineItemID = String
public typealias V2TurnID = String
public typealias V2NoticeID = String
public typealias V2CapabilityID = String
public typealias V2SelectionID = String
public typealias V2AttachmentID = String

extension JSONValue {
    var v2IntValue: Int? {
        guard let value = intValue else { return nil }
        return Int(value)
    }
}

enum TimelineText {
    static func first(_ values: JSONValue?...) -> String? {
        for value in values {
            if let value, case let .string(text) = value, !text.isEmpty { return text }
        }
        return nil
    }

    static func message(_ value: String) -> String {
        guard value.contains("\n\n[") else { return value }
        let ends = ["\n\n[Attached file: ", "\n\n[Failed to load attachment ", "\n\n[Attachments dropped "]
            .compactMap { value.range(of: $0)?.lowerBound }
        return ends.min().map {
            String(value[..<$0]).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        } ?? value
    }

    static func reasoning(_ raw: JSONValue) -> String {
        let summaries = raw["summaries"]?.arrayValue?.compactMap { first($0["text"]) } ?? []
        return summaries.isEmpty
            ? first(raw["rawText"], raw["text"], raw["summary"]) ?? ""
            : summaries.joined(separator: "\n\n")
    }
}

public enum V2ConnectorPresence: String, Sendable, Hashable {
    case online
    case offline
    case unknown
}

public enum V2RuntimeStatus: String, Sendable, Hashable {
    case idle
    case waiting
    case waitingApproval = "waiting_approval"
    case pending
    case running
    case stopping
    case blocked
    case error
    case disconnected
    case unknown

    public var isTurnInFlight: Bool {
        switch self {
        case .running, .pending, .waiting, .waitingApproval, .stopping, .blocked: true
        default: false
        }
    }
}

public struct V2RuntimeSelectionScope: RawRepresentable, Hashable, Sendable, ExpressibleByStringLiteral {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: String) {
        rawValue = value
    }

    public static let model = V2RuntimeSelectionScope(rawValue: "model")
    public static let permission = V2RuntimeSelectionScope(rawValue: "permission")
    public static let effort = V2RuntimeSelectionScope(rawValue: "effort")
}

// MARK: - Session meta

public struct V2SessionMeta: Identifiable, Hashable, Sendable {
    public let id: V2SessionID
    public let connectorId: V2ConnectorID
    public var projectId: String? = nil
    public let runtime: V2RuntimeID
    public var runtimeId: V2RuntimeID? = nil
    public var runtimeType: String? = nil
    public var runtimeName: String? = nil
    public var runtimeTypeDisplayName: String? = nil
    public let externalSessionId: String?
    public let title: String?
    public let cwd: String?
    public var status: V2RuntimeStatus
    public var backgroundTasks: Int? = nil
    public let takeover: Bool
    public let connectorStatus: V2ConnectorPresence
    public let pinned: Bool
    public let pinnedAt: String?
    public let archived: Bool
    public let archivedAt: String?
    public let userArchived: Bool
    public let sourceAvailability: String
    public let sourceAvailabilityReason: String?
    public let sourceAvailabilityUpdatedAt: String?
    public let sourceObservationOrigin: String?
    public let archiveSource: String?
    public var unread: Bool
    public var lastReadSeq: Int
    public let latestTurnEndSeq: Int
    public var latestTurnId: V2TurnID? = nil
    public let lastSyncedAt: String?
    public let sourceObservedAt: String?
    public let lastActivityAt: String?
    public let lastItemAt: String?
    public let lastItemOrderSeq: Int?
    public let sortAt: String?
    public let updatedSeq: Int
    public var createdAt: String? = nil
    /// AAP `ext["afield/sort_key"]` (additive; the v2 wire model had no field).
    public var sortKey: String? = nil
    /// AAP `ext["afield/hidden"]` (additive; the v2 wire model had no field).
    public var hidden: Bool? = nil

    public var effectiveRuntimeId: V2RuntimeID { runtimeId ?? runtime }
}

// MARK: - Timeline items

public enum V2TimelineItemType: String, Sendable, Hashable {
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

public enum V2TimelineItemStatus: String, Sendable, Hashable {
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

public enum V2MessageRole: String, Sendable, Hashable {
    case user
    case assistant
    case system
    case tool
    case unknown
}

public struct V2TimelineItem: Identifiable, Hashable, Sendable {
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
    public let displayText: String

    public init(json raw: JSONValue) throws {
        guard case .object = raw else {
            throw DecodingError.typeMismatch(Self.self, .init(codingPath: [], debugDescription: "Timeline item must be an object."))
        }
        func required(_ key: String) throws -> String {
            guard let value = raw[key]?.stringValue else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: [],
                    debugDescription: "Missing '\(key)' in timeline item."
                ))
            }
            return value
        }
        self.raw = raw
        id = try required("id")
        sessionId = try required("sessionId")
        turnId = TimelineText.first(raw["source"]?["turnId"], raw["turnId"])
        type = raw["type"]?.stringValue.flatMap(V2TimelineItemType.init(rawValue:)) ?? .unknown
        status = raw["status"]?.stringValue.flatMap(V2TimelineItemStatus.init(rawValue:)) ?? .unknown
        role = raw["role"]?.stringValue.map { V2MessageRole(rawValue: $0) ?? .unknown }
        let rawContent = raw["content"].flatMap { $0 == .null ? nil : $0 } ?? .object([:])
        content = V2TimelineItemContent(type: type, rawContent: rawContent)
        source = raw["source"].flatMap { $0 == .null ? nil : $0 } ?? .object([:])
        guard let orderSeqValue = raw["orderSeq"]?.v2IntValue else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: [],
                debugDescription: "Missing 'orderSeq' in timeline item."
            ))
        }
        orderSeq = orderSeqValue
        revision = raw["revision"]?.v2IntValue ?? 1
        contentHash = raw["contentHash"]?.stringValue ?? ""
        updatedSeq = raw["updatedSeq"]?.v2IntValue ?? 0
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

    public func supersedes(_ other: V2TimelineItem) -> Bool {
        revision > other.revision || (revision == other.revision && updatedSeq >= other.updatedSeq)
    }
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

    init(type: V2TimelineItemType, rawContent: JSONValue) {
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
}

public struct V2MessageUsage: Hashable, Sendable {
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheReadTokens: Int
    public let cacheCreationTokens: Int
    public let model: String?
    public let contextWindow: Int?

    public init(
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int,
        cacheCreationTokens: Int,
        model: String? = nil,
        contextWindow: Int? = nil
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheCreationTokens = cacheCreationTokens
        self.model = model
        self.contextWindow = contextWindow
    }

    public var contextTokens: Int {
        inputTokens + outputTokens + cacheReadTokens + cacheCreationTokens
    }

    public init?(rawValue: JSONValue) {
        guard let object = rawValue.objectValue else { return nil }
        let knownKeys = ["inputTokens", "outputTokens", "cacheReadTokens", "cacheCreationTokens"]
        guard knownKeys.contains(where: { object[$0] != nil }) else { return nil }
        func count(_ key: String) -> Int? {
            guard let value = object[key] else { return 0 }
            return value.v2IntValue
        }
        guard let inputTokens = count("inputTokens"), let outputTokens = count("outputTokens"),
              let cacheReadTokens = count("cacheReadTokens"), let cacheCreationTokens = count("cacheCreationTokens")
        else { return nil }
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheCreationTokens = cacheCreationTokens
        if case let .string(value)? = object["model"], !value.isEmpty {
            model = value
        } else {
            model = nil
        }
        contextWindow = object["contextWindow"]?.v2IntValue
    }
}

public extension V2MessageContent {
    var usage: V2MessageUsage? { raw["usage"].flatMap(V2MessageUsage.init(rawValue:)) }
}

public extension V2TimelineItem {
    var usage: V2MessageUsage? { content.raw["usage"].flatMap(V2MessageUsage.init(rawValue:)) }
    var isDeferred: Bool { raw["content"]?["deferred"] == .bool(true) }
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

// MARK: - Snapshot

public struct V2TimelineSnapshot: Hashable, Sendable {
    public let items: [V2TimelineItem]
    public let nextSeq: Int
    public let hasMore: Bool
}

public struct V2Approval: Identifiable, Hashable, Sendable {
    public let id: String
    public let sessionId: V2SessionID
    public let turnId: V2TurnID?
    public let status: String
    public let kind: String
    public let targetItemId: V2TimelineItemID?
    public let title: String
    public let description: String?
    public let payload: JSONValue
    public let choices: [String]
    public let source: JSONValue
    public let createdAt: String
    public let resolvedAt: String?
    public let updatedSeq: Int
}

public struct V2SessionSnapshot: Hashable, Sendable {
    public let session: V2SessionMeta
    public let state: V2RuntimeState?
    public let timeline: V2TimelineSnapshot
    public let approvals: [V2Approval]
    public let notices: [V2RuntimeNotice]
    public let effectiveCapabilities: V2RuntimeCapabilitySnapshot
    public let runtimeCapabilities: V2RuntimeCapabilitySnapshot
    public let catalogs: [String: JSONValue]
    public let eventCursor: String
    public let serverTime: String
    public var activeAgents: [V2TimelineItem] = []
    public var excludesAgentChildren = false
    public var deferredActivity: Bool? = nil
}

// MARK: - Runtime notices

public enum V2RuntimeNoticeStatus: String, Sendable, Hashable {
    case open
    case responding
    case responseAccepted = "response_accepted"
    case resolving
    case resolved
    case closed
    case expired
    case cancelled
    case failed
    case unknown
}

public struct V2RuntimeNoticeBlocking: Hashable, Sendable {
    public let scope: String
    public let targetId: String
}

public struct V2RuntimeNoticeActionInput: Hashable, Sendable {
    public let required: Bool
    public let schema: JSONValue?
    public let uiSchema: JSONValue?
}

public struct V2RuntimeNoticeAction: Identifiable, Hashable, Sendable {
    public let actionId: String
    public let label: String
    public let style: String?
    public let input: V2RuntimeNoticeActionInput

    public var id: String { actionId }
}

public struct V2RuntimeNotice: Identifiable, Hashable, Sendable {
    public let raw: JSONValue
    public let noticeId: V2NoticeID
    public let type: String
    public let sessionId: V2SessionID
    public let source: JSONValue
    public let title: String
    public let message: String?
    public let severity: String
    public let status: V2RuntimeNoticeStatus
    public let interactionType: String?
    public let blocking: V2RuntimeNoticeBlocking?
    public let responseRequired: Bool
    public let actions: [V2RuntimeNoticeAction]
    public let context: JSONValue
    public let metadata: JSONValue
    public let expiresAt: String?
    public let revision: Int
    public let createdAt: String?
    public let resolvedAt: String?

    public var id: V2NoticeID { noticeId }
}

// MARK: - Runtime capabilities

public enum V2CapabilityScope: String, Sendable, Hashable {
    case runtime
    case session
}

public struct V2RuntimeCapability: Identifiable, Hashable, Sendable {
    public let capabilityId: V2CapabilityID
    public let version: String
    public let scope: V2CapabilityScope
    public let runtime: V2RuntimeID?
    public let sessionId: V2SessionID?
    public let supported: Bool
    public let available: Bool
    public let allowed: Bool
    public let unavailableReason: String?
    public let parameters: JSONValue

    public var id: V2CapabilityID { capabilityId }
}

public struct V2RuntimeCapabilitySnapshot: Hashable, Sendable {
    public let revision: Int
    public let capabilities: [V2RuntimeCapability]

    public func capability(id: V2CapabilityID) -> V2RuntimeCapability? {
        capabilities.first { $0.capabilityId == id }
    }

    public func allows(_ id: V2CapabilityID) -> Bool {
        guard let capability = capability(id: id) else { return false }
        return capability.supported && capability.available && capability.allowed
    }
}

// MARK: - Runtime state

public struct V2RuntimeError: Hashable, Sendable {
    public let code: String?
    public let message: String
    public var params: JSONValue? = nil
}

public struct V2RuntimeState: Hashable, Sendable {
    public let sessionId: V2SessionID
    public let runtime: V2RuntimeID
    public let runtimeId: V2RuntimeID?
    public let runtimeType: String?
    public let externalSessionId: String?
    public let status: V2RuntimeStatus
    public let selections: [V2RuntimeSelectionScope: V2SelectionID?]
    public let statusReason: String?
    public let error: V2RuntimeError?
    public let metadata: JSONValue
    public let updatedSeq: Int
    public let createdAt: String
    public let updatedAt: String
}

// MARK: - Context usage

public struct V2ContextUsageCategory: Identifiable, Hashable, Sendable {
    public let name: String
    public let tokens: Int
    public let kind: String?
    public var id: String { "\(name)#\(kind ?? "used")" }
    public var isFreeOrBuffer: Bool { kind == "free" || kind == "buffer" }
}

public struct V2ContextUsageMcpTool: Identifiable, Hashable, Sendable {
    public let name: String
    public let serverName: String
    public let tokens: Int
    public var id: String { "\(serverName)#\(name)" }
}

public struct V2ContextUsageMemoryFile: Identifiable, Hashable, Sendable {
    public let path: String
    public let tokens: Int
    public let type: String?
    public var id: String { path }
}

public struct V2ContextUsageAgent: Identifiable, Hashable, Sendable {
    public let agentType: String
    public let tokens: Int
    public let source: String?
    public var id: String { "\(agentType)#\(source ?? "")" }
}

public struct V2ContextUsageSkill: Identifiable, Hashable, Sendable {
    public let name: String
    public let tokens: Int
    public let source: String?
    public let pluginName: String?
    public var id: String { "\(name)#\(pluginName ?? source ?? "")" }
}

public struct V2ContextUsage: Hashable, Sendable {
    public let runtime: String
    public let totalTokens: Int
    public let model: String?
    public let maxTokens: Int?
    public let percentage: Double?
    public let detail: String
    public let source: String
    public let measuredAt: String?
    public let categories: [V2ContextUsageCategory]
    public let mcpTools: [V2ContextUsageMcpTool]
    public let memoryFiles: [V2ContextUsageMemoryFile]
    public let agents: [V2ContextUsageAgent]
    public let skills: [V2ContextUsageSkill]

    public var hasBreakdown: Bool { !categories.isEmpty }

    public var fraction: Double? {
        guard let maxTokens, maxTokens > 0 else { return nil }
        return min(max(Double(totalTokens) / Double(maxTokens), 0), 1)
    }

    public var percentUsed: Int? {
        if let percentage, percentage.isFinite {
            return Int(min(max(percentage, 0), 100).rounded())
        }
        guard let fraction else { return nil }
        return Int((fraction * 100).rounded())
    }

    public var remainingPercent: Int? { percentUsed.map { max(0, 100 - $0) } }

    public var visibleCategories: [V2ContextUsageCategory] {
        categories.filter { $0.tokens > 0 }
    }
}

// MARK: - Active agent card

public struct V2ActiveAgentCard: Hashable, Sendable {
    public let item: V2TimelineItem
    public let confirmedAt: Date
}
