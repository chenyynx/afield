import Foundation

/// Internal copy table for `V2RuntimeError.errorDescription`; the app keeps its
/// own `RuntimeLocalizedCopy` for presentation copy.
enum RuntimeLocalizedCopy {
    static func text(_ fallback: String, metadata: JSONValue, field: String = "labelKey", locale: Locale = .current, bundle: Bundle = .main) -> String {
        guard let key = metadata["i18n"]?[field]?.stringValue else { return fallback }
        let translated = String(localized: String.LocalizationValue(key), bundle: bundle, locale: locale)
        return translated == key ? fallback : translated
    }

    /// Runtime errors whose Connector copy is product copy, not a log line.
    /// Entries are looked up by CODE, never matched on message text.
    private static let runtimeErrorCopyKeys: [String: String] = [
        "claude_process_retired": "runtime.error.claudeProcessRetired",
    ]

    /// The catalog key this build would use for `code`, as the raw string, or
    /// nil when the code has no entry.
    static func runtimeErrorCopyKey(for code: String?) -> String? {
        guard let code else { return nil }
        return runtimeErrorCopyKeys[code]
    }

    /// The localized sentence for `code`, or nil when this build has no copy
    /// for it.
    static func runtimeErrorText(code: String?, params: JSONValue?, locale: Locale = .current, bundle: Bundle = .main) -> String? {
        guard let key = runtimeErrorCopyKey(for: code) else { return nil }
        let translated = String(localized: String.LocalizationValue(key), bundle: bundle, locale: locale)
        // An untranslated catalog hands the key back. That is not copy.
        guard translated != key else { return nil }
        return translated
    }
}
