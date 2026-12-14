import Foundation
import CoreGraphics

/// 2026-12-08 LOG-3: while the scene is not active (background, control
/// centre, app switcher) content under a following page lands directly and
/// the Mover never runs — the same rule the 2026-12-07 return design applied
/// to `.background`, now extended to `.inactive` (and to the hidden frame of
/// the visible entrance). The replacement is already at its final position
/// when the page becomes visible; `ResumeEntrancePolicy` owns the fade.
///
/// Pure: `TimelineAnchorDriver` feeds it the live flags; `ResumeEntranceTests`
/// pins the four placements without a scroll view.
nonisolated enum TimelineSceneFollowPolicy {
    enum ContentChangeAction: Equatable {
        /// Write the placement target in this frame (no spring).
        case placeDirect
        /// Follow the bottom with the normal content spring.
        case move
        /// Leave the page alone (the reader owns the position).
        case leave
    }

    /// What `TimelineAnchorDriver.contentChanged()` does for the current
    /// scene and placement. The rule order mirrors the pre-2026-12-08 code
    /// exactly, with `sceneInactive` beside `sceneInBackground` and the
    /// entrance landing beside `landsContentInstantly`.
    static func contentChangeAction(
        placement: TimelineAnchorPlacement,
        sceneInactive: Bool,
        sceneInBackground: Bool,
        entranceLanding: Bool = false,
        landsContentInstantly: Bool,
        openingArrived: Bool
    ) -> ContentChangeAction {
        if placement == .end,
           landsContentInstantly || sceneInBackground || sceneInactive || entranceLanding {
            return .placeDirect
        }
        if !openingArrived { return .placeDirect }
        return placement == .end ? .move : .leave
    }

    /// A display-link tick stops the Mover while its motion cannot be seen
    /// (suspended under a drawer/tab transition, or the scene away).
    static func stopsMotionOnTick(suspended: Bool,
                                  sceneInactive: Bool,
                                  entranceLanding: Bool) -> Bool {
        suspended || sceneInactive || entranceLanding
    }

    /// When that tick stops an explicit return (back-to-top, back-to-bottom,
    /// status-bar tap) because the scene is away, the page lands on the
    /// return's target. The return pre-places one viewport short and glides
    /// the rest; stopping it without landing left the page a full screen off
    /// its destination (timeline gate 2026-12-09: the CI simulator stays
    /// `.inactive`, so both returns stopped 810 pt short). A content follow
    /// keeps its own away rule (`contentChangeAction`), and a stop under a
    /// drawer/tab suspension keeps the previous behaviour.
    static func landsTargetOnTickStop(sceneInactive: Bool,
                                      entranceLanding: Bool,
                                      isContentMove: Bool) -> Bool {
        !isContentMove && (sceneInactive || entranceLanding)
    }
}
