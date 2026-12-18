import Foundation
import MeshCall
import AfieldClientCore

// Full AAP v0.1 wire DTOs for timeline/snapshot decoding and mapping.
//
// AfieldClientCore keeps the lightweight metadata models used by native
// Composer / ApprovalDock (`AAPSession`, `AAPSnapshotMetadata`, ...). Those
// intentionally drop fields the full timeline path needs (for example
// `Command.args`, `SlotSummary.capabilities` and `InteractionAction.initial_value`).
// This file completes the contract for mapping; complete leaf models that are
// already lossless in AfieldClientCore are reused directly.

public struct AapForkedFrom: Codable, Sendable, Hashable {
    public var sessionID: String
    public var turnID: String?

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case turnID = "turn_id"
    }
}

public struct AapCommandArgs: Codable, Sendable, Hashable {
    public var mode: String
    public var placeholder: String?
}

public struct AapCommand: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var title: String?
    public var description: String?
    public var source: String?
    public var execution: String
    public var args: AapCommandArgs?
    public var disabled: Bool?
    public var disabledReason: String?
    public var ext: [String: JSONValue]?

    enum CodingKeys: String, CodingKey {
        case id, name, title, description, source, execution, args, disabled, ext
        case disabledReason = "disabled_reason"
    }
}

public struct AapSessionAction: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var label: String
    public var description: String?
    public var kind: String
    public var tone: String?
    public var confirm: String?
    public var placeholder: String?
    public var initialValue: String?
    public var disabled: Bool?
    public var disabledReason: String?
    public var ext: [String: JSONValue]?

    enum CodingKeys: String, CodingKey {
        case id, label, description, kind, tone, confirm, placeholder, disabled, ext
        case initialValue = "initial_value"
        case disabledReason = "disabled_reason"
    }
}

public struct AapSession: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var agent: AAPAgentRef
    public var nativeSessionID: String?
    public var title: String
    public var summary: String?
    public var cwd: String?
    public var branch: String?
    public var status: String
    public var turnCount: Int?
    public var pendingInteractionCount: Int?
    public var createdAt: String
    public var updatedAt: String
    public var capabilities: [String: AAPCapabilityState]
    public var selections: [AAPSelection]
    public var commands: [AapCommand]
    public var actions: [AapSessionAction]
    public var usage: AAPUsageSummary?
    public var forkedFrom: AapForkedFrom?
    public var ext: [String: JSONValue]?

    enum CodingKeys: String, CodingKey {
        case id, agent, title, summary, cwd, branch, status, capabilities, selections, commands, actions, usage, ext
        case nativeSessionID = "native_session_id"
        case turnCount = "turn_count"
        case pendingInteractionCount = "pending_interaction_count"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case forkedFrom = "forked_from"
    }

    /// Workbench overlays stored in Connector state and projected via `ext["afield/*"]`.
    public var isPinned: Bool { ext?["afield/pinned"]?.boolValue ?? false }
    public var sortKey: String? { ext?["afield/sort_key"]?.stringValue }
    public var isUnread: Bool { ext?["afield/unread"]?.boolValue ?? false }
    public var isArchived: Bool { ext?["afield/archived"]?.boolValue ?? false }
    public var isHidden: Bool { ext?["afield/hidden"]?.boolValue ?? false }
}

// MARK: - Timeline items

public struct AapToolLocation: Codable, Sendable, Hashable {
    public var path: String
    public var startLine: Int?
    public var endLine: Int?

    enum CodingKeys: String, CodingKey {
        case path
        case startLine = "start_line"
        case endLine = "end_line"
    }
}

public struct AapToolDiff: Codable, Sendable, Hashable {
    public var path: String
    public var oldText: String?
    public var newText: String

    enum CodingKeys: String, CodingKey {
        case path
        case oldText = "old_text"
        case newText = "new_text"
    }
}

public struct AapToolItem: Sendable, Hashable {
    public var title: String
    public var kind: String
    public var status: String
    public var input: JSONValue?
    public var output: JSONValue?
    public var locations: [AapToolLocation]
    public var diffs: [AapToolDiff]
}

public struct AapSlotRefItem: Sendable, Hashable {
    public var slotID: String
    public var role: String?
    public var title: String
}

public struct AapNoticeItem: Sendable, Hashable {
    public var kind: String
    public var title: String
    public var detail: String?
}

public enum AapTimelineItemPayload: Sendable, Hashable {
    case user(clientMsgID: String?, command: AAPCommandInvocation?, parts: [AAPContentPart])
    case message(parts: [AAPContentPart])
    case thinking(text: String, redacted: Bool)
    case tool(AapToolItem)
    case slotRef(AapSlotRefItem)
    case notice(AapNoticeItem)
    case custom(type: String, title: String, data: JSONValue)
    case unknown(raw: JSONValue)
}

