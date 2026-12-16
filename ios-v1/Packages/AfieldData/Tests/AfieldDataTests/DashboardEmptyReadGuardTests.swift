import Foundation
import Testing
@testable import AfieldData

@Suite struct DashboardEmptyReadGuardTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func later(_ seconds: TimeInterval) -> Date {
        t0.addingTimeInterval(seconds)
    }

    @Test func firstEmptyReadKeepsHeldRowsAndALaterOneClears() {
        var emptyGuard = DashboardEmptyReadGuard()
        #expect(emptyGuard.admits(deviceID: "dev-1", mappedCount: 0, heldCount: 218, now: t0) == false)
        #expect(emptyGuard.admits(
            deviceID: "dev-1", mappedCount: 0, heldCount: 218,
            now: later(DashboardEmptyReadGuard.confirmationInterval)
        ) == true)
    }

    @Test func aBurstOfReadsInOneMomentIsOneObservation() {
        var emptyGuard = DashboardEmptyReadGuard()
        // Foregrounding reads the same moment three times: the full refresh,
        // the watch's first frame and a reconnect retry.
        #expect(emptyGuard.admits(deviceID: "dev-1", mappedCount: 0, heldCount: 218, now: t0) == false)
        #expect(emptyGuard.admits(deviceID: "dev-1", mappedCount: 0, heldCount: 218, now: later(0.1)) == false)
        #expect(emptyGuard.admits(deviceID: "dev-1", mappedCount: 0, heldCount: 218, now: later(1)) == false)
        #expect(emptyGuard.isPending(deviceID: "dev-1"))
        // Only a read after the interval confirms it.
        #expect(emptyGuard.admits(
            deviceID: "dev-1", mappedCount: 0, heldCount: 218,
            now: later(DashboardEmptyReadGuard.confirmationInterval)
        ) == true)
        #expect(!emptyGuard.isPending(deviceID: "dev-1"))
    }

    @Test func nonEmptyReadIsAuthoritativeAndResetsTheConfirmation() {
        var emptyGuard = DashboardEmptyReadGuard()
        #expect(emptyGuard.admits(deviceID: "dev-1", mappedCount: 0, heldCount: 5, now: t0) == false)
        #expect(emptyGuard.admits(deviceID: "dev-1", mappedCount: 3, heldCount: 5, now: later(0.2)) == true)
        #expect(!emptyGuard.isPending(deviceID: "dev-1"))
        // A later transient empty read must be confirmed again, and the clock
        // starts over: an old pending read cannot confirm a new one.
        #expect(emptyGuard.admits(deviceID: "dev-1", mappedCount: 0, heldCount: 5, now: later(1)) == false)
        #expect(emptyGuard.admits(deviceID: "dev-1", mappedCount: 0, heldCount: 5, now: later(3)) == false)
    }

    @Test func emptyReadWithoutHeldRowsIsAuthoritative() {
        var emptyGuard = DashboardEmptyReadGuard()
        #expect(emptyGuard.admits(deviceID: "dev-1", mappedCount: 0, heldCount: 0, now: t0) == true)
        #expect(!emptyGuard.isPending(deviceID: "dev-1"))
    }

    @Test func devicesConfirmIndependently() {
        var emptyGuard = DashboardEmptyReadGuard()
        #expect(emptyGuard.admits(deviceID: "a", mappedCount: 0, heldCount: 1, now: t0) == false)
        #expect(emptyGuard.admits(deviceID: "b", mappedCount: 0, heldCount: 1, now: t0) == false)
        #expect(emptyGuard.admits(deviceID: "a", mappedCount: 0, heldCount: 1, now: later(6)) == true)
        #expect(emptyGuard.admits(deviceID: "b", mappedCount: 0, heldCount: 1, now: later(6)) == true)
    }

    @Test func retentionAndResetForgetConfirmations() {
        var emptyGuard = DashboardEmptyReadGuard()
        #expect(emptyGuard.admits(deviceID: "a", mappedCount: 0, heldCount: 1, now: t0) == false)
        emptyGuard.retain(devices: ["b"])
        #expect(emptyGuard.admits(deviceID: "a", mappedCount: 0, heldCount: 1, now: later(60)) == false)

        #expect(emptyGuard.admits(deviceID: "b", mappedCount: 0, heldCount: 1, now: later(60)) == false)
        emptyGuard.forget(deviceID: "b")
        #expect(emptyGuard.admits(deviceID: "b", mappedCount: 0, heldCount: 1, now: later(120)) == false)

        #expect(emptyGuard.admits(deviceID: "c", mappedCount: 0, heldCount: 1, now: later(120)) == false)
        emptyGuard.reset()
        #expect(emptyGuard.admits(deviceID: "c", mappedCount: 0, heldCount: 1, now: later(180)) == false)
    }
}
