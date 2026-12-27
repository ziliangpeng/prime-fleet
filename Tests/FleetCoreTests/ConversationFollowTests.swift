import CoreGraphics
import Foundation
import Testing
@testable import FleetCore

// Unit tests for the pure follow/at-bottom state of the conversation pane
// (issue #35, requirements/ui/conversation.md).

@Test func followsNewContentByDefault() {
    var state = ConversationFollowState()
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)

    let scrolls = state.contentArrived()
    #expect(scrolls)
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)
}

@Test func geometryReadingsAloneNeverStopFollowing() {
    var state = ConversationFollowState()

    // Transient large distances and nil readings (unmounted lazy anchor during
    // rapid appends or programmatic scroll) must never stop following.
    state.observeBottomDistance(500)
    #expect(state.isFollowing)
    state.observeBottomDistance(nil)
    #expect(state.isFollowing)
    state.observeBottomDistance(2000)
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)

    // Rapid content arrivals keep auto-scrolling regardless of geometry noise.
    for _ in 0..<30 {
        let scrolls = state.contentArrived()
        #expect(scrolls)
        state.observeBottomDistance(nil)
        state.observeBottomDistance(300)
    }
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)
}

@Test func userScrollLeavingBottomStopsFollowing() {
    var state = ConversationFollowState()

    state.userScrolled(leftBottom: true)
    #expect(!state.isFollowing)
    // Scrolling up by itself does not show the "New messages" button.
    #expect(!state.hasNewMessages)

    // New content must not pull the view back down; the button appears.
    let firstBatch = state.contentArrived()
    #expect(!firstBatch)
    #expect(!state.isFollowing)
    #expect(state.hasNewMessages)

    // Subsequent arrivals keep position and keep the flag set.
    let secondBatch = state.contentArrived()
    #expect(!secondBatch)
    #expect(state.hasNewMessages)
}

@Test func userScrollStayingAtBottomKeepsFollowing() {
    var state = ConversationFollowState()
    state.userScrolled(leftBottom: false)
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)
    let scrolls = state.contentArrived()
    #expect(scrolls)
}

@Test func resumeRestoresFollowingAndClearsNewMessages() {
    var state = ConversationFollowState()
    state.userScrolled(leftBottom: true)
    let firstBatch = state.contentArrived()
    #expect(!firstBatch)
    #expect(state.hasNewMessages)

    // Button click, sending a message, or selecting another session.
    state.resume()
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)
    let afterResume = state.contentArrived()
    #expect(afterResume)
}

@Test func userReachingBottomResumesFollowing() {
    var state = ConversationFollowState()
    state.userScrolled(leftBottom: true)
    let firstBatch = state.contentArrived()
    #expect(!firstBatch)
    #expect(state.hasNewMessages)

    state.userReachedBottom()
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)
    let afterBottom = state.contentArrived()
    #expect(afterBottom)
}

@Test func observeBottomDistanceResumesOnlyWhenAtBottom() {
    var state = ConversationFollowState()
    state.userScrolled(leftBottom: true)
    let firstBatch = state.contentArrived()
    #expect(!firstBatch)
    #expect(state.hasNewMessages)

    // Missing or far readings keep the user unfollowed.
    state.observeBottomDistance(nil)
    #expect(!state.isFollowing)
    #expect(state.hasNewMessages)

    state.observeBottomDistance(100)
    #expect(!state.isFollowing)
    #expect(state.hasNewMessages)

    // Reaching within threshold resumes following and clears the button.
    state.observeBottomDistance(10)
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)
    let afterBottom = state.contentArrived()
    #expect(afterBottom)
}

@Test func shortContentCountsAsAtBottom() {
    var state = ConversationFollowState()
    #expect(state.isAtBottom(-524))

    // Scrolling on short content (negative distance) never stops following.
    state.handleUserScroll(bottomDistance: -524, movedUp: true)
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)
    let scrolls = state.contentArrived()
    #expect(scrolls)

    // If unfollowed and content shrinks shorter than viewport, geometry resumes.
    state.userScrolled(leftBottom: true)
    let flagged = state.contentArrived()
    #expect(!flagged)
    state.observeBottomDistance(-200)
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)
}

@Test func thresholdBoundaryForIsAtBottom() {
    let state = ConversationFollowState(bottomThreshold: 40)
    #expect(state.isAtBottom(-10))
    #expect(state.isAtBottom(0))
    #expect(state.isAtBottom(40))
    #expect(!state.isAtBottom(41))
    #expect(!state.isAtBottom(nil))

    let clamped = ConversationFollowState(bottomThreshold: -5)
    #expect(clamped.bottomThreshold == 0)
    #expect(clamped.isAtBottom(0))
    #expect(!clamped.isAtBottom(1))
}

