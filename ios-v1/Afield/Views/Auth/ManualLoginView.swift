import AfieldClientCore
import SwiftUI
import UIKit

struct ManualLoginView: View {
    let appState: AppState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var loginFlow = LoginFlowCoordinator()
    @State private var path: [ServerLoginRoute] = []
    @State private var isClosing = false
    @State private var loginRequest: WebLoginRequest?
    @State private var statusMessage: String?
    /// A failed sign-in stays inside the form (notice redesign: a login
    /// failure is a form-level error, not a popup).
    @State private var inlineError: String?
    /// Bumped on every failure so the same error twice still buzzes once each.
    @State private var errorTick = 0

    static let cloudServer = "https://afield.pipicore.cn/api/control"

    var onDashboardRequested: () -> Void = {}

    var body: some View {
        NavigationStack(path: $path) {
            AuthScreen(title: String(localized: "Manual Login"), onCancel: close) {
                VStack(spacing: 16) {
                    AuthPrimaryButton(
                        title: String(localized: "Connect to Afield Cloud"),
                        systemImage: "cloud",
                        isLoading: isSigningIn,
                        disabled: isSigningIn,
                    ) {
                        startSignIn(server: Self.cloudServer)
                    }

                    AuthGlassButton(String(localized: "Connect to your self-hosted instance"), systemImage: "server.rack") {
                        statusMessage = nil
                        // A cloud failure must not follow the user onto the
                        // self-hosted form as if that form had failed.
                        inlineError = nil
                        path.append(.selfHosted)
                    }
                    .disabled(isSigningIn)

                    loginStatus
                }
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .navigationDestination(for: ServerLoginRoute.self) { route in
                switch route {
                case .selfHosted:
                    ServerAddressView(
                        isSigningIn: isSigningIn,
                        onCancel: close,
                        onConnect: { startSignIn(server: $0) },
                    ) {
                        loginStatus
                    }
                case let .password(serverURL):
                    ServerPasswordView(
                        appState: appState,
                        loginFlow: loginFlow,
                        serverURL: serverURL,
                        onCancel: close,
                        onSignedIn: { path.append(.success) },
                    )
                case .success:
                    AuthResultView(
                        title: String(localized: "Login Success"),
                        message: String(localized: "Your iPhone is signed in. Go to your dashboard to continue."),
                        buttonTitle: String(localized: "Go to Dashboard"),
                        buttonSystemImage: "arrow.right",
                        symbolName: "checkmark.circle.fill",
                        symbolColor: .green,
                        isLoading: isClosing,
                    ) {
                        guard !isClosing else { return }
                        isClosing = true
                        onDashboardRequested()
                    }
                    .navigationBarBackButtonHidden(true)
                }
            }
        }
        .task(id: loginRequest?.id) {
            if let request = loginRequest { await signIn(request) }
        }
        .onChange(of: path) { previous, next in
            if next.count < previous.count {
                cancelSignIn()
                statusMessage = nil
                inlineError = nil
            }
        }
        .onDisappear { cancelSignIn() }
        // The inline failure replaces the old routed notice; it keeps the
        // notice's single warning cue (claimed through the shared gate).
        .sensoryFeedback(.warning, trigger: errorTick) { _, _ in HapticGate.claimPopupHaptic() }
        .appSheetPresentation(.compact)
    }

    private var isSigningIn: Bool { loginRequest != nil }

    @ViewBuilder private var loginStatus: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isSigningIn {
                Button(String(localized: "Cancel Sign In"), action: cancelSignIn)
                    .font(.subheadline)
            }
            if let inlineError {
                Text(inlineError)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                if appState.authNeedsLocalNetworkSettings {
                    Button(String(localized: "Open Settings")) {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .font(.footnote.weight(.semibold))
                }
            }
            if let statusMessage { Text(statusMessage).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    private func startSignIn(server: String) {
        guard loginRequest == nil else { return }
        statusMessage = nil
        inlineError = nil
        loginRequest = WebLoginRequest(server: server)
    }

    private func cancelSignIn() {
        loginRequest = nil
        loginFlow.cancel()
    }

    private func close() {
        cancelSignIn()
        dismiss()
    }

    private func signIn(_ request: WebLoginRequest) async {
        // Snapshot the chosen server. Closing, going Back, or starting another
        // attempt invalidates late results before they can open a browser.
        defer { if loginRequest?.id == request.id { loginRequest = nil } }
        guard let url = await appState.checkServer(request.server) else {
            guard isCurrent(request) else { return }
            let title = appState.authNeedsLocalNetworkSettings
                ? String(localized: "Local Network Access")
                : String(localized: "Server Unavailable")
            let message = appState.authError ?? String(localized: "The server could not be reached.")
            inlineError = title + "\n" + message
            errorTick += 1
            return
        }
        guard isCurrent(request) else { return }
        do {
            let config = try await appState.loginConfig(for: url)
            guard isCurrent(request) else { return }
            if config.authMode == "oidc" {
                // OIDC deployments authenticate directly against the provider with PKCE.
                do {
                    try await loginFlow.signInWithOIDC(serverURL: url, appState: appState)
                    guard isCurrent(request) else { return }
                    if appState.me != nil { path.append(.success) }
                    else {
                        inlineError = String(localized: "Sign In Failed") + "\n"
                            + (appState.authError ?? String(localized: "The login could not be completed."))
                        errorTick += 1
                    }
                } catch is CancellationError { }
                catch OAuthLoginError.cancelled {
                    if isCurrent(request) { statusMessage = OAuthLoginError.cancelled.localizedDescription }
                } catch {
                    guard isCurrent(request) else { return }
                    inlineError = String(localized: "Sign In Failed") + "\n" + error.localizedDescription
                    errorTick += 1
                }
            } else {
                // Local mode: password sign-in and the browser flow (OAuth provider
                // when configured, RFC 8628 device flow otherwise) both live here.
                path.append(.password(url))
            }
        } catch {
            guard isCurrent(request) else { return }
            inlineError = String(localized: "Sign In Failed") + "\n" + error.localizedDescription
            errorTick += 1
        }
    }

    private func isCurrent(_ request: WebLoginRequest) -> Bool {
        !Task.isCancelled && loginRequest?.id == request.id
    }
}

private struct WebLoginRequest {
    let id = UUID()
    let server: String
}

private enum ServerLoginRoute: Hashable {
    case selfHosted
    case password(URL)
    case success
}

private struct ServerPasswordView: View {
    let appState: AppState
    let loginFlow: LoginFlowCoordinator
    let serverURL: URL
    let onCancel: () -> Void
    let onSignedIn: () -> Void

    @State private var email = ""
    @State private var password = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    @State private var task: Task<Void, Never>?

    private var normalizedEmail: String {
        email.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSubmit: Bool {
        !isSubmitting && !normalizedEmail.isEmpty && !password.isEmpty
    }

    var body: some View {
        AuthScreen(
            title: String(localized: "Log In"),
            subtitle: serverURL.absoluteString,
            onCancel: onCancel,
        ) {
            VStack(alignment: .leading, spacing: 16) {
                UnderlinedTextField(
                    placeholder: "Email",
                    text: $email,
                    keyboardType: .emailAddress,
                    textContentType: .emailAddress,
                    submitLabel: .next,
                )
                .disabled(isSubmitting)

                SecureField(String(localized: "Password"), text: $password)
                    .textFieldStyle(.plain)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(.password)
                    .font(.title3)
                    .padding(.vertical, 11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .bottom) { Divider() }
                    .submitLabel(.go)
                    .onSubmit { signInWithPassword() }
                    .disabled(isSubmitting)

                AuthPrimaryButton(
                    title: String(localized: "Log In"),
                    isLoading: isSubmitting,
                    disabled: !canSubmit,
                    action: { signInWithPassword() },
                )

                Button {
                    signInInBrowser()
                } label: {
                    Text(String(localized: "Continue in Browser"))
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .buttonStyle(.plain)
                .disabled(isSubmitting)

                if let errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(String(localized: "The server login opens in a secure web session. You can use password login or any OAuth provider configured on that server."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onDisappear {
            task?.cancel()
            task = nil
            loginFlow.cancel()
        }
    }

    private func signInWithPassword() {
        guard canSubmit else { return }
        errorMessage = nil
        isSubmitting = true
        task = Task {
            await appState.login(serverURL: serverURL, email: normalizedEmail, password: password)
            if Task.isCancelled { isSubmitting = false; return }
            isSubmitting = false
            if appState.me != nil { onSignedIn() }
            else { errorMessage = appState.authError ?? String(localized: "The login could not be completed.") }
        }
    }

    private func signInInBrowser() {
        guard !isSubmitting else { return }
        errorMessage = nil
        isSubmitting = true
        task = Task {
            do {
                try await loginFlow.signInWithBrowser(serverURL: serverURL, appState: appState)
                if Task.isCancelled { isSubmitting = false; return }
                isSubmitting = false
                if appState.me != nil { onSignedIn() }
                else { errorMessage = appState.authError ?? String(localized: "The login could not be completed.") }
            } catch is CancellationError {
                isSubmitting = false
            } catch OAuthLoginError.cancelled {
                isSubmitting = false
            } catch {
                isSubmitting = false
                errorMessage = error.localizedDescription
            }
        }
    }
}

private struct ServerAddressView<Status: View>: View {
    let isSigningIn: Bool
    let onCancel: () -> Void
    let onConnect: (String) -> Void
    @ViewBuilder let status: Status
    @State private var serverText = ""

    var body: some View {
        AuthScreen(
            title: String(localized: "Enter Server"),
            subtitle: String(localized: "Enter your server address, then sign in with the server's web login."),
            onCancel: onCancel,
        ) {
            VStack(alignment: .leading, spacing: 16) {
                UnderlinedTextField(
                    placeholder: "https://your-server.example.com",
                    text: $serverText,
                    keyboardType: .URL,
                    textContentType: .URL,
                    submitLabel: .continue,
                    onSubmit: connect,
                )
                .disabled(isSigningIn)

                AuthPrimaryButton(
                    title: String(localized: "Continue in Browser"),
                    isLoading: isSigningIn,
                    disabled: !canContinue,
                    action: connect,
                )

                status
                Text(String(localized: "The server login opens in a secure web session. You can use password login or any OAuth provider configured on that server."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var canContinue: Bool {
        !isSigningIn && !serverText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func connect() {
        guard canContinue else { return }
        onConnect(serverText)
    }
}

#Preview {
    ManualLoginView(appState: AppState())
}

private struct UnderlinedTextField: View {
    let placeholder: String
    @Binding var text: String
    var keyboardType: UIKeyboardType = .default
    var textContentType: UITextContentType? = nil
    var submitLabel: SubmitLabel = .done
    var onSubmit: () -> Void = {}

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .textInputAutocapitalization(.never)
            .keyboardType(keyboardType)
            .autocorrectionDisabled()
            .textContentType(textContentType)
            .submitLabel(submitLabel)
            .onSubmit(onSubmit)
            .font(.title3)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .bottom) {
                Divider()
            }
    }
}
