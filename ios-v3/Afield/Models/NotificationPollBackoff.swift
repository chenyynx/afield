import Foundation

/// Client-side stance for the background notification long poll.
///
/// The server (`server/agent_server/api/dashboard_stream.py`) answers a
/// `wait` request immediately whenever its projection holds a record id
/// outside the caller's `known` list, and it truncates `known` to its newest
/// 128 ids. The previous loop kept only `suffix(64)` of the response — the
/// *oldest* 64, because the projection is ordered newest first — so a
/// projection with 65 or more records put an unseen id back into every
/// request: the 25 s hold degenerated into a busy loop that re-read the full
/// session inventory and latest assistant text on every round trip.
///
/// This type owns the two client-side counters that close the loop:
///
/// * `known` keeps the newest `knownIDLimit` ids of the last response, so a
///   projection that fits the server cap is wholly deduped and the server can
///   hold again. A projection larger than the cap still answers at once (the
///   server drops ids beyond 128), which no client can change; the backoff
///   below bounds that case instead.
/// * A round that returned immediately and taught nothing new backs off 1 s,
///   2 s, 4 s, then 5 s. A new id, or a response the server actually held,
///   resets the counter, so a real notification waits at most one backoff
///   step (≤5 s).
nonisolated struct NotificationPollBackoff: Equatable, Sendable {
    /// Injectable numbers; tests pin the ladder without waiting on a clock.
    struct Tuning: Equatable, Sendable {
        /// First sleep after an immediate round that learned nothing.
        var initialDelay: TimeInterval = 1
        /// Cap for the growing sleep; also bounds background notification delay.
        var maximumDelay: TimeInterval = 5
        /// The server's `known` cap. Keeping the newest 128 ids matches it;
        /// more would be dropped server-side and only lengthen the URL.
        var knownIDLimit: Int = 128

        init(initialDelay: TimeInterval = 1,
             maximumDelay: TimeInterval = 5,
             knownIDLimit: Int = 128) {
            self.initialDelay = initialDelay
            self.maximumDelay = maximumDelay
            self.knownIDLimit = knownIDLimit
        }
    }

    var tuning: Tuning

    /// Ids to send as `known` on the next request, newest first.
    private(set) var known: [String] = []
    /// Every id any response in this polling session has carried. The
    /// immediate-return signal is "the projection holds nothing I have not
    /// seen", not "nothing I sent last time": a projection beyond the 128-id
    /// cap contains ids that never fit the request but are not new either.
    private var seen: Set<String> = []
    /// Consecutive immediate rounds that taught no new id.
    private(set) var consecutiveImmediateEmptyRounds = 0

    init(tuning: Tuning = Tuning()) {
        self.tuning = tuning
    }

    /// Folds one completed response into the counters and returns the seconds
    /// to sleep before the next request. `responseIDs` must be in server
    /// order (newest first); `wasImmediate` says the response arrived before
    /// the requested hold expired.
    @discardableResult
    mutating func ingest(responseIDs: [String], wasImmediate: Bool) -> TimeInterval {
        let learned = responseIDs.contains { !seen.contains($0) }
        seen.formUnion(responseIDs)
        known = Array(responseIDs.prefix(tuning.knownIDLimit))

        guard wasImmediate, !learned else {
            consecutiveImmediateEmptyRounds = 0
            return 0
        }
        consecutiveImmediateEmptyRounds += 1
        // Clamp the exponent before shifting so a pathological tuning cannot
        // overflow; the delay cap is reached long before the default does.
        let doublings = min(consecutiveImmediateEmptyRounds - 1, 8)
        return min(tuning.initialDelay * Double(1 << doublings), tuning.maximumDelay)
    }
}
