import Foundation

/// The watched session's socket across the app's background edge
/// (2026-12-07, aligned with the official client's `BackgroundReader`).
///
/// Official (1.261202.19, RE round-bg-resume-20261207 §1.3–1.4, E): when the
/// app goes to the background the chat stream keeps reading under a UIKit
/// background task (`BackgroundTaskAssertion`) with a 20 s limit task
/// (`Duration` 20.0 s). The limit, or iOS ending the background task, calls
/// `onFinish` → `updateConnection(false)`: the connection becomes
/// `.unattached` and the stream closes. The return re-attaches.
///
/// Afield keeps one user switch on top of that ("Keep the current session
/// updating in background", `NotificationSettings.sessionSocketEnabled`,
/// default off): on, the socket is never closed by Afield (iOS suspending the
/// process ends it, and `resume()` reconnects); off, the official 20 s close.
nonisolated enum BackgroundSessionRead {
    /// Official `BackgroundReader` limit (E: Duration lo 0x158e460913d00000,
    /// hi 1 = 20.0 s).
    static let limitSeconds: TimeInterval = 20

    enum EndReason: String, Equatable {
        /// The 20 s limit ran out.
        case timeout
        /// iOS's expiration handler ended the background task first.
        case expired
        /// iOS refused the background task (`beginBackgroundTask` returned
        /// `.invalid`); official `isTaskRefused`.
        case refused
        /// The app came back before either.
        case foreground
    }

    enum Action: String, Equatable {
        /// Close the kept session socket now.
        case closeSocket
        /// Leave it: the foreground's `resume()` takes over, or the user's
        /// switch keeps it until iOS suspends the process.
        case keepSocket
    }

    /// What the end of the background read does to the kept socket.
    static func action(on reason: EndReason, keepAlive: Bool) -> Action {
        switch reason {
        case .foreground:
            return .keepSocket
        case .timeout, .expired, .refused:
            return keepAlive ? .keepSocket : .closeSocket
        }
    }

    /// The read's phases (official `Phase { reading, finished, idle }`). Only
    /// the first end counts: a timeout after an expiry (or a foreground after
    /// a timeout) changes nothing.
    struct State: Equatable {
        enum Phase: Equatable {
            case idle
            case reading(startedAt: TimeInterval)
            case finished(EndReason)
        }

        private(set) var phase: Phase = .idle

        var isReading: Bool {
            if case .reading = phase { return true }
            return false
        }

        /// Starts a read; false when one is already running (official
        /// `isReading` early return).
        mutating func begin(at now: TimeInterval) -> Bool {
            guard !isReading else { return false }
            phase = .reading(startedAt: now)
            return true
        }

        /// Ends the running read. Returns the reason and how long it read,
        /// or nil when no read was running.
        mutating func end(_ reason: EndReason, at now: TimeInterval)
            -> (reason: EndReason, seconds: TimeInterval)? {
            guard case let .reading(startedAt) = phase else { return nil }
            phase = .finished(reason)
            return (reason, max(0, now - startedAt))
        }

        /// Whether the limit has run out at `now`.
        func limitReached(at now: TimeInterval,
                          limit: TimeInterval = BackgroundSessionRead.limitSeconds) -> Bool {
            guard case let .reading(startedAt) = phase else { return false }
            return now - startedAt >= limit
        }

        /// Back to idle at the foreground edge (official: attention ≠ away
        /// stops the reader, `phase = idle`).
        mutating func reset() { phase = .idle }
    }
}
