import AfieldClientCore
import Foundation

/// Content of the non-document AAP slots the mapper consumes from the
/// session's slot snapshots.
///
/// `slotDocuments` stays the plan-text map used by approval notices; this
/// carries the two slot kinds v1 had no surface for yet:
/// - `checklists`: a checklist slot's entries, mapped onto the `slot_ref` item
///   that names the slot (the ACP/Antigravity plan update rows) so the
///   existing todo tool row renders them;
/// - `logs`: a background task log slot's output, merged into the tool row
///   its `parent_item_id` names (Claude's background Bash call) so the
///   existing tool-output view shows the final output and exit code.
public struct AapSlotAux: Sendable, Hashable {
    public var checklists: [String: [AAPChecklistEntry]]
    public var logs: [String: AapLogSlotContent]

    public init(
        checklists: [String: [AAPChecklistEntry]] = [:],
        logs: [String: AapLogSlotContent] = [:]
    ) {
        self.checklists = checklists
        self.logs = logs
    }
}

/// One log slot's snapshot content the mapper merges into its owning tool row.
public struct AapLogSlotContent: Sendable, Hashable, Codable {
    public var text: String
    public var exitCode: Int?
    public var truncated: Bool?
    public var status: String

    public init(text: String, exitCode: Int? = nil, truncated: Bool? = nil, status: String) {
        self.text = text
        self.exitCode = exitCode
        self.truncated = truncated
        self.status = status
    }
}
