import Foundation

/// Whether the notification half of the background keep-alive ladder may run.
///
/// The ladder holds the process with silent audio (coarse location below
/// that); starting it on the login screen burns battery for an account that
/// has nothing to notify about, and the Audio background mode that makes the
/// audio level possible is exactly what App Store review rejects when it only
/// serves that purpose. All four facts must hold: the user asked for
/// notifications, the OS granted them, an account is signed in, and that
/// account's services exist to poll with.
///
/// Phone control is a separate branch (`phoneBridgeKeepAlive` in
/// `AppState.setAppInBackground`): it must survive cases this policy rejects,
/// so it does not pass through here.
nonisolated enum BackgroundKeepAlivePolicy {
    static func notificationsKeepAlive(
        isEnabled: Bool,
        authorizationGranted: Bool,
        isSignedIn: Bool,
        hasServices: Bool
    ) -> Bool {
        isEnabled && authorizationGranted && isSignedIn && hasServices
    }
}
