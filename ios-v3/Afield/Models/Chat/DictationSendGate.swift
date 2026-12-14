import Foundation

/// The live-dictation session's send intent, as a pure state machine.
///
/// Sending during dictation is a two-step intent: the trailing key asks the
/// recognizer to finish, and the send replays only when that take ends
/// normally. Cancelling the take, a recognition failure, or leaving the
/// composer drops the intent — the editor meanwhile holds the pre-dictation
/// draft, so replaying the send would submit text the user never asked to
/// send (K-2, 2026-12-07: the old `pendingDictationSend` boolean was only
/// cleared by the replay itself, so every other ending fired it).
struct DictationSendGate {
    enum Phase: Equatable {
        /// No take in progress.
        case idle
        /// Recording or transcribing; a normal end keeps the text in the
        /// editor and never sends.
        case dictating
        /// The trailing key asked to send; the replay waits for the final
        /// transcript.
        case sending
    }

    private(set) var phase: Phase = .idle
    /// The editor's text when the take began; a cancelled take restores it.
    private(set) var baseText = ""

    var isActive: Bool { phase != .idle }

    /// Begins a take over `baseText`.
    mutating func start(baseText: String) {
        self.baseText = baseText
        phase = .dictating
    }

    /// The live draft inside a take: the pre-dictation text followed by the
    /// recognizer's current transcript.
    func draftText(transcript: String) -> String {
        baseText + transcript
    }

    /// The trailing key asked to send. Only this take ending normally may
    /// replay the send; any other event clears the intent first.
    mutating func sendTap() {
        guard isActive else { return }
        phase = .sending
    }

    /// The take ended normally (a final transcript or the controller's own
    /// completion). Returns whether the send that was waiting for it must
    /// replay, and clears the intent so a second ending can never send again.
    mutating func completed() -> Bool {
        let shouldSend = phase == .sending
        reset()
        return shouldSend
    }

    /// The user cancelled the take; the draft goes back to `baseText`.
    mutating func cancelled() { reset() }

    /// The recognizer reported a failure or the permission was denied: what
    /// was heard is not a transcript the user asked to send.
    mutating func failed() { reset() }

    /// The composer left the screen mid-take; no async completion may send.
    mutating func disappeared() { reset() }

    private mutating func reset() {
        phase = .idle
        baseText = ""
    }
}
