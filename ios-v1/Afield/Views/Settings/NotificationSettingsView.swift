import AfieldClientCore
import SwiftUI

/// Notification preferences. The server decides which session events deserve
/// a notification; these switches control display only. Background
/// keep-alive is unconditional while notifications are on.
struct NotificationSettingsView: View {
    @Environment(AppState.self) private var appState
    @AppStorage(NotificationSettings.enabledKey) private var enabled = true
    @AppStorage(NotificationSettings.previewKey) private var preview = true
    @AppStorage(NotificationSettings.sessionSocketKey) private var sessionSocket = false
    @AppStorage(NotificationSettings.foregroundKey) private var foreground = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        SettingsScreen(title: String(localized: "Notifications")) {
            SettingsSection(footer: notificationsFooter) {
                SettingsToggleRow(icon: "anthropicon.notification",
                                  title: String(localized: "Notifications"),
                                  isOn: $enabled)
                SettingsRowDivider()
                SettingsToggleRow(icon: "anthropicon.eye",
                                  title: String(localized: "Show message preview"),
                                  isOn: $preview,
                                  isEnabled: enabled)
            }

            SettingsSection(footer: String(localized: "This switch only keeps the conversation on screen updating while the app is in the background; notifications do not depend on it. Foreground notifications controls banners for other sessions while you are in the app.")) {
                SettingsToggleRow(icon: "anthropicon.notification",
                                  title: String(localized: "Keep the current session updating in background"),
                                  isOn: $sessionSocket,
                                  isEnabled: enabled)
                SettingsRowDivider()
                SettingsToggleRow(icon: "anthropicon.eye",
                                  title: String(localized: "Foreground notifications"),
                                  isOn: $foreground,
                                  isEnabled: enabled)
            }
        }
        .onChange(of: enabled) { _, isOn in
            if isOn {
                NotificationService.shared.requestAuthorization()
                appState.pushRegistration.syncRegistration(reason: "settings")
            } else {
                appState.pushRegistration.unregister(reason: "settings")
            }
        }
    }

    private var notificationsFooter: String {
        let base = String(localized: "Afield delivers notifications through remote push (APNs) when the server has it configured, and also keeps a local background fallback: while iOS lets the app run it polls for new activity and falls back to silent audio or coarse location if needed (it never reads or sends your location). This does not depend on the session switch below. If background execution is unavailable, it waits until the app opens again.")
        guard let status = remoteStatusText else { return base }
        return base + "\n" + status
    }

    private var remoteStatusText: String? {
        let controller = appState.pushRegistration
        let state = controller.state
        guard controller.lastSyncedAt != nil || state.activeRoute != .disabled else { return nil }
        switch state.activeRoute {
        case .apns:
            if state.lastError != nil {
                return String(localized: "Remote push: APNs registration failed; using local notifications only.")
            }
            if state.registeredToken == nil {
                return String(localized: "Remote push: APNs enabled; waiting for the device token.")
            }
            return String(localized: "Remote push: APNs connected.")
        case .jpush:
            if state.lastError != nil {
                return String(localized: "Remote push: JPush registration failed; using local notifications only.")
            }
            if state.routeUnsupported {
                return String(localized: "Remote push: JPush is not supported in this build; using local notifications only.")
            }
            if state.registeredToken == nil {
                return String(localized: "Remote push: JPush enabled; waiting for registration.")
            }
            return String(localized: "Remote push: JPush connected.")
        case .disabled:
            return String(localized: "Remote push: disabled by the server; using local notifications only.")
        }
    }
}