/// Polymorphic timeline item. The raw wire object is kept intact (so unknown
/// kinds and future fields round-trip); typed accessors decode the parts the
/// mapper consumes.
public struct AapTimelineItem: Codable, Sendable, Hashable, Identifiable {
    public let raw: JSONValue

    public init(raw: JSONValue) {
        self.raw = raw
    }

    public init(from decoder: Decoder) throws {
        let value = try JSONValue(from: decoder)
        guard value.objectValue != nil,
              value["id"]?.stringValue != nil,
              value["seq"]?.intValue != nil,
              value["type"]?.stringValue != nil else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "AAP timeline item requires id, seq and type"
            ))
        }
        self.raw = value
    }

    public func encode(to encoder: Encoder) throws {
        try raw.encode(to: encoder)
    }

    public var id: String { raw["id"]?.stringValue ?? "" }
    public var stableID: String? { raw["stable_id"]?.stringValue }
    public var seq: Int { raw["seq"]?.v2IntValue ?? 0 }
    public var type: String { raw["type"]?.stringValue ?? "" }
    public var ext: [String: JSONValue]? { raw["ext"]?.objectValue }
    public var text: String? { raw["text"]?.stringValue }
    public var redacted: Bool { raw["redacted"]?.boolValue ?? false }
    public var title: String? { raw["title"]?.stringValue }
    public var kind: String? { raw["kind"]?.stringValue }
    public var detail: String? { raw["detail"]?.stringValue }
    public var status: String? { raw["status"]?.stringValue }
    public var input: JSONValue? { raw["input"] }
    public var output: JSONValue? { raw["output"] }
    public var slotID: String? { raw["slot_id"]?.stringValue }
    public var role: String? { raw["role"]?.stringValue }
    public var clientMsgID: String? { raw["client_msg_id"]?.stringValue }
    public var command: AAPCommandInvocation? { decode(AAPCommandInvocation.self, from: raw["command"]) }
    public var parts: [AAPContentPart] {
        guard let value = raw["parts"] else { return [] }
        return (try? value.decode(as: [AAPContentPart].self)) ?? []
    }
    public var locations: [AapToolLocation] {
        guard let value = raw["locations"] else { return [] }
        return (try? value.decode(as: [AapToolLocation].self)) ?? []
    }
    public var diffs: [AapToolDiff] {
        guard let value = raw["diffs"] else { return [] }
        return (try? value.decode(as: [AapToolDiff].self)) ?? []
    }
    public var customData: JSONValue? { raw["data"] }

    public var payload: AapTimelineItemPayload {
        switch type {
        case "user":
            return .user(clientMsgID: clientMsgID, command: command, parts: parts)
        case "message":
            return .message(parts: parts)
        case "thinking":
            return .thinking(text: text ?? "", redacted: redacted)
        case "tool":
            return .tool(AapToolItem(
                title: title ?? "",
                kind: kind ?? "other",
                status: status ?? "pending",
                input: input,
                output: output,
                locations: locations,
                diffs: diffs
            ))
        case "slot_ref":
            return .slotRef(AapSlotRefItem(slotID: slotID ?? "", role: role, title: title ?? ""))
        case "notice":
            return .notice(AapNoticeItem(kind: kind ?? "notice", title: title ?? "", detail: detail))
        default:
            if type.hasPrefix("custom:") {
                return .custom(type: type, title: title ?? "", data: customData ?? .null)
            }
            return .unknown(raw: raw)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from value: JSONValue?) -> T? {
        guard let value else { return nil }
        return try? value.decode(as: type)
    }
}

// MARK: - Turns

public struct AapTurnCheckpoint: Codable, Sendable, Hashable {
    public var filesRestorable: Bool

    enum CodingKeys: String, CodingKey {
        case filesRestorable = "files_restorable"
    }
}

public struct AapTurn: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var stableID: String?
    public var seq: Int
    public var status: String
    public var startedAt: String
    public var endedAt: String?
    public var error: AAPDomainError?
    public var checkpoint: AapTurnCheckpoint?
    public var items: [AapTimelineItem]
    public var ext: [String: JSONValue]?

    enum CodingKeys: String, CodingKey {
        case id, seq, status, error, checkpoint, items, ext
        case stableID = "stable_id"
        case startedAt = "started_at"
        case endedAt = "ended_at"
    }
}

// MARK: - Interactions

public struct AapInteractionAction: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var kind: String
    public var label: String
    public var tone: String?
    public var confirm: String?
    public var placeholder: String?
    public var initialValue: String?
    public var submitLabel: String?
    public var multiline: Bool?
    public var fields: [AAPFormField]?
    public var url: String?
    public var confirmLabel: String?

    enum CodingKeys: String, CodingKey {
        case id, kind, label, tone, confirm, placeholder, multiline, fields, url
        case initialValue = "initial_value"
        case submitLabel = "submit_label"
        case confirmLabel = "confirm_label"
    }
}