@Test func handleUserScrollDirectionAndDistance() {
    var state = ConversationFollowState(bottomThreshold: 32)

    // Small upward nudge still inside threshold stays following.
    state.handleUserScroll(bottomDistance: 20, movedUp: true)
    #expect(state.isFollowing)

    // Downward scroll while following against transient layout slack does not
    // stop following.
    state.handleUserScroll(bottomDistance: 45, movedUp: false)
    #expect(state.isFollowing)

    // Upward scroll past threshold stops following.
    state.handleUserScroll(bottomDistance: 100, movedUp: true)
    #expect(!state.isFollowing)
    let flagged = state.contentArrived()
    #expect(!flagged)
    #expect(state.hasNewMessages)

    // Partial scroll back down (still above threshold) stays unfollowed.
    state.handleUserScroll(bottomDistance: 60, movedUp: false)
    #expect(!state.isFollowing)
    #expect(state.hasNewMessages)

    // Scrolling all the way back down to the bottom resumes following.
    state.handleUserScroll(bottomDistance: 0, movedUp: false)
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)

    // Scrolling far up (nil distance) stops following.
    state.handleUserScroll(bottomDistance: nil, movedUp: true)
    #expect(!state.isFollowing)
}

@Test func bottomDistanceFromScrollViewBounds() {
    // Flipped document view (AppKit HostingScrollView / SwiftUI ScrollView).
    let doc = CGRect(x: 0, y: 0, width: 400, height: 2000)
    let atBottom = CGRect(x: 0, y: 1400, width: 400, height: 600)
    let scrolledUp500 = CGRect(x: 0, y: 900, width: 400, height: 600)
    let shortDoc = CGRect(x: 0, y: 0, width: 400, height: 250)
    let shortVisible = CGRect(x: 0, y: 0, width: 400, height: 600)

    #expect(ConversationFollowState.bottomDistance(contentBounds: doc, visibleBounds: atBottom, isFlipped: true) == 0)
    #expect(ConversationFollowState.bottomDistance(contentBounds: doc, visibleBounds: scrolledUp500, isFlipped: true) == 500)
    #expect(ConversationFollowState.bottomDistance(contentBounds: shortDoc, visibleBounds: shortVisible, isFlipped: true) == -350)

    // Non-flipped document view (origin at bottom).
    let nonFlippedAtBottom = CGRect(x: 0, y: 0, width: 400, height: 600)
    let nonFlippedScrolledUp = CGRect(x: 0, y: 500, width: 400, height: 600)
    #expect(ConversationFollowState.bottomDistance(contentBounds: doc, visibleBounds: nonFlippedAtBottom, isFlipped: false) == 0)
    #expect(ConversationFollowState.bottomDistance(contentBounds: doc, visibleBounds: nonFlippedScrolledUp, isFlipped: false) == 500)
}

@Test func keyboardScrollClassificationIsDirectionOnly() {
    // Issue #77: during a downward keyboard scroll (End, Page Down) lazy rows
    // keep mounting, so the document grows below the viewport and the bottom
    // distance grows even though the user scrolled toward the bottom. The
    // keyboard classification uses the scroll direction only; distance growth
    // from newly mounted content is not a move up.

    // Page Up in a flipped document moves the origin up: a move up.
    #expect(ConversationFollowState.keyboardScrollMovedUp(beforeOriginY: 1000, afterOriginY: 400, isFlipped: true))
    // The same step in unflipped coordinates moves the origin down instead.
    #expect(!ConversationFollowState.keyboardScrollMovedUp(beforeOriginY: 1000, afterOriginY: 400, isFlipped: false))

    // Page Down while the document grows below the viewport (the bottom
    // distance grew from 0 to 400 points across the step): not a move up.
    #expect(!ConversationFollowState.keyboardScrollMovedUp(beforeOriginY: 400, afterOriginY: 1000, isFlipped: true))

    // A step that did not move the origin (the scroll hit the edge) is not a
    // move up; the observer skips such steps entirely.
    #expect(!ConversationFollowState.keyboardScrollMovedUp(beforeOriginY: 400, afterOriginY: 400, isFlipped: true))
}

