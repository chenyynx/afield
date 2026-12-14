import Foundation

/// Pure translation between a timeline's measured geometry and the content
/// offset that rests at its bottom.
///
/// `UIScrollView` reports the resting bottom as
/// `contentHeight - containerHeight + bottomInset`; when the content is shorter
/// than the visible area that value falls above the reader's resting top
/// (`-topInset`), so it is clamped there instead of producing a negative
/// overscroll. `TimelineHistoryPosition` uses the same clamp for its origin
/// (`max(-topInset, offsetY)`), and the two must agree or a prepended page
/// would land with a residual jump.
nonisolated enum TimelineOffsetTarget {
    static func restingTopOffset(topInset: CGFloat) -> CGFloat { -topInset }

    static func visibleHeight(containerHeight: CGFloat, topInset: CGFloat, bottomInset: CGFloat) -> CGFloat {
        max(0, containerHeight - topInset - bottomInset)
    }

    static func isSubViewport(contentHeight: CGFloat, containerHeight: CGFloat,
                              topInset: CGFloat, bottomInset: CGFloat) -> Bool {
        contentHeight <= visibleHeight(containerHeight: containerHeight, topInset: topInset, bottomInset: bottomInset)
    }

    static func bottomOffset(contentHeight: CGFloat, containerHeight: CGFloat,
                             topInset: CGFloat, bottomInset: CGFloat) -> CGFloat {
        let restingTop = restingTopOffset(topInset: topInset)
        guard !isSubViewport(contentHeight: contentHeight, containerHeight: containerHeight,
                              topInset: topInset, bottomInset: bottomInset) else { return restingTop }
        return max(restingTop, contentHeight - containerHeight + bottomInset)
    }

    static func clamped(_ proposed: CGFloat, contentHeight: CGFloat, containerHeight: CGFloat,
                        topInset: CGFloat, bottomInset: CGFloat) -> CGFloat {
        let bottom = bottomOffset(contentHeight: contentHeight, containerHeight: containerHeight,
                                  topInset: topInset, bottomInset: bottomInset)
        return min(max(proposed, restingTopOffset(topInset: topInset)), bottom)
    }
}

/// Where a page that was following the bottom lands when the app returns to
/// the foreground (2026-12-07 回前台设计). Only the background → foreground
/// path uses it; ordinary stream following and tab switches do not.
nonisolated enum TimelineResumeScrollPolicy {
    enum Decision: String, Equatable {
        /// The reader had left `.end` (reading): nothing moves.
        case stay
        /// The reader had left `.end`: follow to the bottom.
        case bottom
    }

    /// How long after the return content may still decide the landing
    /// (a reconnect plus the recovery read). Matches
    /// `StreamingRevealResumeWindow.catchUpTimeout`; not measured (UNVERIFIED).
    static let windowSeconds: TimeInterval = 5

    /// Hysteresis around "one screen" (b2065). No longer decides the
    /// landing (2026-12-07: a page that left at `.end` always returns to the
    /// bottom); kept so the diagnostic log can say how much arrived.
    static let screenHysteresis: CGFloat = 0.15

    /// Where `newContentHeight` sits against one screen, for the log:
    /// `below` (< 85 %), `band` (85–115 %) or `above`.
    enum Band: String, Equatable {
        case below
        case band
        case above
    }

    static func band(newContentHeight: CGFloat, visibleHeight: CGFloat,
                     hysteresis: CGFloat = screenHysteresis) -> Band {
        guard visibleHeight > 0 else { return .below }
        if newContentHeight > visibleHeight * (1 + hysteresis) { return .above }
        if newContentHeight >= visibleHeight * (1 - hysteresis) { return .band }
        return .below
    }

    static func decide(leftAtEnd: Bool,
                       newContentHeight: CGFloat,
                       visibleHeight: CGFloat,
                       hysteresis: CGFloat = screenHysteresis) -> Decision {
        // 2026-12-07: a page that left at `.end` always lands at the bottom.
        // The earlier "> one screen anchors the first new row" verdict
        // pulled a page that had already followed to the bottom in the
        // background back up to the middle (b2068 log 07:50:38: offset
        // 7995 → 6335 with 2266 pt of new content against a 588 pt
        // viewport). The height arguments stay for the log and tests.
        _ = (newContentHeight, visibleHeight, hysteresis)
        return leftAtEnd ? .bottom : .stay
    }

    /// Whether a `bottom` verdict ends the landing window. With the session
    /// link connected at the return, the background applies already carried
    /// everything that arrived while away: the verdict is final and later
    /// reveal growth only follows the bottom (re-deciding on that growth was
    /// b2063's late fly). A link that dropped while away (closed after the
    /// 20 s background read, or by iOS) still waits for recovery rows.
    static func bottomIsFinal(socketConnectedAtReturn: Bool) -> Bool {
        socketConnectedAtReturn
    }
}
