import Foundation
import CoreGraphics

/// 2026-12-09: a page that left at the bottom returns, and the content
/// that reaches it only after the return (a dropped link recovering, a late
/// read) used to glide through several screens with the 0.2 s content
/// spring, so the reader watched the page race past. The approved design
/// is one slide to the bottom: a 0.4 s ease with no bounce, and when the
/// distance is over two screens the page first jumps to one screen above
/// the bottom (`TimelineSpringFollow.preplacedOffset`) and slides from
/// there. A touch stops the slide like any other motion; Reduce Motion
/// lands directly (the driver's existing rule).
///
/// Pure: the controller supplies the facts and arms the driver.
nonisolated enum CatchUpSlidePolicy {
    static let defaultsKey = "afield.timeline.catchUpSlide"

    static var isEnabled: Bool {
        enabled(stored: UserDefaults.standard.object(forKey: defaultsKey) as? Bool)
    }

    /// A missing defaults value means on.
    static func enabled(stored: Bool?) -> Bool { stored ?? true }

    /// A growth of half a viewport or more is a catch-up. Smaller growth (a
    /// trailing token, one more row) keeps the short content spring, which
    /// is what a live stream should feel like.
    static let minimumViewports: CGFloat = 0.5

    static func shouldSlide(enabled: Bool,
                            growth: CGFloat,
                            visibleHeight: CGFloat,
                            sceneAway: Bool) -> Bool {
        guard enabled, !sceneAway, visibleHeight > 0, growth.isFinite else { return false }
        return growth >= visibleHeight * minimumViewports
    }

    /// Growth of this change: the new total minus what an earlier change in
    /// the same window already measured.
    static func growth(newContentHeight: CGFloat, alreadyMeasured: CGFloat?) -> CGFloat {
        max(0, newContentHeight - (alreadyMeasured ?? 0))
    }
}
