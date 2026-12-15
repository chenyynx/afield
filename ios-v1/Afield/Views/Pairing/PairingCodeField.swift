import SwiftUI

/// Eight-character Crockford Base32 device-login code input (`XXXX-XXXX`),
/// matching the server's `/auth/device/claim` user-code format.
struct PairingCodeField: View {
    @Binding var code: String
    private static let alphabet = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    var body: some View {
        TextField(
            String(localized: "XXXX-XXXX"),
            text: Binding(
                get: { Self.formatted(code) },
                set: { code = Self.sanitize($0) }
            )
        )
        .textFieldStyle(.plain)
        .font(.system(.largeTitle, design: .monospaced).weight(.medium))
        .tracking(4)
        .multilineTextAlignment(.center)
        .keyboardType(.asciiCapable)
        .textContentType(.oneTimeCode)
        .textInputAutocapitalization(.characters)
        .autocorrectionDisabled()
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityLabel(String(localized: "dashboard.pairDevice.codeLabel"))
    }

    static func sanitize(_ raw: String) -> String {
        let cleaned = raw.uppercased()
            .replacingOccurrences(of: "O", with: "0")
            .replacingOccurrences(of: "I", with: "1")
            .replacingOccurrences(of: "L", with: "1")
            .filter { alphabet.contains($0) }
        return String(cleaned.prefix(8))
    }

    static func formatted(_ raw: String) -> String {
        let text = sanitize(raw)
        guard text.count > 4 else { return text }
        let index = text.index(text.startIndex, offsetBy: 4)
        return "\(text[..<index])-\(text[index...])"
    }
}
