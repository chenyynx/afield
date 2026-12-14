import CoreGraphics
import Foundation

/// How far the rows below a height change moved **on screen**, which is what
/// the reader sees when a row's height is corrected.
///
/// A row entirely above the viewport that grows by `delta` pushes every row
/// below it down in content space by `delta`. An exact compensation moves the
/// scroll offset by the same `delta`, so the rows the reader is looking at
/// stay where they are and the screen displacement is zero. The sign is what
/// makes this useful: a positive value means the rows under the finger moved
/// down, a negative one up — the "跳一下" of a scroll report.
///
/// The subtraction is load-bearing (pp 2026-12-09): adding the two terms
/// reports a perfectly compensated change as a jump of `2 * delta`.
nonisolated enum TimelineHeightChange {
    /// - Parameters:
    ///   - contentDelta: the change in content height, summed over the rows in
    ///     the batch.
    ///   - offsetDelta: the offset compensation applied in the same pass.
    static func visibleMove(contentDelta: CGFloat, offsetDelta: CGFloat) -> CGFloat {
        contentDelta - offsetDelta
    }
}
