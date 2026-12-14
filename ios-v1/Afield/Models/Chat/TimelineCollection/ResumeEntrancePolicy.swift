import Foundation
import CoreGraphics

/// 2026-12-08 LOG-3: returning to the app used to replace the whole window
/// and follow the 760 pt catch-up while the page was invisible
/// (`scenePhase == .inactive`, `pageRevealVisible = 0`), so the reader came
/// back to the end state with no visible transition. The away landing is
/// owned by `TimelineSceneFollowPolicy` (growth places directly instead of
/// springing); this policy decides when the page hides for that landing and
/// fades in on the next display frame.
///
/// Pure: the UIKit side supplies facts and performs the hide/reveal; every
/// decision here is covered by `ResumeEntranceTests`.
nonisolated enum ResumeEntrancePolicy {
    /// One switch for both layers (away landing and visible entrance). Off
    /// restores the pre-LOG-3 behaviour without a build.
    static let defaultsKey = "afield.timeline.resumeEntrance"

    static var isEnabled: Bool {
        enabled(stored: UserDefaults.standard.object(forKey: defaultsKey) as? Bool)
    }

    /// A missing defaults value means on (the switch ships enabled).
    static func enabled(stored: Bool?) -> Bool { stored ?? true }

    /// 2026-12-09: the visible half of the entrance (hide the page, fade it
    /// back in) is off by default. A reader who comes back inside the first
    /// seconds saw the old page, then a blank list, then the new one fade in,
    /// even though the content had been placed at the bottom behind the
    /// screen the whole time. The away landing above stays on (it is what
    /// makes the page already final when the reader returns); a replacement
    /// that lands in view is placed directly. `defaults write ... -bool YES`
    /// brings the fade back without a build.
    static let fadeDefaultsKey = "afield.timeline.resumeEntranceFade"

    static var isFadeEnabled: Bool {
        fadeEnabled(stored: UserDefaults.standard.object(forKey: fadeDefaultsKey) as? Bool)
    }

    /// A missing defaults value means off.
    static func fadeEnabled(stored: Bool?) -> Bool { stored ?? false }

    /// Where the hidden replacement came from.
    enum Trigger: String, Equatable {
        /// The presentation dropped rows that were on screen (opening trim,
        /// latest-page surgery, recovery snapshot).
        case windowReplaced
        /// New content at least half a viewport tall arrived.
        case largeGrowth
    }

    /// Why no entrance runs. Kept so the caller can name it in diagnostics.
    enum Suppression: String, Equatable {
        case disabled
        /// The visible fade switch is off (the shipped default).
        case fadeOff
        case reduceMotion
        case voiceOver
        /// The page is an off-screen tab page.
        case pageHidden
        /// The drawer / tab transition owns navigation.
        case navigationSuspended
        case outsideReturnWindow
        case pageNotShown
        /// A cold open's 0.22 s fade is still running: the page only just
        /// became visible, and a second hide would cut that fade short.
        case openingFadeInFlight
        case smallGrowth
    }

    enum Decision: Equatable {
        case entrance(Trigger)
        case none(Suppression)
    }

    struct Input: Equatable {
        var enabled: Bool
        var reduceMotion: Bool
        var voiceOver: Bool
        /// The page is an off-screen tab page.
        var pageHidden: Bool
        /// The drawer / tab transition owns navigation.
        var navigationSuspended: Bool
        /// The scene is away, or the app returned within
        /// `TimelineResumeScrollPolicy.windowSeconds`.
        var returnContext: Bool
        /// The page had already been shown. A cold open's own fade
        /// (`SessionOpenDeferral`) owns the first appearance; a second hide
        /// on top of it would blank the page twice.
        var pageShown: Bool
        /// `pageShown` became true less than `SessionOpenDeferral.fadeDuration`
        /// ago: the cold open's fade is still animating, and hiding now would
        /// cut it short and restart it.
        var openingFadeInFlight: Bool
        var windowReplacement: Bool
        /// New content since the reader's last known row, in points.
        var delta: CGFloat
        var visibleHeight: CGFloat
        /// The visible fade (`isFadeEnabled`). Declared last with a default
        /// so callers that predate the switch keep compiling.
        var fadeEnabled: Bool = true
    }

    /// Half a viewport of new content is a jump, not a follow. Smaller
    /// updates (a short `.inactive` blip, a trailing token) keep today's
    /// behaviour: no fade.
    static let growthFraction: CGFloat = 0.5
    /// Failure-open bound: once the scene is active the page is revealed by
    /// the next display frame, or at most this much later. A stalled frame
    /// must never leave the page hidden while the reader is looking at it.
    static let revealFallbackSeconds: TimeInterval = 0.5
    /// Absolute bound from the hidden frame: a missed scene edge must not
    /// keep the page hidden forever. Two seconds is the longest the body may
    /// stay blank even if every reveal path fails.
    static let maximumHiddenSeconds: TimeInterval = 2

    static func decide(_ input: Input) -> Decision {
        guard input.enabled else { return .none(.disabled) }
        guard input.fadeEnabled else { return .none(.fadeOff) }
        guard !input.reduceMotion else { return .none(.reduceMotion) }
        guard !input.voiceOver else { return .none(.voiceOver) }
        // These two are named separately from `outsideReturnWindow`: a hidden
        // tab page and a drawer transition are not "not returning".
        guard !input.pageHidden else { return .none(.pageHidden) }
        guard !input.navigationSuspended else { return .none(.navigationSuspended) }
        guard input.returnContext else { return .none(.outsideReturnWindow) }
        guard input.pageShown else { return .none(.pageNotShown) }
        guard !input.openingFadeInFlight else { return .none(.openingFadeInFlight) }
        if input.windowReplacement { return .entrance(.windowReplaced) }
        guard input.visibleHeight > 0,
              input.delta >= input.visibleHeight * growthFraction else {
            return .none(.smallGrowth)
        }
        return .entrance(.largeGrowth)
    }
}
