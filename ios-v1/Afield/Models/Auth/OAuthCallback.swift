import AfieldClientCore
import Foundation

nonisolated enum OAuthLoginError: LocalizedError, Equatable {
    case cancelled, busy, presentationUnavailable, couldNotStart, invalidAuthorizeURL, invalidCallback, randomGenerationFailed, invalidToken
    case providerError(String)
    case deviceDenied, deviceExpired
    var errorDescription: String? {
        switch self {
        case .cancelled: String(localized: "Sign in was cancelled. You can try again.")
        case .busy: String(localized: "A sign-in attempt is already in progress.")
        case .presentationUnavailable: String(localized: "Return to the app and try signing in again.")
        case .couldNotStart: String(localized: "The secure sign-in browser could not open. Please try again.")
        case .invalidAuthorizeURL: String(localized: "The sign-in URL is invalid. Check the server address.")
        case .invalidCallback: String(localized: "The sign-in callback is missing, expired or does not match this attempt. Please sign in again.")
        case .invalidToken: String(localized: "The server did not return a valid sign-in token. Please try again.")
        case .randomGenerationFailed: String(localized: "A secure sign-in request could not be created. Please try again.")
        case .providerError(let message): String(localized: "Sign in was not completed: \(message)")
        case .deviceDenied: String(localized: "This login request was rejected.")
        case .deviceExpired: String(localized: "This login request expired. Scan a new QR code.")
        }
    }
}

nonisolated enum OAuthCallback {
    /// Validates the custom-scheme callback for the server OAuth flow
    /// (`afield://auth/callback`) or the direct OIDC flow
    /// (`afield://auth/oidc/callback`) and returns the authorization code.
    static func authorizationCode(
        _ url: URL,
        expectedState: String,
        host: String = "auth",
        path: String = "/callback"
    ) throws -> String {
        do {
            switch try OAuthCallbackParser.parse(url, expectedState: expectedState, host: host, path: path) {
            case .code(let code):
                return code
            case .cancelled:
                throw OAuthLoginError.cancelled
            case .providerError(let message):
                throw OAuthLoginError.providerError(message)
            }
        } catch is OAuthCallbackParseError {
            throw OAuthLoginError.invalidCallback
        }
    }
}
