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
}
