import Foundation

/// Per-device confirmation for authoritative session reads that map to zero
/// sessions while the dashboard still holds rows for that device.
///
/// A direct tunnel read, a Control-plane fallback or a `watch_sessions`
/// snapshot can all legitimately answer with no sessions, but a transient
/// empty answer (failed tunnel, empty fallback payload, empty watch frame)
/// must not wipe the list the user already sees. The first empty read while
/// rows are held is therefore not authoritative; a later empty read confirms
/// it, so a device that really has no sessions still clears the list.
///
/// "Later" means `confirmationInterval` apart, not merely a second call: one
/// foregrounding produces several reads at once (the full refresh, the watch's
/// first frame, a reconnect retry), and those are one observation of one
/// moment, not two independent confirmations.
public struct DashboardEmptyReadGuard: Sendable {
    /// How long the first empty read must stand before another one confirms it.
    public static let confirmationInterval: TimeInterval = 5

    private var firstEmptyAt: [String: Date] = [:]

    public init() {}

    /// Whether an authoritative read may replace the held rows. A non-empty
    /// read, or an empty read with nothing held, is always admitted and
    /// forgets the device's pending confirmation.
    public mutating func admits(
        deviceID: String,
        mappedCount: Int,
        heldCount: Int,
        now: Date = Date()
    ) -> Bool {
        guard mappedCount == 0, heldCount > 0 else {
            firstEmptyAt.removeValue(forKey: deviceID)
            return true
        }
        guard let first = firstEmptyAt[deviceID] else {
            firstEmptyAt[deviceID] = now
            return false
        }
        // The same moment read twice is still one unconfirmed observation.
        guard now.timeIntervalSince(first) >= Self.confirmationInterval else { return false }
        firstEmptyAt.removeValue(forKey: deviceID)
        return true
    }

    /// Whether the device has an empty read waiting for its confirmation.
    public func isPending(deviceID: String) -> Bool {
        firstEmptyAt[deviceID] != nil
    }

    public mutating func forget(deviceID: String) {
        firstEmptyAt.removeValue(forKey: deviceID)
    }

    public mutating func retain(devices validIDs: Set<String>) {
        firstEmptyAt = firstEmptyAt.filter { validIDs.contains($0.key) }
    }

    public mutating func reset() {
        firstEmptyAt.removeAll()
    }
}
