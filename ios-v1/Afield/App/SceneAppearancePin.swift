import Observation
import SwiftUI
import UIKit

/// Keeps the app on the appearance the reader last saw while iOS re-renders
/// the scene for an app-switcher snapshot, and through the return transition.
///
/// The 2026-12-09 background snapshot refresh
/// (`BackgroundSnapshotRefreshPolicy`) asks iOS to re-take the switcher
/// snapshot while the scene is away. That re-take flips the interface style
/// to render the other appearance, and without a guard the app repaints dark:
/// the switcher card and the first frame on return showed dark in a light app
/// (2026-12-12). The countermeasure follows React Native's fix for the same
/// system behaviour (facebook/react-native#39439): ignore appearance changes
/// received while the scene is away, then re-sync once it is back.
struct SceneAppearancePin: ViewModifier {
    let appearance: AppAppearance

    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = SceneAppearancePinModel()

    func body(content: Content) -> some View {
        content
            // What SwiftUI-drawn content reads. A forced appearance wins;
            // otherwise the pinned value stands in for the snapshot flip.
            .environment(\.colorScheme, appearance.colorScheme ?? model.shown ?? systemScheme)
            // What UIKit-backed content (TextKit rows, composers, sheets)
            // reads. Pinned before the snapshot while the scene is away.
            .background { WindowInterfaceStyleAnchor(style: windowStyle) }
            .onChange(of: systemScheme, initial: true) { _, scheme in
                model.environmentChanged(scheme, scenePhase: scenePhase)
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                model.sceneChanged(phase)
            }
    }

    private var windowStyle: UIUserInterfaceStyle {
        if let forced = appearance.colorScheme { return forced.uiStyle }
        guard let pinned = model.pinnedWindowScheme else { return .unspecified }
        return pinned.uiStyle
    }
}

/// Owns the settle timer; the decisions live in `SceneAppearancePinPolicy`
/// so the test target can drive the same state machine.
@MainActor @Observable
final class SceneAppearancePinModel {
    private(set) var shown: ColorScheme?
    private(set) var pinnedWindowScheme: ColorScheme?

    @ObservationIgnored private var policy = SceneAppearancePinPolicy()
    @ObservationIgnored private var latest: ColorScheme = .light
    @ObservationIgnored private var settleTask: Task<Void, Never>?

    func environmentChanged(_ scheme: ColorScheme, scenePhase: ScenePhase) {
        latest = scheme
        policy.environmentChanged(scheme.pinScheme, scene: scenePhase.pinScene)
        sync()
        ClientDiagnosticsLog.shared.record(
            kind: "appearance.pin.env",
            detail: ["scheme": scheme.pinName,
                     "scene": scenePhase.pinName,
                     "shown": pinName(shown),
                     "frozen": String(policy.frozen)],
            dedupe: false)
    }

    func sceneChanged(_ phase: ScenePhase) {
        policy.sceneChanged(phase.pinScene)
        settleTask?.cancel()
        settleTask = nil
        if phase == .active {
            scheduleSettle(attempt: 0)
        }
        sync()
        ClientDiagnosticsLog.shared.record(
            kind: "appearance.pin.scene",
            detail: ["phase": phase.pinName,
                     "shown": pinName(shown),
                     "frozen": String(policy.frozen)],
            dedupe: false)
    }

    /// The opposite value can outlive one settle window (it is delivered
    /// during the return transition). Wait one more window before adopting a
    /// scheme that disagrees with the pinned one, so a genuine change made
    /// while away still lands after about a second.
    private func scheduleSettle(attempt: Int) {
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(SceneAppearancePinPolicy.settleSeconds))
            guard let self, !Task.isCancelled else { return }
            if attempt == 0, let shown = self.shown, self.latest != shown {
                self.scheduleSettle(attempt: 1)
                return
            }
            self.policy.settleFinished(environment: self.latest.pinScheme)
            self.sync()
            ClientDiagnosticsLog.shared.record(
                kind: "appearance.pin.settle",
                detail: ["scheme": self.latest.pinName,
                         "shown": pinName(self.shown),
                         "attempt": String(attempt)],
                dedupe: false)
        }
    }

    private func sync() {
        shown = policy.shown.map { $0 == .dark ? .dark : .light }
        pinnedWindowScheme = policy.pinnedWindowScheme.map { $0 == .dark ? .dark : .light }
    }

    private func pinName(_ scheme: ColorScheme?) -> String {
        guard let scheme else { return "none" }
        return scheme == .dark ? "dark" : "light"
    }
}

/// Pins the window's interface style. A SwiftUI sheet's UIKit chrome and the
/// TextKit rows resolve colours from the window trait, not from the SwiftUI
/// environment, so the environment pin alone cannot keep them out of the
/// snapshot flip. The anchor lives in the background of the content and
/// follows the modifier's computed style.
private struct WindowInterfaceStyleAnchor: UIViewRepresentable {
    let style: UIUserInterfaceStyle

    func makeUIView(context: Context) -> WindowStyleView {
        let view = WindowStyleView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: WindowStyleView, context: Context) {
        view.apply(style)
    }

    final class WindowStyleView: UIView {
        private var style: UIUserInterfaceStyle = .unspecified

        func apply(_ style: UIUserInterfaceStyle) {
            guard self.style != style else { return }
            self.style = style
            window?.overrideUserInterfaceStyle = style
            let sceneStyle = window?.windowScene?.traitCollection.userInterfaceStyle ?? .unspecified
            ClientDiagnosticsLog.shared.record(
                kind: "appearance.pin.window",
                detail: ["style": style.pinName,
                         "scene": sceneStyle.pinName],
                dedupe: false)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            window?.overrideUserInterfaceStyle = style
        }
    }
}

private extension ColorScheme {
    var pinScheme: SceneAppearancePinPolicy.Scheme { self == .dark ? .dark : .light }
    var pinName: String { self == .dark ? "dark" : "light" }
    var uiStyle: UIUserInterfaceStyle { self == .dark ? .dark : .light }
}

private extension ScenePhase {
    var pinScene: SceneAppearancePinPolicy.Scene {
        switch self {
        case .active: .active
        case .inactive: .inactive
        case .background: .background
        default: .inactive
        }
    }

    var pinName: String {
        switch self {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        default: "unknown"
        }
    }
}

private extension UIUserInterfaceStyle {
    var pinName: String {
        switch self {
        case .light: "light"
        case .dark: "dark"
        case .unspecified: "unspecified"
        @unknown default: "unknown"
        }
    }
}
