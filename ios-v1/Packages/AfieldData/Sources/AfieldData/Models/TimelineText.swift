import Foundation

/// Text helpers for timeline item decoding inside the model package. The app
/// keeps its own presentation helpers in the app module; the decoding logic is
/// mirrored here so `displayText` is computed without crossing modules.
enum TimelineText {
    static func first(_ values: JSONValue?...) -> String? {
        values.compactMap { $0?.stringValue }.first { !$0.isEmpty }
    }

    static func command(_ value: JSONValue?) -> String? {
        if let text = value?.stringValue { return text.isEmpty ? nil : text }
        if let parts = value?.arrayValue {
            let joined = parts.map { part in
                part.stringValue ?? Self.prettyJSON(part)
            }.joined(separator: " ")
            return joined.isEmpty ? nil : joined
        }
        return nil
    }

    static func path(_ raw: JSONValue) -> String? {
        first(raw["path"], raw["filePath"], raw["file"], raw["uri"])
    }

    static func displayPath(_ path: String, cwd: String?) -> String {
        guard let cwd, !cwd.isEmpty else { return path }
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        let root = cwd.replacingOccurrences(of: "\\", with: "/")
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        if normalized == root { return "." }
        return normalized.hasPrefix(root + "/") ? String(normalized.dropFirst(root.count + 1)) : path
    }

    static func message(_ value: String) -> String {
        // Every streamed version of a reply passes through here; one scan for
        // the shared marker prefix answers the common case without three searches.
        guard value.contains("\n\n[") else { return value }
        let ends = ["\n\n[Attached file: ", "\n\n[Failed to load attachment ", "\n\n[Attachments dropped "]
            .compactMap { value.range(of: $0)?.lowerBound }
        return ends.min().map { String(value[..<$0]).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) } ?? value
    }

    static func reasoning(_ raw: JSONValue) -> String {
        let summaries = raw["summaries"]?.arrayValue?.compactMap { first($0["text"]) } ?? []
        return summaries.isEmpty ? first(raw["rawText"], raw["text"], raw["summary"]) ?? "" : summaries.joined(separator: "\n\n")
    }

    private static func prettyJSON(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    /// The one-line marker's gate for reasoning text. Kept short deliberately
    /// (pp 2026-10-05): the marker row renders the title at lineLimit(1) in a
    /// monospaced font behind the 「思考：」 prefix, so a longer single line
    /// truncated with no way to expand; everything past this folds like the
    /// rest of the reasoning.
    static func inlineSummary(_ text: String) -> String? {
        guard !text.contains("\n"), !text.contains("\r") else { return nil }
        let plain = text.replacingOccurrences(of: "!?\\[([^\\]]*)\\]\\([^)]+\\)", with: "$1", options: .regularExpression)
            .replacingOccurrences(of: "[`*_~#>]", with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        return plain.count <= 30 ? (plain.isEmpty ? nil : plain) : nil
    }
}
