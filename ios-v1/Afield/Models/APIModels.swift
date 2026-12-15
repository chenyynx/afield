import AfieldClientCore
import Foundation

enum UserRole: String, Codable, Hashable {
    case admin
    case member
}

/// App-facing account settings view of the control plane's AuthConfigResponse.
struct AuthConfig {
    let authMode: String
    let needsBootstrap: Bool
    let emailVerificationRequired: Bool
    let registrationOpen: Bool
    let oauthRegistrationOpen: Bool
    let oauthEnabled: Bool
    let oauthProviderLabel: String?
    let setupTokenExpiresAt: String?
    let serverTime: String
}

extension AuthConfig {
    init(core: AfieldClientCore.AuthConfigResponse) {
        self.init(
            authMode: core.authMode,
            needsBootstrap: core.needsBootstrap,
            emailVerificationRequired: core.emailVerificationRequired ?? false,
            registrationOpen: core.registrationOpen,
            oauthRegistrationOpen: core.oauthRegistrationOpen ?? false,
            oauthEnabled: core.oauthEnabled,
            oauthProviderLabel: core.oauthProviderLabel,
            setupTokenExpiresAt: core.setupTokenExpiresAt,
            serverTime: core.serverTime
        )
    }
}

struct AuthMe: Codable, Equatable {
    let userId: String
    let email: String?
    let displayName: String
    let emailVerified: Bool
    let role: UserRole
    let disabled: Bool
    let avatar: String?
    let serverTime: String

    var accountLabel: String {
        displayName.isEmpty ? (email ?? String(localized: "Account")) : displayName
    }
}

extension AuthMe {
    init(user: UserView) {
        self.init(
            userId: user.id,
            email: (user.email.isEmpty ? nil : user.email),
            displayName: user.displayName ?? user.label,
            emailVerified: user.emailVerified ?? false,
            role: UserRole(rawValue: user.role ?? "") ?? .member,
            disabled: user.disabled ?? false,
            avatar: user.avatarURL,
            serverTime: ISO8601DateFormatter().string(from: Date())
        )
    }
}

struct PublicAnnouncement: Decodable, Equatable, Identifiable {
    let markdown: String
    let publishedAt: String

    var id: String { publishedAt }
    var publishedDate: Date? { Self.parse(publishedAt) }

    static func parse(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
    }
}
