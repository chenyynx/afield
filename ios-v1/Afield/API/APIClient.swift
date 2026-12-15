import AfieldClientCore
import Foundation

enum APIClientError: LocalizedError {
    case invalidServerURL
    case invalidResponse
    case server(status: Int, detail: String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .invalidServerURL:
            return String(localized: "Enter a valid server URL.")
        case .invalidResponse:
            return String(localized: "The server returned an invalid response.")
        case let .server(_, detail):
            return detail
        case let .decoding(detail):
            return detail
        }
    }
}

/// Small public-endpoint helper for the sign-in screen (announcements).
/// Authenticated account calls live on AfieldClientCore's AuthSession.
struct APIClient {
    let serverURL: URL

    init(serverURL: URL) {
        self.serverURL = serverURL
    }

    /// Public, unauthenticated; returns nil when the server has no enabled announcement.
    func announcement() async throws -> PublicAnnouncement? {
        let client = try ControlHTTPClient(baseURL: serverURL)
        let response = try await client.publicAnnouncement()
        guard let announcement = response.announcement else { return nil }
        let value = PublicAnnouncement(markdown: announcement.markdown, publishedAt: announcement.publishedAt)
        return value.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || value.publishedDate == nil ? nil : value
    }
}

extension URL {
    /// Normalizes a user-entered control-plane address while preserving any
    /// deployment path (for example `https://afield.pipicore.cn/api/control`).
    /// Bare hosts get https://; credentials, queries and fragments are rejected.
    static func controlServer(from value: String) throws -> URL {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw APIClientError.invalidServerURL }
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard var components = URLComponents(string: withScheme),
              let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty
        else {
            throw APIClientError.invalidServerURL
        }
        // A server address is an origin (+ optional path), never a credential
        // container; embedded userinfo would be persisted and echoed.
        guard (components.user ?? "").isEmpty, (components.password ?? "").isEmpty,
              components.query == nil, components.fragment == nil
        else {
            throw APIClientError.invalidServerURL
        }
        components.scheme = scheme
        let path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.path = path.isEmpty ? "" : "/" + path
        guard let url = components.url else { throw APIClientError.invalidServerURL }
        return url
    }
}

extension URL {
    func normalizedServerURL() -> URL {
        normalizedV2ServerURL()
    }
}
