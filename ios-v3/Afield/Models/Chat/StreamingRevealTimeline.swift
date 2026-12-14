import Foundation

/// Pure reveal cursor for the official Chat-style streaming text.
///
/// The cursor advances continuously in "characters" (the caller's unit; Afield
/// uses UTF-16 offsets because the mask ranges feed `NSRange`/TextKit). The
/// timeline is deliberately free of UIKit so the pacing can be unit-tested
/// with a deterministic clock.
///
/// Official `RevealPacing` / `ReplyCursor` (1.261202.19, RE
/// round-bg-resume-20261207 §2.1–2.2, E): `charactersPerSecond = 320`,
/// `longestLagSeconds = 0.45`. Each update starts a segment at the shown
/// head `h` with `leastRate = max(backlog / longestLag, h < oldTotal ?
/// oldLeastRate : 0)`, and the head advances linearly at
/// `max(charactersPerSecond, leastRate)`: any backlog is shown within 0.45 s.
/// (Afield's previous three-segment 320 / 640 cps + 2 s exponential drain is
/// gone.) The official `waiting` term has no Afield counterpart (Afield has no
/// queued-but-unreceived count), so it is always 0 here.
nonisolated struct StreamingRevealTimeline: Equatable {
    struct Config: Equatable {
        /// Official `RevealPacing.charactersPerSecond` (E: 0x4074000000000000).
        var charactersPerSecond: Double = 320
        /// Official `RevealPacing.longestLagSeconds` (E: 0x3fdccccccccccccd).
        var longestLagSeconds: Double = 0.45
    }

    struct Segment: Equatable {
        var time: TimeInterval
        var total: Int
        var head: Double
        /// Official `segment.leastRate`: the catch-up rate that drains this
        /// segment's backlog within `longestLagSeconds`.
        var leastRate: Double = 0
    }

    var config: Config
    private(set) var segment: Segment?

    init(config: Config = Config()) {
        self.config = config
    }

    /// Total characters of the current anchor (0 before the first retarget).
    var total: Int { segment?.total ?? 0 }

    /// Anchor head: characters already shown when the current segment started.
    var head: Double { segment?.head ?? 0 }

    /// The rate the current segment advances at (characters per second).
    var rate: Double { max(config.charactersPerSecond, segment?.leastRate ?? 0) }

    /// A correction/recovery restarts the stream: the caller drops the
    /// timeline and retargets from the new text.
    mutating func reset() {
        segment = nil
    }

    /// Official `ReplyCursor.update` lead-in: the catch-up rate for a segment
    /// starting at `head` towards `total`.
    static func leastRate(total: Int, head: Double, previous: Segment?,
                          longestLag: Double) -> Double {
        let backlog = max(0, Double(total) - head)
        let drain = longestLag > 0 ? backlog / longestLag : .infinity
        let kept: Double
        if let previous, head < Double(previous.total) {
            kept = previous.leastRate
        } else {
            kept = 0
        }
        return max(drain, kept)
    }

    /// Anchor a new received-text total. Already-shown characters never move
    /// backwards; a shorter total (correction) clamps the head.
    mutating func retarget(total: Int, at now: TimeInterval) {
        let clampedTotal = max(total, 0)
        let current = shownThrough(at: now)
        let previousTotal = segment?.total ?? 0
        let head = min(max(Double(max(previousTotal, current)), 0),
                       Double(clampedTotal))
        let least = Self.leastRate(total: clampedTotal, head: head, previous: segment,
                                   longestLag: config.longestLagSeconds)
        segment = Segment(time: now, total: clampedTotal, head: head, leastRate: least)
    }

    /// Start a cursor at an explicit position. Used when a text first appears:
    /// everything already received is shown at once, because opening a page
    /// mid-stream must not replay the answer from its first character.
    mutating func anchor(total: Int, at now: TimeInterval, head: Int) {
        let clampedTotal = max(total, 0)
        let clampedHead = Double(min(max(head, 0), clampedTotal))
        let least = Self.leastRate(total: clampedTotal, head: clampedHead, previous: nil,
                                   longestLag: config.longestLagSeconds)
        segment = Segment(time: now, total: clampedTotal, head: clampedHead, leastRate: least)
    }

    /// Re-anchor a cursor at its **own** current position. Unlike `retarget`,
    /// the head follows `shownThrough(now)` rather than the previous total, so
    /// a paused cursor (see `StreamingRevealClock`) freezes where it stood and
    /// later anchors on a larger total resume from that point. `maxBacklog`
    /// bounds the lag of a hidden tab page: backlog beyond it is painted at
    /// once (a block) and only that window replays.
    mutating func reanchor(total: Int, at now: TimeInterval,
                           maxBacklog: Int? = nil) {
        let clampedTotal = max(total, 0)
        var head = min(max(Double(shownThrough(at: now)), 0), Double(clampedTotal))
        if let maxBacklog, maxBacklog >= 0 {
            head = max(head, Double(max(clampedTotal - maxBacklog, 0)))
        }
        let least = Self.leastRate(total: clampedTotal, head: head, previous: segment,
                                   longestLag: config.longestLagSeconds)
        segment = Segment(time: now, total: clampedTotal, head: head, leastRate: least)
    }

    /// Integer characters to display at `now`, using the official formula and
    /// `floor(position + 1e-9)`.
    func shownThrough(at now: TimeInterval) -> Int {
        guard let segment else { return 0 }
        let position = position(at: now, segment: segment)
        guard position.isFinite else { return segment.total }
        let floored = floor(position + 1e-9)
        guard floored.isFinite else { return segment.total }
        return min(max(Int(floored), 0), segment.total)
    }

    /// Continuous cursor position (official `ReplyCursor.head(now)`:
    /// `min(total, head + max(cps, leastRate) * (now - time))`).
    func position(at now: TimeInterval, segment: Segment) -> Double {
        let total = Double(segment.total)
        let elapsed = now - segment.time
        guard config.charactersPerSecond > 0 else { return total }
        if segment.head >= total || elapsed <= 0 {
            return min(segment.head, total)
        }
        let rate = max(config.charactersPerSecond, segment.leastRate)
        guard rate.isFinite else { return total }
        return min(total, segment.head + rate * elapsed)
    }
}

