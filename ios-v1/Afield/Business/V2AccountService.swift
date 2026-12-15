import AfieldClientCore
import Foundation

/// Account settings backed by the shared v1 AuthSession (and the server's
/// `/auth/me/*` self-service endpoints) instead of the removed v2 account API.
struct V2AccountService {
    let auth: AuthSession

    func authConfig() async throws -> AuthConfig {
        return AuthConfig(core: try await auth.fetchCurrentServerAuthConfig())
    }

    func updateProfile(displayName: String) async throws -> AuthMe {
        let user = try await auth.updateProfile(
            displayName: displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        return AuthMe(user: user)
    }

    func sendEmailCode(email: String) async throws -> V2EmailCodeResponse {
        let response = try await auth.sendEmailCode(
            email: email.trimmingCharacters(in: .whitespacesAndNewlines),
            purpose: "bind"
        )
        return V2EmailCodeResponse(expiresIn: response.expiresIn, retryAfter: response.retryAfter)
    }

    func bindEmail(email: String, code: String?) async throws -> AuthMe {
        let user = try await auth.bindEmail(
            email: email.trimmingCharacters(in: .whitespacesAndNewlines),
            code: code?.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        return AuthMe(user: user)
    }

    func profile() async throws -> AuthMe {
        return AuthMe(user: try await auth.refreshCurrentUser(force: true))
    }

    /// Validates the avatar payload, then replaces the server-side account avatar.
    func updateAvatar(dataURL: String) async throws -> AuthMe {
        let normalizedDataURL = dataURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedDataURL.isEmpty else { throw V2BusinessError.emptyAvatar }
        return AuthMe(user: try await auth.updateAvatar(dataURL: normalizedDataURL))
    }

    /// Removes the server-side account avatar.
    func clearAvatar() async throws -> AuthMe {
        return AuthMe(user: try await auth.clearAvatar())
    }

    /// Validates the new password, then updates it on the server.
    func changePassword(newPassword: String, confirmation: String) async throws {
        guard newPassword.count >= 8 else { throw V2BusinessError.passwordTooShort }
        guard newPassword == confirmation else { throw V2BusinessError.passwordMismatch }
        try await auth.changePassword(newPassword: newPassword)
    }
}
