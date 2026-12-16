import Foundation

/// An array that keeps the elements it can decode and drops the ones it
/// cannot. Each element is read behind a wrapper that never throws, so the
/// unkeyed container always advances past a bad element.
public struct LossyElements<Element: Decodable>: Decodable {
    public let elements: [Element]

    private struct LossyElement<Value: Decodable>: Decodable {
        let value: Value?

        init(from decoder: Decoder) throws {
            value = try? Value(from: decoder)
        }
    }

    public init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var elements: [Element] = []
        while !container.isAtEnd {
            if let value = (try? container.decode(LossyElement<Element>.self))?.value {
                elements.append(value)
            }
        }
        self.elements = elements
    }
}

public struct V2TimelineSnapshot: Decodable, Hashable, Sendable {
    public let items: [V2TimelineItem]
    public let nextSeq: Int
    public let hasMore: Bool

    public init(items: [V2TimelineItem], nextSeq: Int, hasMore: Bool) {
        self.items = items
        self.nextSeq = nextSeq
        self.hasMore = hasMore
    }

    private enum CodingKeys: String, CodingKey {
        case items
        case nextSeq
        case hasMore
    }
}

extension V2TimelineSnapshot {
    /// The snapshot's timeline page. Identical rule to a history page: a row
    /// *inside* `items` that fails to decode is dropped, never failing the
    /// session open; the `items` key itself stays required and must be an array.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        items = try container.decode(LossyElements<V2TimelineItem>.self, forKey: .items).elements
        nextSeq = try container.decode(Int.self, forKey: .nextSeq)
        hasMore = try container.decode(Bool.self, forKey: .hasMore)
    }
}

public struct V2Approval: Decodable, Identifiable, Hashable, Sendable {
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

public struct V2SessionSnapshot: Decodable, Hashable, Sendable {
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
    /// The session's active top-level SubAgent cards as the server sees them
    /// (session-open-coverage P1): every non-terminal `agent_call` card —
    /// inside the timeline window or not — with its usage stats, so a cold
    /// open can build the capsule before any card frame arrives.
    public var activeAgents: [V2TimelineItem] = []
    /// Whether the server applied the `excludeAgentChildren` opt-in to this
    /// snapshot. An absent key reads `false`.
    public var excludesAgentChildren = false
    /// Whether the server applied the `deferActivity` opt-in to this snapshot.
    public var deferredActivity: Bool? = nil
    /// Server-side AAP queue rows (`snapshot.queued`) mapped into the v2
    /// message shape. Additive and absent on legacy v2 snapshots (empty).
    public var serverQueued: [AapMappedQueuedMessage] = []

    public init(
        session: V2SessionMeta,
        state: V2RuntimeState?,
        timeline: V2TimelineSnapshot,
        approvals: [V2Approval],
        notices: [V2RuntimeNotice],
        effectiveCapabilities: V2RuntimeCapabilitySnapshot,
        runtimeCapabilities: V2RuntimeCapabilitySnapshot,
        catalogs: [String: JSONValue],
        eventCursor: String,
        serverTime: String,
        activeAgents: [V2TimelineItem] = [],
        excludesAgentChildren: Bool = false,
        deferredActivity: Bool? = nil,
        serverQueued: [AapMappedQueuedMessage] = []
    ) {
        self.session = session
        self.state = state
        self.timeline = timeline
        self.approvals = approvals
        self.notices = notices
        self.effectiveCapabilities = effectiveCapabilities
        self.runtimeCapabilities = runtimeCapabilities
        self.catalogs = catalogs
        self.eventCursor = eventCursor
        self.serverTime = serverTime
        self.activeAgents = activeAgents
        self.excludesAgentChildren = excludesAgentChildren
        self.deferredActivity = deferredActivity
        self.serverQueued = serverQueued
    }

    /// A custom `init(from:)` suppresses the synthesized keys, so they are
    /// spelled out.
    enum CodingKeys: String, CodingKey {
        case session
        case state
        case timeline
        case approvals
        case notices
        case effectiveCapabilities
        case runtimeCapabilities
        case catalogs
        case eventCursor
        case serverTime
        case activeAgents
        case excludesAgentChildren
        case deferredActivity
        case serverQueued
    }
}

extension V2SessionSnapshot {
    /// Defensive decode in the `V2TimelineItem` style. The item collections —
    /// `timeline.items` and `activeAgents` — are lossy: one row/card that fails
    /// to decode is dropped instead of failing the whole snapshot, and an absent
    /// `activeAgents` key reads `[]`.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        session = try container.decode(V2SessionMeta.self, forKey: .session)
        state = try container.decodeIfPresent(V2RuntimeState.self, forKey: .state)
        timeline = try container.decode(V2TimelineSnapshot.self, forKey: .timeline)
        approvals = try container.decode([V2Approval].self, forKey: .approvals)
        notices = try container.decode([V2RuntimeNotice].self, forKey: .notices)
        effectiveCapabilities = try container.decode(V2RuntimeCapabilitySnapshot.self, forKey: .effectiveCapabilities)
        runtimeCapabilities = try container.decode(V2RuntimeCapabilitySnapshot.self, forKey: .runtimeCapabilities)
        catalogs = try container.decode([String: JSONValue].self, forKey: .catalogs)
        eventCursor = try container.decode(String.self, forKey: .eventCursor)
        serverTime = try container.decode(String.self, forKey: .serverTime)
        activeAgents = ((try? container.decode(LossyElements<V2TimelineItem>.self, forKey: .activeAgents))?.elements) ?? []
        excludesAgentChildren = try container.decodeIfPresent(Bool.self, forKey: .excludesAgentChildren) ?? false
        deferredActivity = try container.decodeIfPresent(Bool.self, forKey: .deferredActivity)
        serverQueued = ((try? container.decode(LossyElements<AapMappedQueuedMessage>.self, forKey: .serverQueued))?.elements) ?? []
    }
}
