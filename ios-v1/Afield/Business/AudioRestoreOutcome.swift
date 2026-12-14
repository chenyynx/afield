import Foundation

/// The verdict of one silent-audio restore attempt, shared by
/// `SilentAudioKeeper` (which measures it) and `KeepAliveCoordinator` (which
/// acts on it).
///
/// The keeper used to report every interruption end as a restore; the
/// coordinator then dropped the location fallback even when the session or the
/// engine never came back, leaving the process with no keep-alive at all and a
/// diagnostics line that claimed otherwise. A restore is real only when all
/// three observable facts hold: the session was re-activated, the engine is
/// running, and — when a player exists — it is playing.
nonisolated enum AudioRestoreOutcome: Equatable, Sendable {
    case restored
    case failed(Failure)

    enum Failure: String, Equatable, Sendable {
        /// `AVAudioSession.setActive(true)` threw.
        case sessionActivation
        /// The engine is not running after the restart attempt.
        case engineNotRunning
        /// A player exists but is not playing after `play()`.
        case playerNotPlaying
    }

    /// `playerPlaying` is nil when the keeper has no player to inspect; the
    /// other two facts still decide the outcome.
    init(sessionActivated: Bool, engineRunning: Bool, playerPlaying: Bool?) {
        if !sessionActivated {
            self = .failed(.sessionActivation)
        } else if !engineRunning {
            self = .failed(.engineNotRunning)
        } else if playerPlaying == false {
            self = .failed(.playerNotPlaying)
        } else {
            self = .restored
        }
    }

    var isRestored: Bool {
        if case .restored = self { return true }
        return false
    }
}
