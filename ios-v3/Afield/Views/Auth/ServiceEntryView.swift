import SwiftUI

struct ServiceEntryView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @State private var showsPrivacyPolicy = false
    var onManualLogin: () -> Void = {}
    var onQRCodeLogin: () -> Void = {}

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                AfieldWordmark(height: AfieldWordmark.sidebarHeight * 28 / 24)
                    .foregroundStyle(AppTheme.primaryText(colorScheme))
                    .padding(.top, 20)

                LoginSharkView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, -16)

                Text(String(localized: "login.tagline"))
                    .font(.system(size: 24, weight: .regular))
                    .foregroundStyle(AppTheme.primaryText(colorScheme))
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 44)

                VStack(spacing: 8) {
                    LoginCapsuleButton(
                        title: String(localized: "QR Code Login"),
                        image: "anthropicon-camera",
                        prominent: true,
                        action: onQRCodeLogin
                    )
                    LoginCapsuleButton(
                        title: String(localized: "Manual Login"),
                        image: "anthropicon.key",
                        prominent: false,
                        action: onManualLogin
                    )
                }

                if let error = appState.authError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.top, 12)
                }

                privacyNotice
                    .padding(.top, 20)
                    .padding(.bottom, 8)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AppTheme.appBackground(colorScheme))
            .navigationTitle("")
        }
        .sheet(isPresented: $showsPrivacyPolicy) {
            PrivacyPolicySheet()
        }
    }

    private var privacyText: AttributedString {
        var policy = AttributedString(String(localized: "privacyPolicy.title"))
        policy.underlineStyle = .single
        return AttributedString(String(localized: "login.privacyNotice.prefix"))
            + policy
            + AttributedString(String(localized: "login.privacyNotice.suffix"))
    }

    private var privacyNotice: some View {
        Button { showsPrivacyPolicy = true } label: {
            Text(privacyText)
                .font(.caption)
                .foregroundStyle(AppTheme.secondaryText(colorScheme))
                .multilineTextAlignment(.center)
                .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
    }
}

/// Fixed black / white capsules of the sign-in screen (official app's
/// welcome buttons, IMG_0380): full-width, 48 pt, 14 pt label, no motion.
private struct LoginCapsuleButton: View {
    let title: String
    let image: String
    let prominent: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(image)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 16, height: 16)
                Text(title)
                    .font(.system(size: 14, weight: .medium))
            }
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(Capsule().fill(fill))
            .overlay {
                if !prominent {
                    Capsule().strokeBorder(AppTheme.primaryText(colorScheme).opacity(0.14), lineWidth: 1)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var fill: Color {
        prominent ? AppTheme.primaryText(colorScheme) : AppTheme.appBackground(colorScheme)
    }

    private var foreground: Color {
        prominent ? AppTheme.appBackground(colorScheme) : AppTheme.primaryText(colorScheme)
    }
}

#Preview {
    ServiceEntryView()
        .environment(AppState())
}