/// Wall-clock mapping for a reveal cursor.
///
/// The official `RevealDriver` keeps its progress in the content model and
/// only advances it while the page's frame source runs; a hidden page freezes
/// where it stood and continues from there when it returns (CANONICAL/29
/// §18). Afield's text pipeline publishes whole snapshots on applies, so the same
/// effect comes from sampling the cursor with a clock that stops while the
/// page is off screen: hidden time is accumulated and subtracted, and the
/// timeline never sees it.
nonisolated struct StreamingRevealClock: Equatable {
    private(set) var isVisible = true
    private var hiddenSince: TimeInterval?
    private var hiddenTotal: TimeInterval = 0

    init() {}

    mutating func setVisible(_ visible: Bool, at wall: TimeInterval) {
        guard visible != isVisible else { return }
        if visible {
            if let hiddenSince { hiddenTotal += max(0, wall - hiddenSince) }
            hiddenSince = nil
        } else {
            hiddenSince = wall
        }
        isVisible = visible
    }

    /// The reveal clock at `wall`. While hidden it reads the instant the page
    /// left; afterwards it continues from that instant.
    func now(at wall: TimeInterval) -> TimeInterval {
        if let hiddenSince { return hiddenSince - hiddenTotal }
        return wall - hiddenTotal
    }
}

