import Foundation

public enum V2RuntimeStatus: String, Codable, Hashable, Sendable {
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

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: value) ?? .unknown
    }

    /// A turn is in flight. This is the window the composer's stop affordance
    /// exists for, and the state half of the documented turn-window contract.
    public var isTurnInFlight: Bool {
        switch self {
        case .running, .pending, .waiting, .waitingApproval, .stopping, .blocked: true
        default: false
        }
    }
}

public struct V2RuntimeSelectionScope: RawRepresentable, Codable, Hashable, Sendable, ExpressibleByStringLiteral {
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

public struct V2RuntimeError: Codable, Hashable, Sendable, LocalizedError {
    public let code: String?
    public let message: String
    /// Connector-supplied details (`stuckSeconds`, task counts, …). Kept as
    /// an opaque payload. `var` (with the same nil default) on purpose: a `let`
    /// with an initial value is excluded from the synthesized `CodingKeys` and
    /// from the memberwise initializer.
    public var params: JSONValue? = nil

    public init(code: String?, message: String, params: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.params = params
    }

    public var errorDescription: String? {
        if let copy = RuntimeLocalizedCopy.runtimeErrorText(code: code, params: params) { return copy }
        // Last resort, and it must be readable text: an unknown code from a
        // newer Connector still reaches the user as its own message rather
        // than as nothing. Blank falls to the generic failure copy below.
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return String(localized: "The runtime reported an error.")
        }
        return message
    }
}

public struct V2RuntimeState: Codable, Hashable, Sendable {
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

    enum CodingKeys: String, CodingKey {
        case sessionId
        case runtime
        case runtimeId
        case runtimeType
        case externalSessionId
        case status
        case selections
        case statusReason
        case error
        case metadata
        case updatedSeq
        case createdAt
        case updatedAt
    }

    public init(
        sessionId: V2SessionID,
        runtime: V2RuntimeID,
        runtimeId: V2RuntimeID? = nil,
        runtimeType: String? = nil,
        externalSessionId: String?,
        status: V2RuntimeStatus,
        selections: [V2RuntimeSelectionScope: V2SelectionID?],
        statusReason: String?,
        error: V2RuntimeError?,
        metadata: JSONValue,
        updatedSeq: Int,
        createdAt: String,
        updatedAt: String
    ) {
        self.sessionId = sessionId
        self.runtime = runtime
        self.runtimeId = runtimeId
        self.runtimeType = runtimeType
        self.externalSessionId = externalSessionId
        self.status = status
        self.selections = selections
        self.statusReason = statusReason
        self.error = error
        self.metadata = metadata
        self.updatedSeq = updatedSeq
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try container.decode(V2SessionID.self, forKey: .sessionId)
        runtime = try container.decode(V2RuntimeID.self, forKey: .runtime)
        runtimeId = try container.decodeIfPresent(V2RuntimeID.self, forKey: .runtimeId)
        runtimeType = try container.decodeIfPresent(String.self, forKey: .runtimeType)
        externalSessionId = try container.decodeIfPresent(String.self, forKey: .externalSessionId)
        let rawStatus = try container.decodeIfPresent(String.self, forKey: .status) ?? V2RuntimeStatus.unknown.rawValue
        status = V2RuntimeStatus(rawValue: rawStatus) ?? .unknown
        let rawSelections = try container.decodeIfPresent([String: JSONValue].self, forKey: .selections) ?? [:]
        selections = rawSelections.reduce(into: [:]) { result, entry in
            let scope = V2RuntimeSelectionScope(rawValue: entry.key)
            if case let .string(selectionId) = entry.value {
                result[scope] = .some(selectionId)
            } else if entry.value == .null {
                result[scope] = .some(nil)
            }
        }
        statusReason = try container.decodeIfPresent(String.self, forKey: .statusReason)
        error = try container.decodeIfPresent(V2RuntimeError.self, forKey: .error)
        metadata = try container.decodeIfPresent(JSONValue.self, forKey: .metadata) ?? .object([:])
        updatedSeq = try container.decode(Int.self, forKey: .updatedSeq)
        createdAt = try container.decode(String.self, forKey: .createdAt)
        updatedAt = try container.decode(String.self, forKey: .updatedAt)
    }

    /// The same state with different selections. A selection write response is
    /// only trusted for the selections it changed; every other field keeps its
    /// authoritative value (see `V2SessionProjection.applySelections`).
    public func replacing(selections: [V2RuntimeSelectionScope: V2SelectionID?]) -> V2RuntimeState {
        V2RuntimeState(
            sessionId: sessionId, runtime: runtime, runtimeId: runtimeId, runtimeType: runtimeType,
            externalSessionId: externalSessionId, status: status, selections: selections,
            statusReason: statusReason, error: error, metadata: metadata, updatedSeq: updatedSeq,
            createdAt: createdAt, updatedAt: updatedAt
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sessionId, forKey: .sessionId)
        try container.encode(runtime, forKey: .runtime)
        try container.encodeIfPresent(runtimeId, forKey: .runtimeId)
        try container.encodeIfPresent(runtimeType, forKey: .runtimeType)
        try container.encodeIfPresent(externalSessionId, forKey: .externalSessionId)
        try container.encode(status.rawValue, forKey: .status)
        let rawSelections = Dictionary(uniqueKeysWithValues: selections.map { scope, value in
            (scope.rawValue, value)
        })
        try container.encode(rawSelections, forKey: .selections)
        try container.encodeIfPresent(statusReason, forKey: .statusReason)
        try container.encodeIfPresent(error, forKey: .error)
        try container.encode(metadata, forKey: .metadata)
        try container.encode(updatedSeq, forKey: .updatedSeq)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
    }
}

