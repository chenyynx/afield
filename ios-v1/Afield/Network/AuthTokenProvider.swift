import AfieldClientCore
import Foundation
import Synchronization

nonisolated protocol AuthTokenProvider: Sendable {
    func accessToken() async throws -> String?
}

nonisolated struct StaticAuthTokenProvider: AuthTokenProvider {
    let token: String?

    func accessToken() async throws -> String? {
        token
    }
}

/// A token refresh changes authentication for the next request without replacing
/// the account's repositories, drafts, pagination or active navigation state.
nonisolated final class MutableAuthTokenProvider: AuthTokenProvider {
    private let token: Mutex<String?>
    init(token: String) { self.token = Mutex(token) }
    func update(_ token: String?) { self.token.withLock { $0 = token } }
    func accessToken() async throws -> String? { token.withLock { $0 } }
}

/// Bridges the legacy v2 transport onto the shared v1 AuthSession so its
/// requests receive single-flight refreshed tokens instead of a frozen string.
nonisolated struct AuthSessionTokenProvider: AuthTokenProvider {
    let auth: AuthSession

    func accessToken() async throws -> String? {
        do {
            return try await auth.validAccessToken()
        } catch let error as ControlHTTPError where error.isAuthFailure {
            throw HTTPError.unauthorized
        }
    }
}