/// One streaming text's reveal progress, in characters.
///
/// This is the Afield counterpart of the official `Progress.released`: the count
/// only grows, it survives batches because the owner keeps it, and a hidden
/// page freezes it. The cursor is **sampled**, not ticked: the Code page
/// draws whole-text snapshots per apply, so a display link would recompute a
/// prefix nothing re-renders. Sampling at the refresh cadence paints exactly
/// what that update can show.
nonisolated struct StreamingRevealCursor: Equatable {
    var config: StreamingRevealTimeline.Config
    /// Afield-only hidden-tab budget: a page hidden behind another tab freezes
    /// its clock, and on return backlog older than this many seconds (at the
    /// base rate) is painted at once; only the window replays, at the
    /// official pacing (which itself drains it within
    /// `Config.longestLagSeconds`). The official client has no hidden-page
    /// freeze (its clock keeps running), so this has no official value;
    /// 3 s is Afield's hand-tuned value (UNVERIFIED). An app return does not use
    /// it: text that arrived while the app was away is shown whole.
    var hiddenReplaySeconds: Double
    private(set) var timeline: StreamingRevealTimeline
    private(set) var clock = StreamingRevealClock()
    /// The first sample shows everything already received (see
    /// `StreamingRevealTimeline.anchor`).
    private var hasAnchored = false

    init(config: StreamingRevealTimeline.Config = StreamingRevealTimeline.Config(),
         hiddenReplaySeconds: Double = 3) {
        self.config = config
        self.hiddenReplaySeconds = hiddenReplaySeconds
        timeline = StreamingRevealTimeline(config: config)
    }

    var isVisible: Bool { clock.isVisible }

    var maxBacklogCharacters: Int {
        max(0, Int((config.charactersPerSecond * hiddenReplaySeconds).rounded()))
    }

    mutating func setVisible(_ visible: Bool, at wall: TimeInterval) {
        clock.setVisible(visible, at: wall)
    }

    /// Begin with only the last `maxBacklogCharacters` owed.
    ///
    /// Used when a text first appears while its page is off screen: the whole
    /// answer arrived behind the reader's back, so the return paints the older
    /// text at once (a block) and replays only the `hiddenReplaySeconds` tail
    /// at the official pacing (a hidden tab; an app return shows it whole).
    mutating func startFromTail(total: Int, at wall: TimeInterval) {
        let now = clock.now(at: wall)
        let clamped = max(total, 0)
        hasAnchored = true
        timeline = StreamingRevealTimeline(config: config)
        timeline.anchor(total: clamped, at: now,
                        head: max(0, clamped - maxBacklogCharacters))
    }

    /// Show all of `total` at once from now on (a skipped serial queue).
    mutating func showAll(total: Int, at wall: TimeInterval) {
        let now = clock.now(at: wall)
        let clamped = max(total, 0)
        hasAnchored = true
        timeline = StreamingRevealTimeline(config: config)
        timeline.anchor(total: clamped, at: now, head: clamped)
    }

    /// Characters of `total` that may be drawn now.
    mutating func revealedCount(total: Int, at wall: TimeInterval) -> Int {
        let now = clock.now(at: wall)
        if !hasAnchored {
            hasAnchored = true
            timeline.anchor(total: total, at: now, head: total)
        } else if timeline.total != total {
            timeline.reanchor(total: total, at: now,
                              maxBacklog: maxBacklogCharacters)
        }
        return min(timeline.shownThrough(at: now), max(total, 0))
    }

    /// The visible prefix of `text`.
    mutating func reveal(_ text: String, at wall: TimeInterval) -> String {
        let count = revealedCount(total: text.count, at: wall)
        return count >= text.count ? text : String(text.prefix(count))
    }
}

/// Which settled assistant messages may enter a tail replay on return.
///
/// Only a row that **first appeared while the page was off screen** may do
/// so. A row that was already in the window before the hide is text the
/// reader has seen; replaying it made 18 old messages animate on one return
/// (pp 2026-11-27, backlog 9698). A page that was never sampled while visible
/// cannot tell "new while away" from "existing", so it shows everything whole.
nonisolated enum StreamingRevealReplayPolicy {
    static func shouldReplay(isAssistantText: Bool,
                             hasSampledVisible: Bool,
                             isKnownRow: Bool,
                             hasCursor: Bool,
                             isResuming: Bool,
                             textEmpty: Bool) -> Bool {
        isAssistantText && hasSampledVisible && !isKnownRow
            && !hasCursor && isResuming && !textEmpty
    }

    /// Whether a row carries assistant text the reader could already have
    /// seen. Row *presence* is not enough: the turn's assistant row can exist
    /// with no text yet (or only tool calls) while the reply is still being
    /// generated. Marking that empty row as seen is what swallowed the replay
    /// for a reply that arrived while the reader was on another tab
    /// (pp 2026-11-27, after b1709).
    static func hasSeenText(isAssistantText: Bool, textEmpty: Bool) -> Bool {
        isAssistantText && !textEmpty
    }
}

