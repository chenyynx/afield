import UIKit

/// Minimal application delegate: installs the notification-centre delegate
/// early and bridges the APNs remote-notification callbacks.
///
/// `UNUserNotificationCenter` must have its delegate in place before
/// `didFinishLaunching` returns. A delegate installed later (for example from
/// a SwiftUI `.onAppear`) is too late for a cold launch: iOS does not deliver
/// the tapped notification to `didReceive` at all, and the app falls through
/// to the saved selection instead of the tapped session. OpenMinis carries the
/// same fix as `T-notification-tap-vs-launch-session`.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        JPushAdapter.shared.onRegistrationID = { registrationID in
            Task { @MainActor in
                NotificationService.shared.handleJPushRegistrationID(registrationID)
            }
        }
        // Privacy: do not initialize the JPush SDK while notifications are
        // disabled; enabling them later starts it from NotificationService.
        if NotificationSettings.isEnabled {
            JPushAdapter.shared.startIfConfigured(launchOptions: launchOptions)
        }
        NotificationService.shared.activate()
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        // Forward the APNs token to JPush (if configured) so it can bind the
        // registration id to this device; then persist the hex token and
        // notify the signed-in registration controller. Token bytes are never
        // logged.
        JPushAdapter.shared.registerAPNsDeviceToken(deviceToken)
        NotificationService.shared.handleRemoteDeviceToken(deviceToken)
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        NotificationService.shared.handleRemoteRegistrationFailure(error)
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        NotificationService.shared.handleRemoteNotification(userInfo)
        // No content fetch happens here; complete promptly so background
        // delivery budget is not wasted.
        completionHandler(.noData)
    }
}