@Test func liveScrollClassificationIsDirectionOnly() {
    // Issue #424: while a reply streams, content grows below the viewport,
    // so during a downward trackpad flick the bottom distance can grow even
    // though the user scrolled toward the bottom. The live classification
    // uses the origin movement only; distance growth from new content
    // arriving below is not a move up (the same rule as issue #77's
    // keyboard classification).

    // Downward live step while content grows below (start origin 400,
    // previous 400, current 1000 in a flipped document; the bottom distance
    // grew from 0 to 400): not a move up.
    #expect(!ConversationFollowState.liveScrollStepMovedUp(
        startOriginY: 400, previousOriginY: 400, currentOriginY: 1000, isFlipped: true))

    // Genuine upward step within the gesture (1000 -> 400, flipped): a move
    // up, and above the start as well.
    #expect(ConversationFollowState.liveScrollStepMovedUp(
        startOriginY: 1000, previousOriginY: 1000, currentOriginY: 400, isFlipped: true))

    // A step below the gesture start that still moved up from the previous
    // step (momentum bouncing back up partway): a move up.
    #expect(ConversationFollowState.liveScrollStepMovedUp(
        startOriginY: 400, previousOriginY: 1200, currentOriginY: 1000, isFlipped: true))

    // Stray didLiveScroll without a preceding willStartLiveScroll: no start,
    // no previous — contributes nothing, never a move up (#62).
    #expect(!ConversationFollowState.liveScrollStepMovedUp(
        startOriginY: nil, previousOriginY: nil, currentOriginY: 1000, isFlipped: true))
    #expect(!ConversationFollowState.liveScrollStepMovedUp(
        startOriginY: nil, previousOriginY: nil, currentOriginY: 400, isFlipped: true))

    // Unflipped mirror: upward in flipped coordinates is downward in
    // unflipped, and vice versa.
    #expect(ConversationFollowState.liveScrollStepMovedUp(
        startOriginY: 400, previousOriginY: 400, currentOriginY: 1000, isFlipped: false))
    #expect(!ConversationFollowState.liveScrollStepMovedUp(
        startOriginY: 1000, previousOriginY: 1000, currentOriginY: 400, isFlipped: false))
}

@Test func downwardLiveFlickWhileFollowingKeepsFollowing() {
    // The issue #424 regression at the state level, mirroring
    // downwardKeyboardStepWhileFollowingKeepsFollowing: while following and
    // a reply streams, a downward trackpad flick grows the bottom distance
    // (400) from content arriving below the viewport. The live scroll
    // reports movedUp: false, so following continues and streamed items keep
    // auto-scrolling instead of accumulating below the pinned window with a
    // "New messages" button the user never asked for.
    var state = ConversationFollowState()
    state.handleUserScroll(bottomDistance: 400, movedUp: false)
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)
    let scrolls = state.contentArrived()
    #expect(scrolls)
}

@Test func downwardKeyboardStepWhileFollowingKeepsFollowing() {
    // The issue #77 regression at the state level: following had just resumed
    // (End reached the bottom), then the user pages down again while the
    // document grows below the viewport (bottom distance 400). A downward
    // step never stops following, so streamed items keep auto-scrolling
    // instead of accumulating below the pinned window.
    var state = ConversationFollowState()
    state.handleUserScroll(bottomDistance: 400, movedUp: false)
    #expect(state.isFollowing)
    #expect(!state.hasNewMessages)
    let scrolls = state.contentArrived()
    #expect(scrolls)
}

@Test func tailContentChangeDetection() {
    // #62: only a tail change (new item, or changed last item) counts as new
    // content for the "New messages" button; a mid-history edit does not.
    let a = ["one", "two", "three"]
    #expect(ConversationFollowState.tailContentChanged(old: [], new: ["one"]))
    #expect(ConversationFollowState.tailContentChanged(old: a, new: a + ["four"]))
    #expect(ConversationFollowState.tailContentChanged(old: a, new: ["one", "two", "THREE"]))
    // Same items: nothing changed at all.
    #expect(!ConversationFollowState.tailContentChanged(old: a, new: a))
    // An edit in the middle (tail identical): not new content at the bottom.
    #expect(!ConversationFollowState.tailContentChanged(old: a, new: ["ONE", "two", "three"]))
    // Shrinking while keeping the tail (rare): not new content either.
    #expect(!ConversationFollowState.tailContentChanged(old: a, new: ["two", "three"]))
    // A head-growing replacement keeps the same tail (#481).
    #expect(!ConversationFollowState.tailContentChanged(old: a, new: ["zero"] + a))
    // Empty to empty: no.
    #expect(!ConversationFollowState.tailContentChanged(old: [String](), new: [String]()))
}

