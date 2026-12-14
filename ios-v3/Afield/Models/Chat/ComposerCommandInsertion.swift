import Foundation

/// Where a picked skill/command goes when it enters the composer.
///
/// Selecting a row used to replace whatever the user had already written: the
/// native editor assigned the capsule token as the whole `attributedText`, and
/// the headless fallback overwrote `draft.text` with `/name`. The written body
/// must survive, so the token is inserted at the front of the document — not
/// at the caret — because `SlashIntent` only reads a command from the start of
/// the draft. One space follows the token, then the untouched body.
///
/// The one draft that is still replaced is the card's own suggestion token
/// (`existing` is exactly a command-like `/token` with no suffix): that is the
/// autocomplete flow, whose contract is turning `/comp` into `/compact `.
///
/// Pure and shared by both insertion paths: the mounted native editor
/// (`ComposerEditorController.insertCommandToken`) and the headless fallback
/// (`SessionChatModel.complete`).
struct ComposerCommandInsertion: Equatable {
    /// The composed canonical draft text: `/name ` then the kept body.
    let text: String
    /// Caret position in `text`, i.e. an offset into the **canonical plain
    /// text**, in UTF-16 units. Only plain-text consumers may use it. A mounted
    /// editor must not: its document replaces the canonical `"/name "` prefix
    /// with one attachment character plus one space, so this offset overruns
    /// or misplaces the body. Convert with
    /// `nativeCaret(bodyCaret:bodyLength:prefixLength:replacedExisting:)`.
    let caret: Int
    /// True when `existing` was the card's own slash token and is replaced
    /// instead of kept.
    let replacedExisting: Bool

    /// - Parameters:
    ///   - existing: the draft body, in canonical text (inline command tokens
    ///     already expanded back to `/name`).
    ///   - command: the chosen command/skill id, without the leading slash.
    ///   - caret: the current caret (selection start) in `existing`, in UTF-16
    ///     units. Out-of-range values clamp into the body; the inserted prefix
    ///     shifts a kept caret right by its own length.
    static func compose(existing: String, command: String, caret: Int) -> ComposerCommandInsertion {
        let token = "/\(command) "
        let tokenLength = token.utf16.count
        if isSuggestionToken(existing) {
            return ComposerCommandInsertion(
                text: token, caret: tokenLength, replacedExisting: true)
        }
        let bodyLength = (existing as NSString).length
        let clampedCaret = min(max(caret, 0), bodyLength)
        return ComposerCommandInsertion(
            text: token + existing,
            caret: tokenLength + clampedCaret,
            replacedExisting: false)
    }

    /// Caret for the mounted editor, in the units of its attributed string.
    /// The inserted prefix is one attachment character plus one space, not the
    /// canonical "/name " — handing the canonical caret to UITextView
    /// overruns or misplaces the body.
    ///
    /// - Parameters:
    ///   - bodyCaret: the selection start the user had in the document before
    ///     the insert, in the attributed string's UTF-16 units.
    ///   - bodyLength: the length of that document, in the same units.
    ///   - prefixLength: the length of the inserted prefix in those units
    ///     (one attachment plus one space is 2).
    ///   - replacedExisting: true when the body was the card's own slash
    ///     token and was discarded; the caret then sits right after the
    ///     prefix. Otherwise the kept body shifts right by `prefixLength`.
    static func nativeCaret(bodyCaret: Int, bodyLength: Int,
                           prefixLength: Int, replacedExisting: Bool) -> Int {
        if replacedExisting { return prefixLength }
        let safeBodyLength = max(bodyLength, 0)
        let clampedCaret = min(max(bodyCaret, 0), safeBodyLength)
        return prefixLength + clampedCaret
    }

    /// The exact draft shape the card completes on: a command-like slash token
    /// with an empty suffix and no newline. This is the autocomplete flow; the
    /// caret trigger (`ComposerSlashTrigger`) decides when the card opens, but
    /// only this whole-draft shape is replaced instead of kept.
    private static func isSuggestionToken(_ existing: String) -> Bool {
        guard let intent = SlashIntent(existing) else { return false }
        return intent.isCommandLike && intent.suffix.isEmpty && !intent.multiline
    }
}