// MARK: - Runtime notices

public enum V2RuntimeNoticeStatus: String, Codable, Hashable, Sendable {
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

public struct V2RuntimeNoticeBlocking: Decodable, Hashable, Sendable {
    public let scope: String
    public let targetId: String
}

public struct V2RuntimeNoticeActionInput: Decodable, Hashable, Sendable {
    public let required: Bool
    public let schema: JSONValue?
    public let uiSchema: JSONValue?
}

public struct V2RuntimeNoticeAction: Decodable, Identifiable, Hashable, Sendable {
    public let actionId: String
    public let label: String
    public let style: String?
    public let input: V2RuntimeNoticeActionInput

    public var id: String { actionId }
}

public struct V2RuntimeNotice: Decodable, Identifiable, Hashable, Sendable {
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

    /// Whether this is an open notification-type notice — the state in which it
    /// is "surfaced" as a toast.
    public var isOpenNotification: Bool { type == "notification" && status == .open }

    enum CodingKeys: String, CodingKey {
        case noticeId
        case type
        case sessionId
        case source
        case title
        case message
        case severity
        case status
        case interactionType
        case blocking
        case responseRequired
        case actions
        case context
        case metadata
        case expiresAt
        case revision
        case createdAt
        case resolvedAt
    }
}

extension V2RuntimeNotice {
    /// Declared in an extension so the synthesized memberwise initializer
    /// survives for the snapshot mapper inside this module.
    public init(from decoder: Decoder) throws {
        raw = try JSONValue(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        noticeId = try container.decode(V2NoticeID.self, forKey: .noticeId)
        type = try container.decode(String.self, forKey: .type)
        sessionId = try container.decode(V2SessionID.self, forKey: .sessionId)
        source = try container.decodeIfPresent(JSONValue.self, forKey: .source) ?? .object([:])
        title = try container.decode(String.self, forKey: .title)
        message = try container.decodeIfPresent(String.self, forKey: .message)
        severity = try container.decodeIfPresent(String.self, forKey: .severity) ?? "info"
        let rawStatus = try container.decodeIfPresent(String.self, forKey: .status) ?? V2RuntimeNoticeStatus.unknown.rawValue
        status = V2RuntimeNoticeStatus(rawValue: rawStatus) ?? .unknown
        interactionType = try container.decodeIfPresent(String.self, forKey: .interactionType)
        blocking = try container.decodeIfPresent(V2RuntimeNoticeBlocking.self, forKey: .blocking)
        responseRequired = try container.decodeIfPresent(Bool.self, forKey: .responseRequired) ?? false
        actions = try container.decodeIfPresent([V2RuntimeNoticeAction].self, forKey: .actions) ?? []
        context = try container.decodeIfPresent(JSONValue.self, forKey: .context) ?? .object([:])
        metadata = try container.decodeIfPresent(JSONValue.self, forKey: .metadata) ?? .object([:])
        expiresAt = try container.decodeIfPresent(String.self, forKey: .expiresAt)
        revision = try container.decodeIfPresent(Int.self, forKey: .revision) ?? 1
        createdAt = try container.decodeIfPresent(String.self, forKey: .createdAt)
        resolvedAt = try container.decodeIfPresent(String.self, forKey: .resolvedAt)
    }
}

// MARK: - Runtime capabilities

public enum V2CapabilityScope: String, Codable, Hashable, Sendable {
    case runtime
    case session
}

public struct V2RuntimeCapability: Decodable, Identifiable, Hashable, Sendable {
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

public struct V2RuntimeCapabilitySnapshot: Decodable, Hashable, Sendable {
    public let revision: Int
    public let capabilities: [V2RuntimeCapability]

    public init(revision: Int, capabilities: [V2RuntimeCapability]) {
        self.revision = revision
        self.capabilities = capabilities
    }

    public func capability(id: V2CapabilityID) -> V2RuntimeCapability? {
        capabilities.first { $0.capabilityId == id }
    }

    public func allows(_ id: V2CapabilityID) -> Bool {
        guard let capability = capability(id: id) else { return false }
        return capability.supported && capability.available && capability.allowed
    }
}

// MARK: - Active agent card

/// One SubAgent card the session projection keeps beside the loaded window
/// because it has not reached a terminal phase yet.
public struct V2ActiveAgentCard: Hashable, Sendable {
    public let item: V2TimelineItem
    public let confirmedAt: Date

    public init(item: V2TimelineItem, confirmedAt: Date) {
        self.item = item
        self.confirmedAt = confirmedAt
    }
}
