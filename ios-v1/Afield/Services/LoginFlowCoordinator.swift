import AfieldClientCore
import AuthenticationServices
import Combine
import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Drives the browser-based sign-in flows behind Manual Login:
/// - OIDC mode: direct OIDC PKCE against the provider;
/// - local mode with an OAuth provider: `/auth/oauth/start` + callback exchange;
/// - local mode without OAuth: RFC 8628 device flow (web `/claim` page + polling).
@MainActor
final class LoginFlowCoordinator: NSObject, ObservableObject {
    private let callbackScheme = "afield"
    private var session: ASWebAuthenticationSession?
    private var attemptID: UUID?
    private var callback: AsyncResultGate<URL>?
    private var context: OAuthPresentationContext?
    private var pollTask: Task<Void, Never>?

    func signInWithBrowser(serverURL: URL, appState: AppState) async throws {
        let config = try await appState.loginConfig(for: serverURL)
        if config.authMode == "oidc" {
            try await signInWithOIDC(serverURL: serverURL, appState: appState)
        } else if config.oauthEnabled {
            try await signInWithServerOAuth(serverURL: serverURL, appState: appState)
        } else {
            try await signInWithDeviceFlow(serverURL: serverURL, authMode: config.authMode, appState: appState)
        }
    }

    func signInWithOIDC(serverURL: URL, appState: AppState) async throws {
        guard attemptID == nil else { throw OAuthLoginError.busy }
        try Task.checkCancellation()
        guard let window = activeAnchor() else { throw OAuthLoginError.presentationUnavailable }
        let attempt = UUID()
        attemptID = attempt; context = OAuthPresentationContext(anchor: window)
        defer { if attemptID == attempt { cancel() } }
        let pending = try await appState.beginOIDCLogin(serverURL: serverURL)
        try Task.checkCancellation()
        let callbackURL = try await callbackURL(for: pending.authorizeURL, attempt: attempt)
        try Task.checkCancellation()
        let code = try OAuthCallback.authorizationCode(
            callbackURL,
            expectedState: pending.state,
            host: "auth",
            path: "/oidc/callback"
        )
        try await appState.completeOIDCLogin(
            serverURL: serverURL,
            pending: pending,
            code: code,
            state: pending.state,
            showSignedInRoute: false
        )
    }

    private func signInWithServerOAuth(serverURL: URL, appState: AppState) async throws {
        guard attemptID == nil else { throw OAuthLoginError.busy }
        try Task.checkCancellation()
        guard let window = activeAnchor() else { throw OAuthLoginError.presentationUnavailable }
        let attempt = UUID()
        attemptID = attempt; context = OAuthPresentationContext(anchor: window)
        defer { if attemptID == attempt { cancel() } }
        let start = try await appState.startServerOAuthLogin(serverURL: serverURL)
        guard let authorizeURL = URL(string: start.authorizeURL) else { throw OAuthLoginError.invalidAuthorizeURL }
        let callbackURL = try await callbackURL(for: authorizeURL, attempt: attempt)
        try Task.checkCancellation()
        let code = try OAuthCallback.authorizationCode(callbackURL, expectedState: start.state)
        try await appState.completeServerOAuthLogin(
            serverURL: serverURL,
            code: code,
            redirectURI: AuthSession.oauthRedirectURI,
            state: start.state,
            showSignedInRoute: false
        )
    }

