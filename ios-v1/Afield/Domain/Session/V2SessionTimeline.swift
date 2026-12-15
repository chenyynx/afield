import Foundation
import AfieldData

nonisolated enum V2TimelineMode: String {
    case latest
    case changes
    case history
    /// One SubAgent card's child rows (C3): the panel's on-demand read for a
    /// main-only window, which carries no child rows at all.
    case children
}

nonisolated struct V2SessionTimelinePage: Decodable, Hashable, Sendable {
    let sessionId: V2SessionID
    let items: [V2TimelineItem]
    let nextSeq: Int
    let hasMore: Bool
    let serverTime: String?
    /// Whether the server applied the `excludeAgentChildren` opt-in to this
    /// page. A pre-field server cannot say, so an absent key reads `false`:
    /// the client must keep its own fallback for child-only windows.
    var excludesAgentChildren = false
    /// Whether the server applied the `deferActivity` opt-in to this page
    /// (large tool payloads replaced by summary rows). Optional on purpose:
    /// an absent key means the server predates the feature, while an explicit
    /// `false` means a current server answered without deferring this read
    /// (for example, the window held no display row to anchor on). The
    /// repository must not confuse the two when deciding whether the
    /// open-time repair can ever help.
    var deferredActivity: Bool? = nil
    /// The server's echo of `pageBy` (schema v2_52+): `"turn"` when this page was
    /// cut at turn starts, `"rows"` when the request did not qualify, `nil`
    /// from a server that predates the parameter.
    var pageBy: String? = nil
    /// `pageBy=turn` only: a single turn larger than one page; this page is
    /// that turn's newest rows and the next read (cursor = first row)
    /// completes it.
    var turnPartial = false
    /// `pageBy=turn` only: the oldest returned turn's start `orderSeq`.
    var firstTurnStartSeq: Int? = nil

    var pagedByTurn: Bool { pageBy == "turn" }
}

extension V2SessionTimelinePage {
    /// One history page. A row *inside* `items` that fails to decode (e.g. a
    /// server that dropped a required field) is dropped, never failing the
    /// page. The `items` key itself stays required and must be an array: a
    /// missing key or a non-array is a contract violation and still throws, as
    /// it always did — only the elements are read lossily. Declared in an
    /// extension so the synthesized memberwise initializer survives.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try container.decode(V2SessionID.self, forKey: .sessionId)
        items = try container.decode(LossyElements<V2TimelineItem>.self, forKey: .items).elements
        nextSeq = try container.decode(Int.self, forKey: .nextSeq)
        hasMore = try container.decode(Bool.self, forKey: .hasMore)
        serverTime = try container.decodeIfPresent(String.self, forKey: .serverTime)
        excludesAgentChildren = try container.decodeIfPresent(Bool.self, forKey: .excludesAgentChildren) ?? false
        deferredActivity = try container.decodeIfPresent(Bool.self, forKey: .deferredActivity)
        pageBy = try container.decodeIfPresent(String.self, forKey: .pageBy)
        turnPartial = try container.decodeIfPresent(Bool.self, forKey: .turnPartial) ?? false
        firstTurnStartSeq = try container.decodeIfPresent(Int.self, forKey: .firstTurnStartSeq)
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId
        case items
        case nextSeq
        case hasMore
        case serverTime
        case excludesAgentChildren
        case deferredActivity
        case pageBy
        case turnPartial
        case firstTurnStartSeq
    }
}
