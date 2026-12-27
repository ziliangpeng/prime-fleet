import Foundation
import Testing
@testable import FleetCore

@Suite struct GuardedEchoTests {
    private let durable = "fake-durable"
    private let wall = Date(timeIntervalSince1970: 1_700_000_000)

    private func pending(text: String = "echo", boundary: SendEchoBoundary?, effort: String? = nil) -> PendingMessage {
        var pending = PendingMessage(text: text, mode: .steer)
        pending.guardedDurableID = durable
        pending.echoBoundary = boundary
        pending.echoEffort = effort
        return pending
    }

    private func item(_ id: String = "fake-user", text: String = "echo", timestamp: Date? = nil,
                      receipt: ContinuousClock.Instant? = nil, effort: String? = nil) -> ConversationItem {
        var row = UserMessageItem(id: id, text: text, timestamp: timestamp)
        row.echoReceipt = receipt
        row.echoEffort = effort
        return .user(row)
    }

    @Test func preparingAndAnEarlierLiveOrSnapshotRowDoNotClearTheBubble() {
        let instant = ContinuousClock.now
        let boundary = SendEchoBoundary(receipt: instant, wall: wall)
        var matcher = GuardedEchoReconciler()
        let preparing = pending(boundary: nil)
        let waiting = pending(boundary: boundary)
        let echo = item(timestamp: wall, receipt: instant + .milliseconds(1))
        #expect(matcher.matchingBubbles(durableID: durable, items: [echo], pending: [preparing]).isEmpty)
        let prior = item(timestamp: wall, receipt: instant - .milliseconds(1))
        let history = item("history", timestamp: wall.addingTimeInterval(-1))
        #expect(matcher.matchingBubbles(durableID: durable, items: [prior, history], pending: [waiting]).isEmpty)
        #expect(matcher.matchingBubbles(durableID: durable, items: [echo], pending: [waiting]) == [waiting.id])
    }

    @Test func oneRowConsumesOneBubbleAcrossSnapshotReplacement() {
        let instant = ContinuousClock.now
        let boundary = SendEchoBoundary(receipt: instant, wall: wall)
        var matcher = GuardedEchoReconciler()
        let first = pending(boundary: boundary)
        let second = pending(boundary: boundary)
        let live = item(timestamp: wall, receipt: instant + .milliseconds(1))
        #expect(matcher.matchingBubbles(durableID: durable, items: [live], pending: [first, second]) == [first.id])
        let repl = item("different-projection-id", timestamp: wall)
        #expect(matcher.matchingBubbles(durableID: durable, items: [repl], pending: [second]).isEmpty)
        let new = item("new-projection-id", timestamp: wall.addingTimeInterval(1))
        #expect(matcher.matchingBubbles(durableID: durable, items: [repl, new], pending: [second]) == [second.id])
    }

    @Test func noTimestampRequiresLiveReceiptAndEffortMustMatch() {
        let instant = ContinuousClock.now
        let boundary = SendEchoBoundary(receipt: instant, wall: wall)
        var matcher = GuardedEchoReconciler()
        let waiting = pending(boundary: boundary)
        #expect(matcher.matchingBubbles(durableID: durable, items: [item()], pending: [waiting]).isEmpty)
        let different = item(receipt: instant + .milliseconds(1), effort: "fake-effort")
        #expect(matcher.matchingBubbles(durableID: durable, items: [different], pending: [waiting]).isEmpty)
        let echo = item(receipt: instant + .milliseconds(1))
        #expect(matcher.matchingBubbles(durableID: durable, items: [echo], pending: [waiting]) == [waiting.id])
    }
}
