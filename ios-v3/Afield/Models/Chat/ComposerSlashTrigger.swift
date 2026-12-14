import Foundation

/// The slash token under the composer caret.
///
/// pp 2026-12-07: typing `/` into a composer that already had a written body
/// never opened the command card. The panel parsed the whole draft as one
/// `SlashIntent`, which only matches a draft that is exactly `/token`; any
/// prose before the slash made the panel invisible. The trigger is instead the
/// whitespace-delimited slash token that ends at the caret, wherever that sits
/// in the draft.
///
/// Pure string parsing, so the panel and the unit tests share one contract.
/// The caret arrives in canonical UTF-16 units: the draft expands an inline
/// skill capsule back to `/name` (`ComposerEditorController.canonicalCaret`).
nonisolated enum ComposerSlashTrigger {
    /// The characters `SlashIntent.isCommandLike` accepts after the slash,
    /// case-insensitively (`a-z0-9_:.-`).
    private static let allowed = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_:.-")
    /// The first character of a token must be alphanumeric
    /// (`SlashIntent.isCommandLike`); punctuation only continues a command.
    private static let leading = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")

    /// The query of the slash token that ends at `caret`, or nil.
    ///
    /// - `caret` is a UTF-16 offset into `text`; out-of-range values clamp into
    ///   the string.
    /// - The token is the whole whitespace-delimited run around the caret and
    ///   must start with `/`, so a slash needs a word boundary before it and a
    ///   path such as `/Users/me` never matches at any caret position — its
    ///   internal slash is not a command character.
    /// - A bare `/` (or a slash followed only by a token that ends at the
    ///   caret) returns `""`; the caller shows the full catalog.
    /// - A draft that already anchors a command with arguments (`/old body
    ///   /ne`) returns nil: picking a row would insert a second token in front
    ///   of the anchored one.
    static func query(in text: String, caret: Int) -> String? {
        let source = text as NSString
        let clamped = min(max(caret, 0), source.length)
        let token = tokenRange(in: source, around: clamped)
        // The prefix before the caret must contain the slash itself; a caret
        // sitting on or before the slash has no query yet.
        guard clamped > token.location else { return nil }
        let tokenText = source.substring(with: token)
        guard tokenText.hasPrefix("/") else { return nil }
        let body = tokenText.dropFirst()
        guard body.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        if let first = body.unicodeScalars.first, !leading.contains(first) { return nil }
        // Command already anchored at the document start with arguments: the
        // body is its suffix, not a second command.
        if let intent = SlashIntent(text), !intent.suffix.isEmpty { return nil }
        let query = source.substring(with: NSRange(
            location: token.location + 1,
            length: clamped - token.location - 1
        ))
        return query.lowercased()
    }

    /// The maximal non-whitespace run containing `caret`; on whitespace or at
    /// the end of the text it is the run that ends there. A caret inside a
    /// token (a path, say) gets the whole token, so validation also sees the
    /// characters after the caret.
    private static func tokenRange(in text: NSString, around caret: Int) -> NSRange {
        var start = caret
        while start > 0, !isWhitespace(text.character(at: start - 1)) { start -= 1 }
        var end = caret
        while end < text.length, !isWhitespace(text.character(at: end)) { end += 1 }
        return NSRange(location: start, length: end - start)
    }

    private static func isWhitespace(_ unit: unichar) -> Bool {
        // Lone surrogates are not valid scalars and are never whitespace.
        let scalar: Unicode.Scalar? = UnicodeScalar(unit)
        guard let scalar else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }
}
