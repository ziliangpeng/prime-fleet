import FleetCore
import Foundation
import Testing
@testable import PrimeFleet

@Suite struct QuietInstrumentContinueTests {
    @Test func presentationProvidesNoActionForPendingOrUnknownDelivery() {
        #expect(QuietContinueTail.showsButton(status: .available, canActivate: true))
        #expect(QuietContinueTail.showsButton(status: .claiming, canActivate: false))
        #expect(!QuietContinueTail.showsButton(status: .deliveryUnknown, canActivate: false))
        #expect(!QuietContinueTail.showsButton(status: .notSent, canActivate: false))
        #expect(QuietContinueTail.showsButton(status: .notSent, canActivate: true))
    }
}
