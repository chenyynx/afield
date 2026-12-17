import Foundation
import Testing
import AfieldData
@testable import AfieldAppCore

/// A turn ending applied through a stale projection.
///
/// The authoritative end count is the footer gate's only closing signal, and
/// it is deliberately freshness-gated: a status no live source confirmed must
/// not announce a completion. An ending *observed* while stale is kept and
/// confirmed once fresh facts still report the terminal state.
@Suite @MainActor struct TurnEndFreshnessTests {
    @Test func aStaleTurnEndIsCountedOnceFreshFactsStillReportIdle() throws {
        let runtime = V2SessionRuntimeModel()
        runtime.update(TestFixtures.sessionData(status: .running, fresh: true), connection: .connected)
        runtime.update(TestFixtures.sessionData(status: .idle, fresh: false), connection: .connecting)
        // Stale: observed and drawn, but not yet authoritative.
        #expect(runtime.authoritativeTurnEnds == 0)
        runtime.update(TestFixtures.sessionData(status: .idle, fresh: true), connection: .connected)
        #expect(runtime.authoritativeTurnEnds == 1)
        #expect(!runtime.lastTurnEndWasStop)
    }

    @Test func aStaleTurnEndIsDiscardedWhenFreshFactsShowTheTurnResumed() throws {
        let runtime = V2SessionRuntimeModel()
        runtime.update(TestFixtures.sessionData(status: .running, fresh: true), connection: .connected)
        runtime.update(TestFixtures.sessionData(status: .idle, fresh: false), connection: .connecting)
        runtime.update(TestFixtures.sessionData(status: .running, fresh: true), connection: .connected)
        #expect(runtime.authoritativeTurnEnds == 0)
        runtime.update(TestFixtures.sessionData(status: .idle, fresh: true), connection: .connected)
        #expect(runtime.authoritativeTurnEnds == 1)
    }

    @Test func aDeferredEndCarriesTheStopFlag() throws {
        let runtime = V2SessionRuntimeModel()
        runtime.update(TestFixtures.sessionData(status: .running, fresh: true), connection: .connected)
        runtime.beginPredictedIdle()
        runtime.update(TestFixtures.sessionData(status: .idle, fresh: false), connection: .connecting)
        #expect(runtime.authoritativeTurnEnds == 0)
        runtime.update(TestFixtures.sessionData(status: .idle, fresh: true), connection: .connected)
        #expect(runtime.authoritativeTurnEnds == 1)
        #expect(runtime.lastTurnEndWasStop)
    }

    /// A completed turn end carries the ended turn's status.
    @Test func aCompletedTurnEndCarriesItsStatus() throws {
        let runtime = V2SessionRuntimeModel()
        runtime.update(TestFixtures.sessionData(status: .running, fresh: true), connection: .connected)
        runtime.update(TestFixtures.sessionData(status: .idle, fresh: true,
                                                latestTurnId: "turn-1", latestTurnStatus: .completed),
                       connection: .connected)
        #expect(runtime.authoritativeTurnEnds == 1)
        #expect(runtime.lastTurnEndStatus == .completed)
        #expect(!runtime.lastTurnEndWasStop)
    }

    /// An interrupted turn is terminal too; its status keeps the completion
    /// cue silent even when the stop happened elsewhere (no local ack).
    @Test func anInterruptedTurnEndCarriesItsStatus() throws {
        let runtime = V2SessionRuntimeModel()
        runtime.update(TestFixtures.sessionData(status: .running, fresh: true), connection: .connected)
        runtime.update(TestFixtures.sessionData(status: .idle, fresh: true,
                                                latestTurnId: "turn-1", latestTurnStatus: .interrupted),
                       connection: .connected)
        #expect(runtime.authoritativeTurnEnds == 1)
        #expect(runtime.lastTurnEndStatus == .interrupted)
        #expect(!runtime.lastTurnEndWasStop)
    }

    /// A failed turn is a terminal turn end: the footer and band close on it
    /// (the runtime state maps an error-ending last turn to `.error`), and the
    /// ended status says `error` so the completion cue stays silent.
    @Test func anErrorTurnEndIsCountedWithItsStatus() throws {
        let runtime = V2SessionRuntimeModel()
        runtime.update(TestFixtures.sessionData(status: .running, fresh: true), connection: .connected)
        runtime.update(TestFixtures.sessionData(status: .error, fresh: true,
                                                latestTurnId: "turn-1", latestTurnStatus: .error),
                       connection: .connected)
        #expect(runtime.authoritativeTurnEnds == 1)
        #expect(runtime.lastTurnEndStatus == .error)
        #expect(!runtime.lastTurnEndWasStop)
    }

    /// An error ending observed through a stale projection is deferred and
    /// confirmed once fresh facts still report the error state.
    @Test func aStaleErrorTurnEndIsConfirmedOnceFreshFactsStillReportError() throws {
        let runtime = V2SessionRuntimeModel()
        runtime.update(TestFixtures.sessionData(status: .running, fresh: true), connection: .connected)
        runtime.update(TestFixtures.sessionData(status: .error, fresh: false,
                                                latestTurnId: "turn-1", latestTurnStatus: .error),
                       connection: .connecting)
        #expect(runtime.authoritativeTurnEnds == 0)
        runtime.update(TestFixtures.sessionData(status: .error, fresh: true,
                                                latestTurnId: "turn-1", latestTurnStatus: .error),
                       connection: .connected)
        #expect(runtime.authoritativeTurnEnds == 1)
        #expect(runtime.lastTurnEndStatus == .error)
    }

    /// The deferred ending keeps its status when the fresh confirmation
    /// carries no metadata of its own (status falls back to the deferred one).
    @Test func aDeferredEndKeepsItsStatusThroughTheStaleWindow() throws {
        let runtime = V2SessionRuntimeModel()
        runtime.update(TestFixtures.sessionData(status: .running, fresh: true), connection: .connected)
        runtime.update(TestFixtures.sessionData(status: .idle, fresh: false,
                                                latestTurnId: "turn-1", latestTurnStatus: .interrupted),
                       connection: .connecting)
        runtime.update(TestFixtures.sessionData(status: .idle, fresh: true), connection: .connected)
        #expect(runtime.authoritativeTurnEnds == 1)
        #expect(runtime.lastTurnEndStatus == .interrupted)
    }
}
