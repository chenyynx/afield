import Foundation
import AfieldData

/// Whether the shared finish cue may play for an authoritative turn end.
///
/// A stop tap suppresses the cue even when the authoritative idle wins the
/// race against the interrupt ack: the tap flag (`stopRequested`) is set
/// synchronously, the ack's `predictedIdle` may arrive later, and
/// `lastTurnEndWasStop` is only set from that ack. Without the two stop flags
/// the cue played its double pulse at the queued send after an interrupt
/// (device 2026-11-14).
///
/// The ended turn's status gates it too: every terminal status settles the
/// page (footer and band close), but only `completed` is a normal reply
/// completion. A stopped (`interrupted`) or failed (`error`) turn already has
/// its own signal — the stop tap's feedback, or the error row — so the cue
/// stays silent. A nil status (producer without the field) keeps the old rule.
nonisolated enum CompletionCue {
    static func allows(isOpeningReady: Bool, isFresh: Bool, isIdle: Bool,
                       lastTurnEndWasStop: Bool,
                       lastTurnEndStatus: V2TurnStatus? = nil,
                       stopRequested: Bool, predictedIdle: Bool) -> Bool {
        isOpeningReady && isFresh && isIdle
            && !lastTurnEndWasStop && !stopRequested && !predictedIdle
            && (lastTurnEndStatus == nil || lastTurnEndStatus == .completed)
    }
}