@Test func tailContentChangeDetectionFromSavedTail() {
    #expect(ConversationFollowState.tailContentChanged(previousTail: nil, new: ["one"]))
    #expect(!ConversationFollowState.tailContentChanged(previousTail: "two", new: ["one", "two"]))
    #expect(!ConversationFollowState.tailContentChanged(previousTail: nil, new: [String]()))
}

@Test func assistantTailContentChangeDetectionIgnoresRowID() {
    let timestamp = Date(timeIntervalSinceReferenceDate: 1_000)
    func assistant(id: String, text: String) -> ConversationItem {
        .assistant(AssistantMessageItem(id: id, text: text, isFinal: true, timestamp: timestamp))
    }
    let old = assistant(id: "assistant-2-text-0", text: "Fake answer")
    let moved = assistant(id: "assistant-3-text-0", text: "Fake answer")
    let updated = assistant(id: "assistant-3-text-0", text: "Updated fake answer")
    #expect(!ConversationFollowState.tailContentChanged(previousTail: old, new: [moved]))
    #expect(ConversationFollowState.tailContentChanged(previousTail: old, new: [updated]))
}

// Issue #90: re-anchoring after layout drift. A programmatic
// `scrollTo(bottomID, anchor: .bottom)` computes its offset from the
// estimated heights of not-yet-materialized lazy rows; when those rows
// measure their real (taller) heights, the document grows below the viewport
// and the view stops short of the true bottom. While following, that drift
// must re-scroll; while the user reads history or scrolls themselves, it
// must not.

@Test func layoutDriftWhileFollowingReAnchors() {
    var state = ConversationFollowState()

    // Content extends measurably below the viewport after lazy rows measured
    // taller: re-scroll while following.
    #expect(state.shouldReAnchorAfterLayoutChange(bottomDistance: 3_355, userScrollActive: false))
    #expect(state.shouldReAnchorAfterLayoutChange(bottomDistance: 100, userScrollActive: false))

    // Just past the threshold counts; at or within it (micro-jitter, already
    // at the bottom, content shorter than the viewport) it does not.
    #expect(state.shouldReAnchorAfterLayoutChange(bottomDistance: 33, userScrollActive: false))
    #expect(!state.shouldReAnchorAfterLayoutChange(bottomDistance: 32, userScrollActive: false))
    #expect(!state.shouldReAnchorAfterLayoutChange(bottomDistance: 0, userScrollActive: false))
    #expect(!state.shouldReAnchorAfterLayoutChange(bottomDistance: -40, userScrollActive: false))

    // An unmeasured reading (unmounted anchor) re-anchors nothing.
    #expect(!state.shouldReAnchorAfterLayoutChange(bottomDistance: nil, userScrollActive: false))
}

@Test func layoutDriftNeverReAnchorsWhileUserScrolls() {
    var state = ConversationFollowState()

    // A user scroll gesture in flight (live scroll or a keyboard scroll
    // step) owns the viewport; re-scrolling would fight the user.
    #expect(!state.shouldReAnchorAfterLayoutChange(bottomDistance: 3_355, userScrollActive: true))

    // After the user scrolled away from the bottom, following is off: layout
    // drift (new content growing below, rows materializing above) must leave
    // the reading position alone.
    state.handleUserScroll(bottomDistance: 1_900, movedUp: true)
    #expect(!state.isFollowing)
    #expect(!state.shouldReAnchorAfterLayoutChange(bottomDistance: 4_000, userScrollActive: false))

    // Back at the bottom the user resumes following, and drift re-anchors
    // again.
    state.handleUserScroll(bottomDistance: 0, movedUp: false)
    #expect(state.isFollowing)
    #expect(state.shouldReAnchorAfterLayoutChange(bottomDistance: 500, userScrollActive: false))
}

// Issue #105: the re-anchor path is bounded. When the measured bottom never
// converges (AppKit clamps the origin, SwiftUI resets the offset, lazy row
// heights oscillate at the bottom), each failed re-anchor used to re-trigger
// the next one and peg the main thread at 100% CPU. The budget grants a few
// passes of normal lazy-layout convergence and then stops; reaching the
// bottom, resuming, new content, or a user scroll resets it.

// #expect evaluates its expression inside an immutable macro expansion, so
// the mutating request goes through this helper first.
private func reAnchorGranted(
    _ state: inout ConversationFollowState,
    bottomDistance: CGFloat?
) -> Bool {
    state.requestReAnchorAfterLayoutChange(
        bottomDistance: bottomDistance,
        userScrollActive: false
    )
}

