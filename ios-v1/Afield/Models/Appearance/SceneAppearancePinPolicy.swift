import Foundation

/// Pure decisions behind `SceneAppearancePin` (App/SceneAppearancePin.swift).
///
/// iOS renders the scene in the other appearance whenever it (re)takes the
/// app-switcher snapshot: it flips the trait to the opposite style, asks the
/// app to redraw, and flips back. Afield asks for such a re-take from the
/// background (`BackgroundSnapshotRefreshPolicy`), so since 2026-12-09 the
/// flip can reach the reader: the switcher card and the first frame on
/// return render dark while the app runs in light (2026-12-12 report).
///
/// The same system behaviour hit React Native; its fix is the model here
/// (facebook/react-native#39439 — do not propagate appearance changes
/// received in the background; expo/exact#1059 does the same).
///
/// Pure: the modifier supplies the environment scheme and scene phase, and
/// the test target drives this state machine without SwiftUI.
nonisolated struct SceneAppearancePinPolicy: Equatable {
    enum Scheme: Equatable {
        case light
        case dark
    }

    enum Scene: Equatable {
        case active
        case inactive
        case background

        var isActive: Bool { self == .active }
    }

    /// How long after activation the environment is still treated as the
    /// system's snapshot work rather than a real change: the opposite value
    /// arrives during the return transition, immediately before the real one.
    static let settleSeconds: TimeInterval = 0.5

    /// What the UI renders. Nil until the first environment value, so a cold
    /// launch follows the environment exactly as before.
    private(set) var shown: Scheme?

    /// True while the scene is away or still settling after return; the
    /// window's interface style is pinned to `shown` during this window.
    private(set) var frozen = false

    private var lastConfirmed: Scheme?
    private var settling = false

    init() {}

    /// The environment colour scheme changed: a real system/preference change
    /// while active, or the snapshot flip while away or returning.
    mutating func environmentChanged(_ scheme: Scheme, scene: Scene) {
        guard shown != nil else {
            shown = scheme
            if scene.isActive { lastConfirmed = scheme }
            return
        }
        // The scene's snapshot work reports the other appearance; it must
        // not repaint the UI.
        guard scene.isActive, !settling else { return }
        shown = scheme
        lastConfirmed = scheme
    }

    /// scenePhase changed.
    mutating func sceneChanged(_ scene: Scene) {
        switch scene {
        case .active:
            settling = true
            frozen = true
            shown = lastConfirmed ?? shown
        case .inactive, .background:
            settling = false
            frozen = true
            shown = lastConfirmed ?? shown
        }
    }

    /// The settle window after activation ended: follow the environment
    /// again, which by now reports the real scheme.
    mutating func settleFinished(environment scheme: Scheme) {
        settling = false
        frozen = false
        shown = scheme
        lastConfirmed = scheme
    }

    /// The scheme the window style is pinned to while frozen.
    var pinnedWindowScheme: Scheme? { frozen ? shown : nil }
}
