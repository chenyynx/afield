import Foundation

/// One rule for spelling a device to the reader: the live connector list's
/// name first, then the last name this install remembered, and never the raw
/// `connectorId`.
///
/// The header fixed its own fallback in a7f989832, but the session details
/// sheet, the files sheet title and the sidebar's project · device line still
/// spelled `conn_…` whenever the connector row was missing (cold launch
/// before the dashboard library lands, a memo cleared on sign-out, or a
/// session whose device was removed). Every display site resolves the name
/// through this type so the rule cannot drift again.
nonisolated enum ConnectorDisplay {
    /// The connector's display name, or nil when this install has never seen
    /// one. A blank name, or a name that is exactly the id, counts as "no
    /// name": the reader must never see the id as a name.
    static func name(
        id: V2ConnectorID,
        connectors: [V2Connector],
        memoName: (V2ConnectorID) -> String? = ConnectorNameMemo.name(for:)
    ) -> String? {
        if let live = connectors.first(where: { $0.id == id })?.name,
           let name = valid(live, id: id) {
            return name
        }
        return memoName(id).flatMap { valid($0, id: id) }
    }

    /// `name`, else `placeholder`; never the id itself.
    static func label(
        id: V2ConnectorID,
        connectors: [V2Connector],
        placeholder: String,
        memoName: (V2ConnectorID) -> String? = ConnectorNameMemo.name(for:)
    ) -> String {
        label(name: name(id: id, connectors: connectors, memoName: memoName),
              id: id, placeholder: placeholder)
    }

    /// The same rule for callers that already resolved the name upstream —
    /// e.g. the session page's `deviceName`, which is connectors-then-memo by
    /// construction (`DashboardPageHosts`). Keeps the placeholder and the
    /// never-the-id guard in one place.
    static func label(name: String?, id: V2ConnectorID, placeholder: String) -> String {
        valid(name, id: id) ?? placeholder
    }

    private static func valid(_ candidate: String?, id: V2ConnectorID) -> String? {
        guard let candidate else { return nil }
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != id else { return nil }
        return trimmed
    }
}
