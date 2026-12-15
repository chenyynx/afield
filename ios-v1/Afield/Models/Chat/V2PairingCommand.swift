import Foundation

nonisolated enum V2PairingCommand {
    /// v1 connector login command. Mirrors web-v1 `formatCliLoginCommand`:
    /// self-hosted servers strip the `/api/control` suffix, official cloud
    /// hosts omit `--server` (the connector defaults to the cloud control plane).
    static func login(server: URL?) -> String {
        guard let server else { return "afield-connector login" }
        var cleaned = server.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = cleaned.range(of: #"/api/control/?$"#, options: [.regularExpression, .caseInsensitive]) {
            cleaned.removeSubrange(range)
        }
        while cleaned.hasSuffix("/") { cleaned.removeLast() }
        if let components = URLComponents(string: cleaned),
           components.path.isEmpty || components.path == "/",
           let host = components.host?.lowercased(),
           officialCloudHosts.contains(host) {
            return "afield-connector login"
        }
        return "afield-connector login --server \(cleaned)"
    }

    private static let officialCloudHosts: Set<String> = ["afield.pipicore.cn"]
}
