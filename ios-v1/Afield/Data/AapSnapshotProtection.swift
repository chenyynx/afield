import AfieldData
import Foundation

/// Resolves which cached raw AAP snapshots must survive cache-limit pruning.
/// Pinned sessions come from the dashboard list; open/loading/running/dirty
/// sessions come from the session repository's live entries. The snapshot
/// cache actor calls this off the main actor through an async hop.
@MainActor
final class AapSnapshotProtection {
    weak var dashboard: V2DashboardRepository?
    weak var sessions: V2SessionRepository?

    func keys(pinnedOnly: Bool) -> Set<String> {
        var keys = Set<String>()
        if let dashboard {
            for session in dashboard.sessions where session.pinned {
                keys.insert(
                    AapOfflineSnapshotCache.key(deviceID: session.connectorId, sessionID: session.id)
                )
            }
        }
        if !pinnedOnly, let sessions {
            keys.formUnion(sessions.protectedSnapshotKeys())
        }
        return keys
    }
}
