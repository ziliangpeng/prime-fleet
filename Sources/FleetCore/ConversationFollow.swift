import CoreGraphics

/// Pure follow/at-bottom state for the conversation transcript
/// (issue #35, requirements/ui/conversation.md).
///
/// Following is driven by explicit user actions rather than inferred from
/// geometry changes:
/// - `isFollowing` starts `true` and stays `true` until the user explicitly
///   scrolls away from the bottom (`userScrolled(leftBottom: true)`). Geometry
///   readings on their own — including transient large or `nil` values from
///   programmatic scrolls or lazy layout — never stop following.
/// - Geometry (`observeBottomDistance`) is used only to resume following when
///   the user brings the view back to the bottom themselves, and to decide
///   whether a user scroll actually left the bottom (`isAtBottom`).
/// - New content (`contentArrived`) auto-scrolls while following, or raises
///   `hasNewMessages` to show the "New messages" button while not following.
/// - Explicit jumps (`resume`: clicking "New messages", sending a message,
///   selecting another row/session) jump to the bottom and resume following.
///
/// Distances are in points: `0` means the bottom of the content is at the
/// bottom of the visible area, positive means content extends below (scrolled
/// up), negative means content is shorter than the viewport.
public struct ConversationFollowState: Equatable, Sendable {
    /// Distance from the bottom of the visible area to the bottom of the
    /// transcript content, given the scroll view's document and clip bounds.
    ///
    /// Positive while scrolled up, `0` at the bottom, negative when content is
    /// shorter than the viewport.
    public static func bottomDistance(
        contentBounds: CGRect,
        visibleBounds: CGRect,
        isFlipped: Bool
    ) -> CGFloat {
        isFlipped
            ? (contentBounds.maxY - visibleBounds.maxY)
            : (visibleBounds.minY - contentBounds.minY)
    }

    /// Distance from the bottom of the visible area that still counts as
    /// "at the bottom" (points).
    public let bottomThreshold: CGFloat

    /// True while the view should follow new output.
    public private(set) var isFollowing: Bool

    /// True when content arrived while the user was away from the bottom and
    /// has not been seen yet; drives the "New messages" button. Always `false`
    /// while `isFollowing` is `true`.
    public private(set) var hasNewMessages: Bool

    /// Issue #105: consecutive layout-driven re-anchors granted since the
    /// last convergence at the bottom. Real lazy-layout convergence takes a
    /// few passes, but a scroll target that can never land (AppKit clamping
    /// the origin, SwiftUI resetting the offset, oscillating row heights)
    /// must not re-anchor forever at 100% CPU.
    public private(set) var consecutiveReAnchors: Int = 0

    /// Issue #105: the re-anchor budget — the maximum number of consecutive
    /// layout-driven re-anchors granted before the view gives up and waits
    /// for a reset (reaching the bottom, `resume()`, `contentArrived()`, or
    /// a user scroll).
    public static let maxConsecutiveReAnchors = 6

    public init(bottomThreshold: CGFloat = 32) {
        self.bottomThreshold = max(0, bottomThreshold)
        self.isFollowing = true
        self.hasNewMessages = false
    }

    /// Classifies one keyboard scroll step (arrows, Page Up/Down, Home, End)
    /// as "moved up" (away from the bottom) or not, from the scroll direction
    /// only (issue #77).
    ///
    /// The bottom distance alone cannot classify the step: while lazy rows
    /// mount during a downward keyboard scroll (End, repeated Page Down), the
    /// document grows below the viewport faster than the scroll lands, so the
    /// distance can grow across the step even though the user scrolled toward
    /// the bottom. Reading that growth as a move up stopped following right
    /// after it had resumed and pinned the render window at the tail again,
    /// so new items accumulated below the window (found in the #74 review).
    /// The origin movement is the user's own action and is immune to content
    /// arriving below the viewport.
    public static func keyboardScrollMovedUp(
        beforeOriginY: CGFloat,
        afterOriginY: CGFloat,
        isFlipped: Bool
    ) -> Bool {
        isFlipped ? (afterOriginY < beforeOriginY) : (afterOriginY > beforeOriginY)
    }

