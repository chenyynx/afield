import Foundation
import Testing
@testable import AfieldAppCore

/// The finish cue's gate: an authoritative end may only buzz while the page is
/// ready, the facts are fresh, the runtime is idle and no stop is in flight.
@Suite struct CompletionCueTests {
    @Test func allowsAnOrdinaryCompletedTurnEnd() {
        #expect(CompletionCue.allows(
            isOpeningReady: true, isFresh: true, isIdle: true,
            lastTurnEndWasStop: false, stopRequested: false, predictedIdle: false))
    }

    @Test func suppressesWhenNotReadyFreshOrIdle() {
        #expect(!CompletionCue.allows(
            isOpeningReady: false, isFresh: true, isIdle: true,
            lastTurnEndWasStop: false, stopRequested: false, predictedIdle: false))
        #expect(!CompletionCue.allows(
            isOpeningReady: true, isFresh: false, isIdle: true,
            lastTurnEndWasStop: false, stopRequested: false, predictedIdle: false))
        #expect(!CompletionCue.allows(
            isOpeningReady: true, isFresh: true, isIdle: false,
            lastTurnEndWasStop: false, stopRequested: false, predictedIdle: false))
    }

    @Test func suppressesForAUserStop() {
        #expect(!CompletionCue.allows(
            isOpeningReady: true, isFresh: true, isIdle: true,
            lastTurnEndWasStop: true, stopRequested: false, predictedIdle: false))
        #expect(!CompletionCue.allows(
            isOpeningReady: true, isFresh: true, isIdle: true,
            lastTurnEndWasStop: false, stopRequested: true, predictedIdle: false))
        #expect(!CompletionCue.allows(
            isOpeningReady: true, isFresh: true, isIdle: true,
            lastTurnEndWasStop: false, stopRequested: false, predictedIdle: true))
    }

    /// Only a completed turn is a normal reply completion: an interrupted or
    /// failed turn settles the page but keeps the cue silent.
    @Test func suppressesForAnInterruptedOrFailedTurn() {
        #expect(!CompletionCue.allows(
            isOpeningReady: true, isFresh: true, isIdle: true,
            lastTurnEndWasStop: false, lastTurnEndStatus: .interrupted,
            stopRequested: false, predictedIdle: false))
        #expect(!CompletionCue.allows(
            isOpeningReady: true, isFresh: true, isIdle: true,
            lastTurnEndWasStop: false, lastTurnEndStatus: .error,
            stopRequested: false, predictedIdle: false))
        #expect(CompletionCue.allows(
            isOpeningReady: true, isFresh: true, isIdle: true,
            lastTurnEndWasStop: false, lastTurnEndStatus: .completed,
            stopRequested: false, predictedIdle: false))
    }
}
