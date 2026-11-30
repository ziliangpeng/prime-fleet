import CoreGraphics
import Foundation
import Testing
@testable import FleetCore

// Unit tests for the pure follow/at-bottom state of the conversation pane
// (issue #35, requirements/product.md P5): new output auto-scrolls only while
// the user is at the bottom; scrolled up, the position stays and a
// "New messages" flag appears until the user jumps back down.

@Test func followsNewContentWhileAtBottom() {
    var state = ConversationFollowState()
    state.observeBottomDistance(0)
    #expect(state.isFollowing)

    // New content while at the bottom: keep following (auto-scroll).
    let scrolls = state.contentArrived()
    #expect(scrolls)
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)

    // The scroll lands at the bottom again.
    state.observeBottomDistance(8)
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)
}

@Test func negativeDistanceCountsAsAtBottom() {
    // Content shorter than the viewport: the bottom of the content ends above
    // the visible bottom edge; the view is still "at the bottom".
    var state = ConversationFollowState()
    state.observeBottomDistance(-120)
    #expect(state.isFollowing)
    let scrolls = state.contentArrived()
    #expect(scrolls)
}

@Test func scrollingUpStopsFollowing() {
    var state = ConversationFollowState()
    state.observeBottomDistance(0)
    #expect(state.isFollowing)

    // The user scrolls up to read history.
    state.observeBottomDistance(600)
    #expect(!state.isFollowing)

    // New content must not pull the view back down; the button appears.
    let firstBatch = state.contentArrived()
    #expect(!firstBatch)
    #expect(!state.isFollowing)
    #expect(state.hasNewMessages)

    // More content while still scrolled up keeps the position.
    let secondBatch = state.contentArrived()
    #expect(!secondBatch)
    #expect(state.hasNewMessages)
}

@Test func thresholdCountsAsAtBottom() {
    var state = ConversationFollowState(bottomThreshold: 40)
    state.observeBottomDistance(40)
    #expect(state.isFollowing)
    state.observeBottomDistance(41)
    #expect(!state.isFollowing)
}

@Test func resumingFollowingClearsTheNewMessagesFlag() {
    var state = ConversationFollowState()
    state.observeBottomDistance(600)
    let flagged = state.contentArrived()
    #expect(!flagged)
    #expect(state.hasNewMessages)

    // The user clicks "New messages": follow again, flag cleared.
    state.resumeFollowing()
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)

    // New content now auto-scrolls again.
    let scrolls = state.contentArrived()
    #expect(scrolls)
}

@Test func manualScrollBackToBottomResumesFollowing() {
    var state = ConversationFollowState()
    state.observeBottomDistance(600)
    let flagged = state.contentArrived()
    #expect(!flagged)
    #expect(state.hasNewMessages)

    // The user scrolls down to the bottom without clicking the button.
    state.observeBottomDistance(10)
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)
    let scrolls = state.contentArrived()
    #expect(scrolls)
}

@Test func nilObservationKeepsState() {
    var state = ConversationFollowState()
    state.observeBottomDistance(600)
    #expect(!state.isFollowing)

    // The lazy list no longer renders the bottom anchor (scrolled far up);
    // the missing reading must not change anything.
    state.observeBottomDistance(nil)
    #expect(!state.isFollowing)
    #expect(!state.hasNewMessages)

    var following = ConversationFollowState()
    following.observeBottomDistance(0)
    following.observeBottomDistance(nil)
    #expect(following.isFollowing)
}

@Test func transientReadingWhileAutoScrollSettlesDoesNotStopFollowing() {
    var state = ConversationFollowState()
    state.observeBottomDistance(0)
    #expect(state.isFollowing)

    // New content arrives; the view auto-scrolls. Content growth pushes the
    // bottom briefly out of view before the scroll catches up — those
    // readings must not stop following.
    let scrolls = state.contentArrived()
    #expect(scrolls)
    state.observeBottomDistance(300)
    #expect(state.isFollowing)
    state.observeBottomDistance(120)
    #expect(state.isFollowing)

    // The scroll settles at the bottom.
    state.observeBottomDistance(5)
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)

    // The next content batch auto-scrolls again.
    let nextBatch = state.contentArrived()
    #expect(nextBatch)
}

@Test func rapidContentBatchesKeepFollowing() {
    var state = ConversationFollowState()
    state.observeBottomDistance(0)

    // Streaming deltas arrive faster than the scroll animation settles.
    let first = state.contentArrived()
    #expect(first)
    state.observeBottomDistance(250)
    let second = state.contentArrived()
    #expect(second)
    state.observeBottomDistance(400)
    #expect(state.isFollowing)
    let third = state.contentArrived()
    #expect(third)
    state.observeBottomDistance(20)
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)
}

@Test func userDraggingAwayDuringAutoScrollStopsFollowing() {
    var state = ConversationFollowState()
    state.observeBottomDistance(0)
    #expect(state.isFollowing)

    // New content arrives and the view starts auto-scrolling.
    let scrolls = state.contentArrived()
    #expect(scrolls)
    state.observeBottomDistance(300)

    // The user grabs the scroll and drags up: the distance grows beyond the
    // settling baseline, so following stops and the button appears.
    state.observeBottomDistance(520)
    #expect(!state.isFollowing)
    #expect(state.hasNewMessages)

    // Further content no longer auto-scrolls.
    let nextBatch = state.contentArrived()
    #expect(!nextBatch)
}

@Test func resumeFollowingIgnoresTransientReadingsUntilItLands() {
    var state = ConversationFollowState()
    state.observeBottomDistance(900)
    #expect(!state.isFollowing)
    let flagged = state.contentArrived()
    #expect(!flagged)
    #expect(state.hasNewMessages)

    // Button click: jump to the bottom. The first reading after the click is
    // the baseline (the view is still on its way down), not a user drag.
    state.resumeFollowing()
    state.observeBottomDistance(700)
    #expect(state.isFollowing)
    state.observeBottomDistance(300)
    #expect(state.isFollowing)
    state.observeBottomDistance(0)
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)
}
