import Foundation
import UIKit

#if canImport(JPush)
import JPush
#endif

/// Pluggable JPush (极光推送) adapter for the iOS push channel.
///
/// When the official JPush SDK is linked (SPM product `JPush`, 6.3.0) and
/// `Info.plist` provides `AFIELDJPushAppKey`, this adapter initializes JPush
/// once notifications are enabled, forwards the APNs device token, and hands
/// the JPush `registrationID` to `NotificationService` so `PushCoordinator`
/// can upload it when the server selects `ios_route == "jpush"`.
///
/// When the SDK is not linked or the AppKey is empty this compiles as a
/// clean no-op; direct APNs and the local notification fallback still work.
@MainActor
final class JPushAdapter {
    static let shared = JPushAdapter()

    var onRegistrationID: ((String) -> Void)?

    private var started = false

    var isSDKLinked: Bool {
        #if canImport(JPush)
        return true
        #else
        return false
        #endif
    }

    var configuredAppKey: String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "AFIELDJPushAppKey") as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var configuredChannel: String {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "AFIELDJPushChannel") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "AppStore" : raw
    }

    /// Initializes the JPush SDK at most once, only when an AppKey is
    /// configured and the user has notifications enabled. Safe to call from
    /// launch and again when the user turns notifications back on.
    func startIfConfigured(launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) {
        #if canImport(JPush)
        guard !started, let appKey = configuredAppKey else { return }
        started = true
        #if DEBUG
        let isProduction = false
        #else
        let isProduction = true
        #endif
        // The SDK declares `NSDictionary *` (imported as `[AnyHashable: Any]?`);
        // convert the UIKit launch-options dictionary explicitly instead of
        // relying on an implicit key-type bridge.
        let options: [AnyHashable: Any]? = launchOptions.map { dictionary in
            Dictionary(uniqueKeysWithValues: dictionary.map { key, value in
                (AnyHashable(key.rawValue), value)
            })
        }
        JPUSHService.setup(
            withOption: options,
            appKey: appKey,
            channel: configuredChannel,
            apsForProduction: isProduction
        )
        JPUSHService.registrationIDCompletionHandler { [weak self] code, registrationID in
            Task { @MainActor in
                guard let self else { return }
                let trimmed = registrationID?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard code == 0, !trimmed.isEmpty else {
                    ClientDiagnosticsLog.shared.record(
                        kind: "push.jpush",
                        detail: [
                            "registered": "0",
                            "code": String(code),
                        ],
                        dedupe: true)
                    return
                }
                self.onRegistrationID?(trimmed)
            }
        }
        ClientDiagnosticsLog.shared.record(
            kind: "push.jpush",
            detail: [
                "started": "1",
                "production": isProduction ? "1" : "0",
            ],
            dedupe: true)
        #else
        _ = launchOptions
        #endif
    }

    /// Forwards the APNs device token to JPush so it can bind the
    /// registrationID to this device's APNs token.
    func registerAPNsDeviceToken(_ deviceToken: Data) {
        #if canImport(JPush)
        guard started, configuredAppKey != nil else { return }
        JPUSHService.registerDeviceToken(deviceToken)
        #else
        _ = deviceToken
        #endif
    }
}
