import CoreGraphics

/// Pure follow/at-bottom state for the conversation transcript
/// (issue #35, requirements/product.md P5).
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
        if !isFollowing, isAtBottom(distance) {
            userReachedBottom()
        }
    }

    /// Notify that new content arrived at the bottom of the transcript (new or
    /// updated items, working/waking indicator). Returns `true` when the view
    /// should auto-scroll to the bottom; otherwise flags unseen content for the
    /// "New messages" button.
    @discardableResult
    public mutating func contentArrived() -> Bool {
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
    }

    /// Whether a transcript change touched the tail — a new item was
    /// appended, or the last item changed (streamed output, a finished
    /// activity group) — as opposed to an edit somewhere in history (#62).
    /// Only a tail change counts as new content for the "New messages"
    /// button; a mid-history edit leaves the reading position and the button
    /// alone.
    public static func tailContentChanged<Item: Equatable>(old: [Item], new: [Item]) -> Bool {
        new.count > old.count || new.last != old.last
    }
}