    private func signInWithDeviceFlow(serverURL: URL, authMode: String?, appState: AppState) async throws {
        guard attemptID == nil else { throw OAuthLoginError.busy }
        try Task.checkCancellation()
        guard let window = activeAnchor() else { throw OAuthLoginError.presentationUnavailable }
        let attempt = UUID()
        attemptID = attempt; context = OAuthPresentationContext(anchor: window)
        defer { if attemptID == attempt { cancel() } }
        let start = try await appState.startDeviceLogin(serverURL: serverURL, clientName: currentDeviceName())
        guard let browserURL = URL(string: start.verificationURIComplete) ?? URL(string: start.verificationURI) else {
            throw OAuthLoginError.invalidAuthorizeURL
        }
        let gate = AsyncResultGate<AuthTokenResponse>()
        callback = nil
        let browser = ASWebAuthenticationSession(url: browserURL, callbackURLScheme: nil) { [weak self] _, error in
            Task { @MainActor in
                if self?.attemptID == attempt { self?.session = nil }
            }
            if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                // The user may have tapped Done right after approving on the web;
                // let the next poll tick win before treating it as a cancel.
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    gate.resolve(.failure(OAuthLoginError.cancelled))
                }
            } else if let error {
                gate.resolve(.failure(error))
            } else {
                gate.resolve(.failure(OAuthLoginError.invalidCallback))
            }
        }
        browser.presentationContextProvider = context
        browser.prefersEphemeralWebBrowserSession = false
        session = browser
        guard browser.start() else {
            session = nil
            throw OAuthLoginError.couldNotStart
        }
        let interval = max(1, start.interval)
        let deadline = Date().addingTimeInterval(TimeInterval(max(1, start.expiresIn)))
        pollTask = Task {
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(interval))
                    try Task.checkCancellation()
                    if Date() >= deadline {
                        gate.resolve(.failure(OAuthLoginError.deviceExpired))
                        return
                    }
                    switch try await appState.pollDeviceLogin(serverURL: serverURL, deviceCode: start.deviceCode) {
                    case .pending:
                        continue
                    case .approved(let tokens):
                        gate.resolve(.success(tokens))
                        return
                    case .denied:
                        gate.resolve(.failure(OAuthLoginError.deviceDenied))
                        return
                    case .expired:
                        gate.resolve(.failure(OAuthLoginError.deviceExpired))
                        return
                    }
                }
                gate.resolve(.failure(CancellationError()))
            } catch is CancellationError {
                gate.resolve(.failure(CancellationError()))
            } catch {
                gate.resolve(.failure(error))
            }
        }
        let tokens: AuthTokenResponse
        do {
            tokens = try await awaitGate(gate)
        } catch {
            pollTask?.cancel(); pollTask = nil
            cancelBrowser(attempt: attempt)
            throw error
        }
        pollTask?.cancel(); pollTask = nil
        cancelBrowser(attempt: attempt)
        try Task.checkCancellation()
        try await appState.completeDeviceLogin(
            serverURL: serverURL,
            response: tokens,
            authMode: authMode,
            showSignedInRoute: false
        )
    }

    func cancel() {
        callback?.resolve(.failure(CancellationError()))
        callback = nil
        pollTask?.cancel(); pollTask = nil
        let previous = session; session = nil; attemptID = nil; context = nil
        previous?.cancel()
    }

    private func cancelBrowser(attempt: UUID) {
        guard attemptID == attempt else { return }
        let previous = session
        session = nil
        previous?.cancel()
    }

    private func awaitGate(_ gate: AsyncResultGate<AuthTokenResponse>) async throws -> AuthTokenResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.install(continuation)
            }
        } onCancel: {
            gate.resolve(.failure(CancellationError()))
        }
    }

    private func activeAnchor() -> ASPresentationAnchor? {
        #if canImport(UIKit)
        return UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }.flatMap(\.windows).first(where: \.isKeyWindow)
        #elseif canImport(AppKit)
        return NSApplication.shared.keyWindow
        #else
        return nil
        #endif
    }

    private func callbackURL(for url: URL, attempt: UUID) async throws -> URL {
        let result = AsyncResultGate<URL>()
        callback = result
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                result.install(continuation)
                guard !Task.isCancelled else { result.resolve(.failure(CancellationError())); return }
                let browser = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { [weak self] url, error in
                    Task { @MainActor in
                        if self?.attemptID == attempt { self?.session = nil }
                    }
                    if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                        result.resolve(.failure(OAuthLoginError.cancelled))
                    } else if let error { result.resolve(.failure(error)) }
                    else if let url { result.resolve(.success(url)) }
                    else { result.resolve(.failure(OAuthLoginError.invalidCallback)) }
                }
                browser.presentationContextProvider = context
                browser.prefersEphemeralWebBrowserSession = false
                session = browser
                if !browser.start() {
                    session = nil; result.resolve(.failure(OAuthLoginError.couldNotStart))
                }
            }
        } onCancel: { result.resolve(.failure(CancellationError())) }
    }

    private func currentDeviceName() -> String {
        #if os(iOS)
        UIDevice.current.name
        #else
        Host.current().localizedName ?? "Afield iOS"
        #endif
    }
}

/// Retain the actual foreground window for this attempt. There is no fallback
/// window to manufacture if the user leaves the screen during authentication.
@MainActor private final class OAuthPresentationContext: NSObject, ASWebAuthenticationPresentationContextProviding {
    let anchor: ASPresentationAnchor
    init(anchor: ASPresentationAnchor) { self.anchor = anchor }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { anchor }
}
