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

@Test func bottomDistanceSignMatchesScrolledUpConvention() {
    // Concrete geometry: a 600pt viewport, transcript content 500pt taller
    // than it, the user scrolled up by 500pt. The anchor's maxY in the scroll
    // view's coordinate space is 500pt past the viewport bottom edge.
    #expect(ConversationFollowState.bottomDistance(anchorMaxY: 1100, viewportHeight: 600) == 500)

    // At the bottom: the anchor sits exactly on the viewport bottom edge.
    #expect(ConversationFollowState.bottomDistance(anchorMaxY: 600, viewportHeight: 600) == 0)

    // Short content: the anchor ends above the viewport bottom edge.
    #expect(ConversationFollowState.bottomDistance(anchorMaxY: 250, viewportHeight: 600) == -350)

    // Fed through the state: scrolled up stops following, at-bottom and
    // short-content keep following.
    var scrolledUp = ConversationFollowState()
    scrolledUp.observeBottomDistance(
        ConversationFollowState.bottomDistance(anchorMaxY: 1100, viewportHeight: 600)
    )
    #expect(!scrolledUp.isFollowing)

    var atBottom = ConversationFollowState()
    atBottom.observeBottomDistance(
        ConversationFollowState.bottomDistance(anchorMaxY: 596, viewportHeight: 600)
    )
    #expect(atBottom.isFollowing)

    var short = ConversationFollowState()
    short.observeBottomDistance(
        ConversationFollowState.bottomDistance(anchorMaxY: 250, viewportHeight: 600)
    )
    #expect(short.isFollowing)
    let scrolls = short.contentArrived()
    #expect(scrolls)
    short.observeBottomDistance(
        ConversationFollowState.bottomDistance(anchorMaxY: 300, viewportHeight: 600)
    )
    #expect(short.isFollowing)
    #expect(!short.isScrollSettling)
}

@Test func nilReadingAfterRealReadingStopsFollowing() {
    // The lazy list no longer renders the bottom anchor: the user scrolled
    // far up. A missing reading after a real one must not keep the view
    // following.
    var state = ConversationFollowState()
    state.observeBottomDistance(0)
    #expect(state.isFollowing)

    state.observeBottomDistance(nil)
    #expect(!state.isFollowing)
    #expect(!state.hasNewMessages)

    // New content while the anchor is unmeasured must not auto-scroll; the
    // button appears instead.
    let scrolls = state.contentArrived()
    #expect(!scrolls)
    #expect(state.hasNewMessages)

    // Scrolling back (the anchor mounts again) resumes following.
    state.observeBottomDistance(10)
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)
}

@Test func nilReadingBeforeAnyRealReadingKeepsInitialState() {
    // Initial layout: the lazy list has not rendered the bottom anchor yet.
    // The missing reading must not stop the view from following.
    var state = ConversationFollowState()
    state.observeBottomDistance(nil)
    #expect(state.isFollowing)
    let scrolls = state.contentArrived()
    #expect(scrolls)
}

@Test func nilReadingReleasesTheSettlingLatch() {
    var state = ConversationFollowState()
    state.observeBottomDistance(0)
    let scrolls = state.contentArrived()
    #expect(scrolls)
    #expect(state.isScrollSettling)

    // The anchor goes away while a programmatic scroll was in flight (the
    // user scrolled far up). The settling latch must not stick: following
    // stops and later readings are evaluated fresh.
    state.observeBottomDistance(nil)
    #expect(!state.isFollowing)
    #expect(!state.isScrollSettling)

    // A later large reading is a plain "scrolled up", not settling drift.
    state.observeBottomDistance(800)
    #expect(!state.isFollowing)
    let nextBatch = state.contentArrived()
    #expect(!nextBatch)
    #expect(state.hasNewMessages)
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