public struct AapInteraction: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var role: String
    public var blocking: Bool
    public var title: String
    public var summary: String?
    public var badge: AAPInteractionBadge?
    public var metrics: [AAPInteractionMetric]?
    public var slotID: String?
    public var turnID: String?
    public var itemID: String?
    public var actions: [AapInteractionAction]
    public var createdAt: String
    public var expiresAt: String?
    public var ext: [String: JSONValue]?

    enum CodingKeys: String, CodingKey {
        case id, role, blocking, title, summary, badge, metrics, actions, ext
        case slotID = "slot_id"
        case turnID = "turn_id"
        case itemID = "item_id"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
    }
}

// MARK: - Slots

public struct AapSlotCapabilities: Codable, Sendable, Hashable {
    public var interrupt: AAPCapabilityState?
    public var send: AAPCapabilityState?
    public var steer: AAPCapabilityState?
}

public struct AapSlotSummary: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var kind: String
    public var role: String
    public var title: String
    public var status: String
    public var summary: String?
    public var parentTurnID: String?
    public var parentItemID: String?
    public var capabilities: AapSlotCapabilities?
    public var updatedAt: String
    public var ext: [String: JSONValue]?

    enum CodingKeys: String, CodingKey {
        case id, kind, role, title, status, summary, capabilities, ext
        case parentTurnID = "parent_turn_id"
        case parentItemID = "parent_item_id"
        case updatedAt = "updated_at"
    }
}

public struct AapSlotSnapshot: Codable, Sendable, Hashable {
    public var kind: String
    public var slot: AapSlotSummary
    public var epoch: String?
    public var turns: [AapTurn]?
    public var hasMore: Bool?
    public var mimeType: String?
    public var content: String?
    public var entries: [AAPChecklistEntry]?
    public var text: String?
    public var truncated: Bool?
    public var exitCode: Int?

    enum CodingKeys: String, CodingKey {
        case kind, slot, epoch, turns, content, entries, text, truncated
        case hasMore = "has_more"
        case mimeType = "mime_type"
        case exitCode = "exit_code"
    }
}

// MARK: - Snapshot / slices / watch events

public struct AapSnapshot: Codable, Sendable, Hashable {
    public var session: AapSession
    public var load: AAPLoadState
    public var epoch: String
    public var turns: [AapTurn]
    public var hasMore: Bool
    public var queued: [AAPQueuedMessage]
    public var interactions: [AapInteraction]
    public var slots: [AapSlotSummary]

    enum CodingKeys: String, CodingKey {
        case session, load, epoch, turns, queued, interactions, slots
        case hasMore = "has_more"
    }
}

public struct AapTimelineSlice: Codable, Sendable, Hashable {
    public var epoch: String
    public var turns: [AapTurn]
    public var hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case epoch, turns
        case hasMore = "has_more"
    }
}

public struct AapWatchEvent: Codable, Sendable, Hashable {
    public var type: String
    public var snapshot: AapSnapshot?
    public var session: AapSession?
    public var sessionID: String?
    public var load: AAPLoadState?
    public var epoch: String?
    public var turn: AapTurn?
    public var turnID: String?
    public var item: AapTimelineItem?
    public var queued: [AAPQueuedMessage]?
    public var interactions: [AapInteraction]?
    public var slot: AapSlotSummary?
    public var slotID: String?
    /// Raw `snapshot` JSON from a wire `snapshot` frame, kept so the offline
    /// cache can store exactly what the connector sent instead of a re-encoding
    /// that drops fields this DTO version does not model. Not part of the wire
    /// encoding; nil when an event was constructed without a raw frame.
    public var rawSnapshotJSON: JSONValue? = nil

    enum CodingKeys: String, CodingKey {
        case type, snapshot, session, load, epoch, turn, item, queued, interactions, slot
        case sessionID = "session_id"
        case turnID = "turn_id"
        case slotID = "slot_id"
    }
}

/// One event of a slot's own watch stream (`aap.v1.Sessions/watch_slot`).
///
/// Shares the timeline event shapes (`turn_upsert`, `item_upsert`,
/// `slot_summary_upsert`, `slot_deleted`) and adds `slot_snapshot`, whose
/// `snapshot` is an `AapSlotSnapshot` (not a session `AapSnapshot`) — which is
/// why this decodes separately from `AapWatchEvent`.
public struct AapSlotWatchEvent: Codable, Sendable, Hashable {
    public var type: String
    public var snapshot: AapSlotSnapshot?
    public var slot: AapSlotSummary?
    public var turn: AapTurn?
    public var turnID: String?
    public var item: AapTimelineItem?
    public var epoch: String?
    public var slotID: String?

    enum CodingKeys: String, CodingKey {
        case type, snapshot, slot, turn, item, epoch
        case turnID = "turn_id"
        case slotID = "slot_id"
    }
}

public struct AapAgentsResponse: Codable, Sendable, Hashable {
    public var agents: [AAPAgentDescriptor]
}
