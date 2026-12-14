// Server + account scope identity for LocalCache.
//
// The legacy `LocalCache.forAccount(_:)` layout keys only by account ID, so the same
// account ID on two servers shared one cache directory. Scope identity hashes the
// normalized server origin and account ID into a stable, filesystem-safe directory name;
// URL paths, queries and fragments are ignored so path-level tokens never enter paths.

import CryptoKit
import Foundation

public struct LocalCacheScope: Sendable, Hashable {
    /// Normalized server origin (`scheme://host[:port]`), with default ports omitted.
    public let serverOrigin: String
    public let accountID: String
    /// Lower-case SHA-256 hex over the length-prefixed origin and account ID.
    public let key: String

    public init(serverURL: URL, accountID: String) {
        let origin = Self.normalizedOrigin(of: serverURL)
        self.serverOrigin = origin
        self.accountID = accountID
        self.key = Self.scopeKey(origin: origin, accountID: accountID)
    }

    private static func normalizedOrigin(of url: URL) -> String {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let scheme = (components?.scheme ?? url.scheme ?? "").lowercased()
        let host = (components?.host ?? url.host ?? "").lowercased()
        var port = components?.port ?? url.port
        if (scheme == "http" && port == 80) || (scheme == "https" && port == 443) {
            port = nil
        }
        guard !host.isEmpty else {
            return scheme.isEmpty ? "" : "\(scheme)://"
        }
        let hostPart: String
        if host.contains(":") && !host.hasPrefix("[") {
            hostPart = "[\(host)]"
        } else {
            hostPart = host
        }
        if let port {
            return "\(scheme)://\(hostPart):\(port)"
        }
        return "\(scheme)://\(hostPart)"
    }

    private static func scopeKey(origin: String, accountID: String) -> String {
        // Length prefixes keep the two fields unambiguous without trusting delimiters.
        let material = "\(origin.utf8.count):\(origin)|\(accountID.utf8.count):\(accountID)"
        return SHA256.hash(data: Data(material.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