private func burnReAnchorBudget(_ state: inout ConversationFollowState, bottomDistance: CGFloat) {
    while reAnchorGranted(&state, bottomDistance: bottomDistance) {}
}

@Test func reAnchorBudgetCapsConsecutiveUnconvergedDrift() {
    var state = ConversationFollowState()

    // The bottom never comes within threshold: exactly
    // maxConsecutiveReAnchors re-anchors are granted, then no more.
    for _ in 0..<ConversationFollowState.maxConsecutiveReAnchors {
        #expect(reAnchorGranted(&state, bottomDistance: 500))
    }
    #expect(state.consecutiveReAnchors == ConversationFollowState.maxConsecutiveReAnchors)
    #expect(!reAnchorGranted(&state, bottomDistance: 500))
    #expect(!reAnchorGranted(&state, bottomDistance: 3_000))
    #expect(state.consecutiveReAnchors == ConversationFollowState.maxConsecutiveReAnchors)

    // The pure predicate stays intact for existing callers: the cap lives in
    // the budgeted request, not in the drift decision.
    #expect(state.shouldReAnchorAfterLayoutChange(bottomDistance: 500, userScrollActive: false))

    // Conditions that never re-anchor return false without spending budget.
    var fresh = ConversationFollowState()
    #expect(!reAnchorGranted(&fresh, bottomDistance: 0))
    #expect(!reAnchorGranted(&fresh, bottomDistance: nil))
    let duringUserScroll = fresh.requestReAnchorAfterLayoutChange(
        bottomDistance: 500,
        userScrollActive: true
    )
    #expect(!duringUserScroll)
    #expect(fresh.consecutiveReAnchors == 0)
}

@Test func reachingBottomResetsReAnchorBudgetWhileFollowing() {
    var state = ConversationFollowState()

    // Burn the whole budget without converging.
    burnReAnchorBudget(&state, bottomDistance: 500)
    #expect(!reAnchorGranted(&state, bottomDistance: 500))

    // A geometry reading within threshold resets the budget even while
    // already following: the previous drift resolved, so new drift after it
    // re-anchors normally.
    state.observeBottomDistance(10)
    #expect(state.isFollowing)
    #expect(state.consecutiveReAnchors == 0)
    #expect(reAnchorGranted(&state, bottomDistance: 500))
}

@Test func resumeResetsReAnchorBudget() {
    var state = ConversationFollowState()
    burnReAnchorBudget(&state, bottomDistance: 500)
    state.resume()
    #expect(state.consecutiveReAnchors == 0)
    #expect(reAnchorGranted(&state, bottomDistance: 500))
}

@Test func contentArrivedResetsReAnchorBudget() {
    var state = ConversationFollowState()
    burnReAnchorBudget(&state, bottomDistance: 500)
    let scrolls = state.contentArrived()
    #expect(scrolls)
    #expect(state.consecutiveReAnchors == 0)
    #expect(reAnchorGranted(&state, bottomDistance: 500))
}

@Test func userScrollResetsReAnchorBudget() {
    var state = ConversationFollowState()
    burnReAnchorBudget(&state, bottomDistance: 500)

    // A user scroll away from the bottom stops following and resets the
    // budget; drift must not re-anchor while the user reads history.
    state.handleUserScroll(bottomDistance: 500, movedUp: true)
    #expect(!state.isFollowing)
    #expect(state.consecutiveReAnchors == 0)
    #expect(!reAnchorGranted(&state, bottomDistance: 500))

    // Back at the bottom the user resumes following, and drift re-anchors
    // again with a fresh budget.
    state.handleUserScroll(bottomDistance: 0, movedUp: false)
    #expect(state.isFollowing)
    #expect(reAnchorGranted(&state, bottomDistance: 500))

    // A user scroll that stays within the bottom threshold resets the
    // budget as well.
    burnReAnchorBudget(&state, bottomDistance: 500)
    state.handleUserScroll(bottomDistance: 5, movedUp: false)
    #expect(state.consecutiveReAnchors == 0)
}

@Test func layoutDriftWhileStreamingKeepsReAnchoring() {
    var state = ConversationFollowState()

    // Streaming output grows the document below the viewport while
    // following; every layout pass re-scrolls until it settles at the bottom.
    for _ in 0..<30 {
        let scrolls = state.contentArrived()
        #expect(scrolls)
        #expect(state.shouldReAnchorAfterLayoutChange(bottomDistance: 3_000, userScrollActive: false))
        state.observeBottomDistance(0)
        #expect(!state.shouldReAnchorAfterLayoutChange(bottomDistance: 0, userScrollActive: false))
    }
}
