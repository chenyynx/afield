import Foundation

/// One notification tap waiting for the tab shell to place it.
///
/// A tap can arrive before the shell exists: `AppDelegate` installs the
/// notification delegate before launch returns, and the launch restore applies
/// the saved selection after the tap was delivered. `AppState.chatSelection`
/// alone cannot carry the tap across that window — the tab shell restores its
/// pane snapshot from disk, and that snapshot is deliberately not re-seeded
/// from the legacy selection — so the tap is also held here until the shell
/// claims it:
///
/// - `ChatShellView.loadPanes` consumes it once the restored panes are built,
///   and the tap replaces them;
/// - `syncPanesFromSelection` (warm start) discards it, since the selection
///   change it reacts to is the tap being applied.
///
/// The launch restore's own selection adoption (`AppState.preferredSelection`)
/// keeps its separate buffer: this one must survive it so the first pane load
/// still sees the tap.
///
/// Consuming is one-shot and expiry-bounded, so a stale tap cannot hijack a
/// later launch or account change (OpenMinis `NotificationNavigationStore`
/// uses the same 30 s rule).
nonisolated enum NotificationLaunchTarget: Equatable, Sendable {
    case session(V2SessionID)
    case device(V2ConnectorID)
}

nonisolated struct NotificationLaunchBuffer: Equatable, Sendable {
    /// How long a tap stays valid. It must cover the launch restore's local
    /// cache read plus the shell's first pane load; beyond that the tap is
    /// stale and never placed.
    static let lifetime: TimeInterval = 30

    nonisolated struct Entry: Equatable, Sendable {
        var target: NotificationLaunchTarget
        var notedAt: Date
    }

    private(set) var pending: Entry?

    init() {}

    /// A newer tap replaces whatever was pending: only the user's latest
    /// choice is worth placing.
    mutating func note(_ sessionID: V2SessionID, now: Date = Date()) {
        pending = Entry(target: .session(sessionID), notedAt: now)
    }

    /// A device-only or encrypted-device notification tap opens the device page.
    mutating func note(deviceID: V2ConnectorID, now: Date = Date()) {
        pending = Entry(target: .device(deviceID), notedAt: now)
    }

    /// Returns the tapped target at most once. A second call returns nil even
    /// when the first delivered one; an entry older than `lifetime` returns
    /// nil (and is dropped) instead of hijacking the launch.
    mutating func consume(now: Date = Date()) -> NotificationLaunchTarget? {
        guard let entry = pending else { return nil }
        pending = nil
        return now.timeIntervalSince(entry.notedAt) <= Self.lifetime ? entry.target : nil
    }

    /// The selection path already placed the tap; nothing is left to replay.
    mutating func discard() {
        pending = nil
    }
}
