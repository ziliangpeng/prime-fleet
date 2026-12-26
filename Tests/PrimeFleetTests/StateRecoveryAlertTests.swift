import Foundation
import Testing
@testable import PrimeFleet

@MainActor
@Test func corruptStateAlertAppearsOnceAcrossRepeatedReportsAndDismissal() {
    let alert = StateRecoveryAlert()
    let source = FileManager.default.temporaryDirectory.appendingPathComponent("state.json")
    let backup = source.appendingPathExtension("corrupt-fake")

    #expect(alert.recovery == nil)
    alert.report(.backedUp(backup))
    #expect(alert.recovery == .backedUp(backup))
    alert.report(.backupFailed(source))
    #expect(alert.recovery == .backedUp(backup))

    alert.dismiss()
    alert.report(.backedUp(backup))
    #expect(alert.recovery == nil)
}