    /// Classifies one live (trackpad momentum) scroll step as "moved up"
    /// (away from the bottom) or not, from the origin movement only
    /// (issue #424).
    ///
    /// The bottom distance alone cannot classify the step: while a reply
    /// streams, content grows below the viewport, so during a downward
    /// trackpad flick the distance can grow even though the user scrolled
    /// toward the bottom. Reading that growth as a move up stopped following
    /// and pinned the render window, showing "New messages" though the user
    /// never scrolled away — the same misclassification issue #77 fixed for
    /// keyboard scrolls. The origin movement is the user's own action and is
    /// immune to content arriving below the viewport.
    ///
    /// A `nil` start or previous origin contributes nothing; classification
    /// needs at least one non-`nil` reference. When both are `nil`, the step
    /// never classifies as moved up (issue #62 fallbacks).
    public static func liveScrollStepMovedUp(
        startOriginY: CGFloat?,
        previousOriginY: CGFloat?,
        currentOriginY: CGFloat,
        isFlipped: Bool
    ) -> Bool {
        var movedUp = false
        if let previousOriginY {
            movedUp = keyboardScrollMovedUp(
                beforeOriginY: previousOriginY,
                afterOriginY: currentOriginY,
                isFlipped: isFlipped
            )
        }
        if let startOriginY,
            keyboardScrollMovedUp(
                beforeOriginY: startOriginY,
                afterOriginY: currentOriginY,
                isFlipped: isFlipped
            ) {
            movedUp = true
        }
        return movedUp
    }

    /// Whether a measured bottom distance counts as "at the bottom".
    /// A `nil` reading (unmeasured / unmounted anchor) is not at the bottom.
    public func isAtBottom(_ distance: CGFloat?) -> Bool {
        guard let distance else { return false }
        return distance <= bottomThreshold
    }

    /// The user scrolled the transcript (scroll wheel, trackpad, scroller drag,
    /// or keyboard navigation inside the transcript). Only this event can stop
    /// following.
    ///
    /// - Parameter leftBottom: `true` if the user's scroll left (or stayed away
    ///   from) the bottom; `false` if the user stayed at or returned to the
    ///   bottom.
    public mutating func userScrolled(leftBottom: Bool) {
        // The user owns the viewport now; any earlier layout drift is
        // resolved, so the re-anchor budget starts fresh (issue #105).
        consecutiveReAnchors = 0
        if leftBottom {
            isFollowing = false
        } else {
            userReachedBottom()
        }
    }

    /// Interpret a user scroll gesture using the measured distance from the
    /// bottom and whether the gesture moved upward (away from the bottom).
    ///
    /// - At or within `bottomThreshold` (including short content): resumes or
    ///   keeps following (`leftBottom: false`).
    /// - Away from the bottom while already not following: stays not following
    ///   (`leftBottom: true`).
    /// - Away from the bottom while following: stops following only if the
    ///   gesture actually moved upward (`movedUp`), so scrolling downward
    ///   against transient lazy-layout slack never stops following.
    public mutating func handleUserScroll(bottomDistance: CGFloat?, movedUp: Bool) {
        if isAtBottom(bottomDistance) {
            userScrolled(leftBottom: false)
        } else if !isFollowing || movedUp {
            userScrolled(leftBottom: true)
        }
    }

    /// The user brought the view back to the bottom themselves. Resumes
    /// following and clears the "New messages" button.
    public mutating func userReachedBottom() {
        isFollowing = true
        hasNewMessages = false
    }

    /// Observe a geometry reading of the bottom distance. Geometry alone never
    /// stops following (a `nil` or large transient reading changes nothing while
    /// following); it only resumes following when `!isFollowing` and the view
    /// is back within `bottomThreshold`.
    public mutating func observeBottomDistance(_ distance: CGFloat?) {
        guard isAtBottom(distance) else { return }
        // Within threshold the view converged at the bottom — even while
        // already following — so the previous drift resolved and the
        // re-anchor budget starts fresh (issue #105).
        consecutiveReAnchors = 0
        if !isFollowing {
            userReachedBottom()
        }
    }

