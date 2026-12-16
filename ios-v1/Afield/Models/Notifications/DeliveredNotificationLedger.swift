import Foundation

/// Reconciliation rules for the delivered-banner ledger (H-04).
///
/// The server derives notification records into a short-lived recent window
/// (Redis, ~10 min TTL) with no per-session read state: a read on another
/// device does not remove the record early, so a banner this device delivered
/// stays in Notification Center until the record ages out of the projection
/// (or this device consumes it as visible / the user dismisses it). Once the
/// projection no longer holds a delivered record, the banner must leave too;
/// otherwise the record vanishes while the banner stays forever.
///
/// `delivered` is the persisted ledger (`afield.notification.deliveredIds`);
/// `projection` is one authoritative `notifications` list from a dashboard
/// snapshot or `GET /push/notifications`. Both endpoints always send the
/// full projection, never a delta.
nonisolated enum DeliveredNotificationLedger {
    /// The delivered ids the projection no longer holds, in ledger order
    /// (oldest first), each id reported once.
    ///
    /// An empty `projection` is authoritative ("no session currently deserves
    /// a notification") and withdraws every delivered banner. `nil` is not
    /// empty: an older server's snapshot has no `notifications` field at all,
    /// and reading that as "none" would withdraw every banner on every
    /// snapshot. Nil therefore returns nil — no reconciliation.
    static func staleIDs(delivered: [String], projection: [String]?) -> [String]? {
        guard let projection else { return nil }
        let current = Set(projection)
        var reported = Set<String>()
        return delivered.filter { id in
            !current.contains(id) && reported.insert(id).inserted
        }
    }

    /// Whether a projection stamped `serverTime` may be applied after one
    /// stamped `lastApplied`.
    ///
    /// The three foreground catch-up reads and the dashboard websocket carry
    /// independent responses, so an older response can land after a newer one.
    /// Applying it would reconcile against a projection that predates the
    /// newer one — withdrawing a banner the record still deserves, or reviving
    /// one already withdrawn. Stamps that do not parse (fixtures, an old
    /// server) never order; equal stamps apply.
    static func shouldApply(serverTime: String, after lastApplied: String?) -> Bool {
        guard let last = V2Timestamp.seconds(lastApplied),
              let next = V2Timestamp.seconds(serverTime) else { return true }
        return next >= last
    }
}
