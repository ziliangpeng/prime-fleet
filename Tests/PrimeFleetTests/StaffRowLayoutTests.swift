import AppKit
import FleetCore
import SwiftUI
import Testing
@testable import PrimeFleet

@Suite @MainActor struct StaffRowLayoutTests {
    @Test func indentStopsAtThreeLevels() {
        #expect((0...5).map { QuietSidebarRow.indent(depth: $0) } == [0, 15, 30, 45, 45, 45])
    }
}
