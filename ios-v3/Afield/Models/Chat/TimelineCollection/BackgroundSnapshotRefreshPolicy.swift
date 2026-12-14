import Foundation

/// 2026-12-09: the system takes the app-switcher / return snapshot when the
/// scene enters the background. Content that keeps arriving afterwards (the
/// kept-alive session link, roughly the first 20 s) lands at the bottom
/// behind the screen, but the snapshot the reader sees first on return is
/// still the leave-time frame: old page, then the live page replaces it.
/// `UIApplication.requestSceneSessionRefresh` asks the system to take a new
/// snapshot of the scene; this policy decides when the controller asks.
///
/// Pure: the controller supplies the facts and calls UIKit. The request is a
/// hint with no delivery guarantee (the system schedules it), so the cap
/// keeps a streaming turn from asking on every token.
nonisolated enum BackgroundSnapshotRefreshPolicy {
    static let defaultsKey = "afield.timeline.backgroundSnapshotRefresh"

    static var isEnabled: Bool {
        enabled(stored: UserDefaults.standard.object(forKey: defaultsKey) as? Bool)
    }

    /// A missing defaults value means on.
    static func enabled(stored: Bool?) -> Bool { stored ?? true }

    /// Trailing debounce: the request fires once growth has paused this long,
    /// so a streaming reply is captured at its latest state, not its first.
    static let settleSeconds: TimeInterval = 1

    /// A stream that never pauses still gets a request: a pending one is not
    /// pushed back once it has waited this long.
    static let maxWaitSeconds: TimeInterval = 4

    /// Requests per background period (about 20 s of kept-alive link).
    static let maximumRequests = 6

    static func shouldSchedule(enabled: Bool,
                               sceneInBackground: Bool,
                               requestsThisBackground: Int) -> Bool {
        enabled && sceneInBackground && requestsThisBackground < maximumRequests
    }

    /// Whether a pending request is left alone (true) or pushed back by a
    /// new growth (false).
    static func keepsPending(waitedSeconds: TimeInterval) -> Bool {
        waitedSeconds >= maxWaitSeconds
    }
}
