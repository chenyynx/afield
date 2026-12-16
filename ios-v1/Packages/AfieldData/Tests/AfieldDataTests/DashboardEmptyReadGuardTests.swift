import Foundation
import Testing
@testable import AfieldData

@Suite struct DashboardEmptyReadGuardTests {
    @Test func firstEmptyReadKeepsHeldRowsAndSecondClears() {
        var emptyGuard = DashboardEmptyReadGuard()
        #expect(emptyGuard.admits(deviceID: "dev-1", mappedCount: 0, heldCount: 218) == false)
        #expect(emptyGuard.admits(deviceID: "dev-1", mappedCount: 0, heldCount: 218) == true)
    }

    @Test func nonEmptyReadIsAuthoritativeAndResetsTheConfirmation() {
        var emptyGuard = DashboardEmptyReadGuard()
        #expect(emptyGuard.admits(deviceID: "dev-1", mappedCount: 0, heldCount: 5) == false)
        #expect(emptyGuard.admits(deviceID: "dev-1", mappedCount: 3, heldCount: 5) == true)
        // A later transient empty read must be confirmed again.
        #expect(emptyGuard.admits(deviceID: "dev-1", mappedCount: 0, heldCount: 5) == false)
    }

    @Test func emptyReadWithoutHeldRowsIsAuthoritative() {
        var emptyGuard = DashboardEmptyReadGuard()
        #expect(emptyGuard.admits(deviceID: "dev-1", mappedCount: 0, heldCount: 0) == true)
    }

    @Test func devicesConfirmIndependently() {
        var emptyGuard = DashboardEmptyReadGuard()
        #expect(emptyGuard.admits(deviceID: "a", mappedCount: 0, heldCount: 1) == false)
        #expect(emptyGuard.admits(deviceID: "b", mappedCount: 0, heldCount: 1) == false)
        #expect(emptyGuard.admits(deviceID: "a", mappedCount: 0, heldCount: 1) == true)
        #expect(emptyGuard.admits(deviceID: "b", mappedCount: 0, heldCount: 1) == true)
    }

    @Test func retentionAndResetForgetConfirmations() {
        var emptyGuard = DashboardEmptyReadGuard()
        #expect(emptyGuard.admits(deviceID: "a", mappedCount: 0, heldCount: 1) == false)
        emptyGuard.retain(devices: ["b"])
        #expect(emptyGuard.admits(deviceID: "a", mappedCount: 0, heldCount: 1) == false)

        #expect(emptyGuard.admits(deviceID: "b", mappedCount: 0, heldCount: 1) == false)
        emptyGuard.forget(deviceID: "b")
        #expect(emptyGuard.admits(deviceID: "b", mappedCount: 0, heldCount: 1) == false)

        #expect(emptyGuard.admits(deviceID: "c", mappedCount: 0, heldCount: 1) == false)
        emptyGuard.reset()
        #expect(emptyGuard.admits(deviceID: "c", mappedCount: 0, heldCount: 1) == false)
    }
}
