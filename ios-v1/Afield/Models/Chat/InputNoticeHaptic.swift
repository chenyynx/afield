import Foundation

/// Whether a mounted composer notice may play its warning cue.
///
/// The tab shell keeps every visited page mounted and flips
/// `shellTabVisible` instead of removing it (F-B3), so an `InputNoticeView`
/// in a hidden tab still runs `onAppear` / `onChange` when a source lands and
/// would buzz from off screen. A cue belongs to the page the reader is
/// looking at — the same gate `CompletionFeedback` keeps (pp 2026-11-27).
///
/// The visibility gate runs before `claim`, so a hidden page neither vibrates
/// nor consumes the popup window `HapticGate` shares with every other
/// surface; otherwise a notice arriving on a background tab would silence the
/// cue of the notice the user is actually shown. A silent success (a
/// toast-off success fallback) is information, not an input error, and never
/// claims either.
@MainActor
enum InputNoticeHaptic {
    static func shouldPlay(visible: Bool, isSilentSuccess: Bool,
                           statusAllowed: Bool, claim: () -> Bool) -> Bool {
        guard visible, !isSilentSuccess, statusAllowed else { return false }
        return claim()
    }
}
