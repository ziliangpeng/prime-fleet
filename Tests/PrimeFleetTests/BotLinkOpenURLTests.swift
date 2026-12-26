import Foundation
import SwiftUI
import Testing
import FleetCore
@testable import PrimeFleet

@MainActor
@Test func botLinkOpenURLActionHandlesCanonicalAndDiscardsMalformedRoutes() async throws {
    var opened: [String] = []
    let action = OpenURLAction { botLinkOpenURLResult(BotLinkRoute.route($0)) { opened.append($0) } }
    let canonical = try #require(URL(string: "primefleet-bot:bot-alpha"))
    let malformed = try #require(URL(string: "PRIMEFLEET-BOT:bot-alpha"))
    let accepted = await withCheckedContinuation { continuation in
        action(canonical) { continuation.resume(returning: $0) }
    }
    let discarded = await withCheckedContinuation { continuation in
        action(malformed) { continuation.resume(returning: !$0) }
    }
    #expect(accepted)
    #expect(discarded)
    // Check the system branch without asking macOS to launch another app.
    let system = botLinkOpenURLResult(.system) { opened.append($0) }
    #expect(String(reflecting: system) == String(reflecting: OpenURLAction.Result.systemAction))
    #expect(opened == ["bot-alpha"])
}
