import Foundation

/// Strict RFC 3986 query encoding.
///
/// `URLComponents.queryItems` percent-encodes `&`, `=` and spaces but leaves
/// `+` literal because it sits in the query's allowed character set. HTTP
/// query parsers (FastAPI/Starlette's `parse_qsl`) decode a literal `+` as a
/// space, so a workspace root such as `/srv/C++ 笔记` would reach the server
/// as `/srv/C  ··`. Query pairs are therefore assembled by hand from the
/// unreserved bytes only; both the HTTP transport and the WebSocket URLs use
/// this one encoder so the two channels cannot drift.
nonisolated enum URLQueryEncoding {
    /// RFC 3986 unreserved bytes only; everything else (including `/`, `:`,
    /// `+` and non-ASCII) is percent-encoded from its UTF-8 bytes.
    static func percentEncoded(_ value: String) -> String {
        var encoded = ""
        for byte in value.utf8 {
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x7E:
                encoded.append(Character(UnicodeScalar(byte)))
            default:
                encoded += String(format: "%%%02X", byte)
            }
        }
        return encoded
    }

    /// A full query string; a `nil` value becomes a bare `name` field.
    static func query(from items: [URLQueryItem]) -> String {
        items.map { item in
            let name = percentEncoded(item.name)
            guard let value = item.value else { return name }
            return "\(name)=\(percentEncoded(value))"
        }.joined(separator: "&")
    }
}