/// Visual run granularity: official draws in runs of 24...64 characters and

/// waits at most 0.35 s for a run to fill. The generator mirrors the official
/// xorshift64 + splitmix sequence; the policy is pure so the gate can test it.
nonisolated struct StreamingRevealRunGenerator: Equatable {
    var range: ClosedRange<Int> = 24...64
    private var state: UInt64

    init(seed: UInt64 = 0) {
        // Official attach: (seed * 0x9E3779B97F4A7C15) | 1; reset: state = 1.
        let mixed = seed &* 0x9E3779B97F4A7C15 | 1
        state = mixed == 0 ? 1 : mixed
    }

    mutating func reset() {
        state = 1
    }

    mutating func nextRun() -> Int {
        var x = state
        x ^= x >> 12
        x ^= x << 25
        x ^= x >> 27
        state = x
        let value = x &* 0x2545F4914F6CDD1D
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(value % span)
    }
}

/// What the cell needs to run the reveal: the anchored timeline, the message's
/// character total, and whether the text itself has stopped growing.
nonisolated struct StreamingRevealState: Equatable {
    var timeline: StreamingRevealTimeline
    var total: Int
    var isTextComplete: Bool

    func shownThrough(at now: TimeInterval) -> Int {
        min(timeline.shownThrough(at: now), total)
    }

    func isCaughtUp(at now: TimeInterval) -> Bool {
        shownThrough(at: now) >= total
    }
}

nonisolated struct StreamingRevealRunPolicy: Equatable {
    var patience: TimeInterval = 0.35

    enum Decision: Equatable {
        case advance
        case wait
    }

    /// `waitingSince` is the first moment the caller observed a short run; nil
    /// means this is the first short observation (the caller starts waiting).
    func decision(released: Int,
                  target: Int,
                  nextRun: Int,
                  waitingSince: TimeInterval?,
                  now: TimeInterval) -> Decision {
        guard target > released else { return .wait }
        if target - released >= max(1, nextRun) { return .advance }
        guard let waitingSince else { return .wait }
        return now - waitingSince >= patience ? .advance : .wait
    }
}

/// Serial reveal across rows (2026-12-07 回前台设计).
///
/// The official client keeps one `ReplyCursor` per reply (`LiveReply` holds a
/// single value), so at most one stretch of body text is ever being drawn.
/// Afield keeps one cursor per wire row; on a return to the foreground every row
/// that owed characters used to replay at the same time. This picks the one
/// row whose cursor may advance; every other behind row waits with its clock
/// frozen (`StreamingRevealCursor.setVisible(false)`), so it continues from
/// the same character when its turn comes.
nonisolated enum StreamingRevealSerialQueue {
    /// Above this many owed characters across the queued rows (each already
    /// capped to its own lag budget, `StreamingRevealCursor.maxBacklogCharacters`
    /// = 320 cps × 3 s = 960), a return shows everything at once instead of
    /// playing a long queue. 1920 = two single-row budgets ≈ 6 s of serial
    /// playback at the base pace, roughly two iPhone screens of body text.
    /// The screen equivalence is an estimate (UNVERIFIED on device).
    static let skipBacklogCharacters = 1920

    struct Decision: Equatable {
        /// The row whose cursor runs, nil when nothing is behind.
        var active: String?
        /// Behind rows that wait for their turn, in queue order.
        var waiting: [String]
        /// Why `active` was chosen: `continue` (it was already playing),
        /// `priority` (it was playing when the page left), `order` (first in
        /// document order) or `none`.
        var reason: String
    }

    /// - Parameters:
    ///   - behindInOrder: rows that still owe characters, in document order.
    ///   - previousActive: the row that was playing at the last sample. It is
    ///     never pre-empted while it is still behind.
    ///   - priority: the row that was playing when the page left; it resumes
    ///     from its break point before any other queued row.
    static func decide(behindInOrder: [String],
                       previousActive: String?,
                       priority: String?) -> Decision {
        guard !behindInOrder.isEmpty else {
            return Decision(active: nil, waiting: [], reason: "none")
        }
        let active: String
        let reason: String
        if let previousActive, behindInOrder.contains(previousActive) {
            active = previousActive
            reason = "continue"
        } else if let priority, behindInOrder.contains(priority) {
            active = priority
            reason = "priority"
        } else {
            active = behindInOrder[0]
            reason = "order"
        }
        return Decision(active: active,
                        waiting: behindInOrder.filter { $0 != active },
                        reason: reason)
    }

    /// A return whose queued replay is too long shows every row whole.
    /// Only the resume window may skip: a live stream's own backlog is
    /// bounded by the per-row lag budget and plays as before.
    static func shouldSkipAll(isResuming: Bool, backlog: Int,
                              threshold: Int = skipBacklogCharacters) -> Bool {
        isResuming && backlog > threshold
    }
}

