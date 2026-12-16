import Foundation

/// Per-device confirmation for authoritative session reads that map to zero
/// sessions while the dashboard still holds rows for that device.
///
/// A direct tunnel read, a Control-plane fallback or a `watch_sessions`
/// snapshot can all legitimately answer with no sessions, but a transient
/// empty answer (failed tunnel, empty fallback payload, empty watch frame)
/// must not wipe the list the user already sees. The first empty read while
/// rows are held is therefore not authoritative; the second consecutive one
/// is, so a device that really has no sessions still clears the list.
public struct DashboardEmptyReadGuard: Sendable {
    private var consecutiveEmpty: [String: Int] = [:]

    public init() {}

    /// Whether an authoritative read may replace the held rows. A non-empty
    /// read, or an empty read with nothing held, is always admitted and
    /// resets the device's counter.
    public mutating func admits(deviceID: String, mappedCount: Int, heldCount: Int) -> Bool {
        guard mappedCount == 0, heldCount > 0 else {
            consecutiveEmpty[deviceID] = 0
            return true
        }
        let next = (consecutiveEmpty[deviceID] ?? 0) + 1
        consecutiveEmpty[deviceID] = next
        return next >= 2
    }

    public mutating func forget(deviceID: String) {
        consecutiveEmpty.removeValue(forKey: deviceID)
    }

    public mutating func retain(devices validIDs: Set<String>) {
        consecutiveEmpty = consecutiveEmpty.filter { validIDs.contains($0.key) }
    }

    public mutating func reset() {
        consecutiveEmpty.removeAll()
    }
}