    /// Whether a layout-driven geometry change should re-scroll to the
    /// bottom (issue #90).
    ///
    /// A programmatic `scrollTo(bottomID, anchor: .bottom)` computes its
    /// offset from the estimated heights of not-yet-materialized lazy rows;
    /// when those rows then measure their real (taller) heights, the document
    /// grows below the viewport and the view sits above the true bottom with
    /// nothing left to correct it. The same drift happens when content grows
    /// or the window resizes while following.
    ///
    /// Re-scrolling is correct only while following (the contract is "stay at
    /// the bottom"), only when the content now extends measurably below the
    /// viewport (past `bottomThreshold`, so micro-jitter never loops), and
    /// never while a user scroll gesture is in flight — the gesture owns the
    /// viewport then, and re-scrolling would fight the user.
    public func shouldReAnchorAfterLayoutChange(
        bottomDistance: CGFloat?,
        userScrollActive: Bool
    ) -> Bool {
        guard isFollowing, !userScrollActive else { return false }
        guard let bottomDistance else { return false }
        return bottomDistance > bottomThreshold
    }

    /// Issue #105: the bounded form of `shouldReAnchorAfterLayoutChange`.
    /// Returns `true` (and spends one unit of the re-anchor budget) only when
    /// the drift would re-anchor *and* the budget is not exhausted, so a
    /// scroll target that can never converge stops after
    /// `maxConsecutiveReAnchors` attempts instead of looping forever. The
    /// budget resets on convergence (see `observeBottomDistance`),
    /// `resume()`, `contentArrived()`, and user scrolls.
    @discardableResult
    public mutating func requestReAnchorAfterLayoutChange(
        bottomDistance: CGFloat?,
        userScrollActive: Bool
    ) -> Bool {
        guard shouldReAnchorAfterLayoutChange(
            bottomDistance: bottomDistance,
            userScrollActive: userScrollActive
        ) else {
            return false
        }
        guard consecutiveReAnchors < Self.maxConsecutiveReAnchors else { return false }
        consecutiveReAnchors += 1
        return true
    }

    /// Notify that new content arrived at the bottom of the transcript (new or
    /// updated items, working/waking indicator). Returns `true` when the view
    /// should auto-scroll to the bottom; otherwise flags unseen content for the
    /// "New messages" button.
    @discardableResult
    public mutating func contentArrived() -> Bool {
        // New content resets the re-anchor budget (issue #105): the scroll
        // it triggers gets a fresh set of passes to converge.
        consecutiveReAnchors = 0
        if isFollowing {
            return true
        }
        hasNewMessages = true
        return false
    }

    /// Jump back to the bottom and resume following: clicking the
    /// "New messages" button, sending a message, or selecting another row.
    public mutating func resume() {
        isFollowing = true
        hasNewMessages = false
        consecutiveReAnchors = 0
    }

    /// Only a new or updated tail row counts as new content for the
    /// "New messages" button. A mid-history edit (#62) or a replacement that
    /// only adds rows at the head (#481) leaves the button alone.
    public static func tailContentChanged<Item: Equatable>(old: [Item], new: [Item]) -> Bool {
        tailContentChanged(previousTail: old.last, new: new)
    }

    /// Compare the new tail with a saved tail without keeping the old rows.
    public static func tailContentChanged<Item: Equatable>(previousTail: Item?, new: [Item]) -> Bool {
        new.last != previousTail
    }

    /// Compare the new tail with a saved tail without keeping the old rows,
    /// stripping position-derived ids from both tails (issue #481).
    public static func tailContentChanged(previousTail: ConversationItem?, new: [ConversationItem]) -> Bool {
        new.last?.tailContent != previousTail?.tailContent
    }
}