/// When the return-to-foreground window closes (path C of the 2026-12-07
/// investigation).
///
/// The window used to close on the first sample taken with the page visible.
/// A session whose socket was stopped while away (`V2SessionRepository.stop`
/// sets `.inactive`) only receives the missed rows after `resume()` has
/// reconnected and the recovery round has been reconciled; the repository
/// sets `.connected` after that reconcile. Rows that landed after the first
/// sample were then treated as live and painted whole. The window now stays
/// open until the session reads `.connected` again, bounded by a timeout so
/// an offline connector cannot keep it open forever.
nonisolated enum StreamingRevealResumeWindow {
    /// Upper bound from the page becoming visible. Chosen to cover a reconnect
    /// plus one recovery read on a mobile link; not measured (UNVERIFIED).
    static let catchUpTimeout: TimeInterval = 5

    enum Verdict: Equatable {
        case open
        case closeConnected
        case closeTimeout
    }

    static func verdict(isConnected: Bool,
                        secondsSinceVisible: TimeInterval?,
                        timeout: TimeInterval = catchUpTimeout) -> Verdict {
        if isConnected { return .closeConnected }
        // No visible edge recorded: keep the old rule (close on this sample).
        guard let secondsSinceVisible else { return .closeTimeout }
        return secondsSinceVisible >= timeout ? .closeTimeout : .open
    }
}

/// What a return from the app background shows (2026-12-07, aligned with the
/// official client).
///
/// Official (RE round-bg-resume-20261207 §2.4, I from E): the reveal clock
/// is `CACurrentMediaTime` and keeps running while the app is away, so text
/// that reached a reply before or during the absence is at its end on the
/// first frame back; a user check of the official app confirms it appears
/// whole. Afield's per-row clock freezes while the page is not active, so the
/// adapter instead shows every behind row whole from the app's background
/// edge until the return's resume window closes (the session reads
/// `.connected` again after the reconnect's recovery reconcile, or the
/// `StreamingRevealResumeWindow.catchUpTimeout` bound). Text that streams in
/// after that is revealed at the official pacing.
nonisolated enum StreamingRevealAppReturn {
    enum Skip: String, Equatable {
        /// Nothing is shown whole by this rule.
        case none
        /// The app was away: everything owed is shown whole.
        case appReturn
        /// A tab return whose queued backlog is too long
        /// (`StreamingRevealSerialQueue.shouldSkipAll`).
        case backlog
    }

    /// - Parameters:
    ///   - appReturnOpen: from the app's background edge until the return's
    ///     resume window closes.
    ///   - isResuming: the page is hidden or its resume window is open.
    ///   - backlog: characters owed across the behind rows.
    static func skip(appReturnOpen: Bool, isResuming: Bool, backlog: Int) -> Skip {
        guard backlog > 0 else { return .none }
        if appReturnOpen { return .appReturn }
        if StreamingRevealSerialQueue.shouldSkipAll(isResuming: isResuming, backlog: backlog) {
            return .backlog
        }
        return .none
    }
}
