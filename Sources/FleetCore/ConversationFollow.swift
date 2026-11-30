import CoreGraphics

/// Pure follow/at-bottom state for the conversation transcript
/// (issue #35, requirements/product.md P5).
///
/// The conversation pane follows new output only while the user is at (or near)
/// the bottom of the transcript. When the user has scrolled up to read history,
/// new content must not pull the view back to the bottom; instead the view shows
/// a small "New messages" affordance, and following resumes when the user jumps
/// back to the bottom (button click, sending a message, selecting a row) or
/// scrolls there manually.
///
/// The type knows nothing about SwiftUI. The view feeds it geometry observations
/// and content notifications, and reads back whether it should auto-scroll and
/// whether the new-messages button should be shown.
///
/// Distances are in points: `0` means the bottom of the content is exactly at the
/// bottom of the visible area, positive means it extends below (scrolled up),
/// negative means it ends above (content shorter than the viewport).
public struct ConversationFollowState: Equatable, Sendable {
    /// Distance from the bottom of the visible area to the bottom of the
    /// transcript content, computed from the two geometry readings the view
    /// collects: the bottom anchor's `maxY` in the scroll view's named
    /// coordinate space, and the viewport height.
    ///
    /// In that coordinate space the anchor's `maxY` grows past the viewport
    /// height when the user scrolls up (the content bottom sits below the
    /// visible area), so the distance is `anchorMaxY - viewportHeight`:
    /// positive while scrolled up, `0` at the bottom, negative when the content
    /// is shorter than the viewport.
    public static func bottomDistance(anchorMaxY: CGFloat, viewportHeight: CGFloat) -> CGFloat {
        anchorMaxY - viewportHeight
    }

    /// Distance from the bottom of the visible area that still counts as
    /// "at the bottom" (points).
    public let bottomThreshold: CGFloat

    /// True while the view should follow new output (the user is at the bottom).
    public private(set) var isFollowing: Bool

    /// True when content arrived while the user was away from the bottom and has
    /// not been seen yet; drives the "New messages" button. Implies
    /// `!isFollowing`.
    public private(set) var hasNewMessages: Bool

    /// True after an auto-scroll or an explicit jump was requested but the view
    /// has not yet been observed at the bottom again. Geometry readings while a
    /// programmatic scroll is settling are ignored — content growth briefly
    /// pushes the bottom out of view before the scroll catches up — except a
    /// reading that moves further away from the bottom than the previous one,
    /// which means the user grabbed the scroll away.
    public private(set) var isScrollSettling: Bool

    /// Last observed distance from the bottom, used to tell "settling toward the
    /// bottom" from "the user is scrolling away". `nil` until measured (and reset
    /// by every jump, so the first reading after a jump becomes the baseline).
    private var lastDistance: CGFloat?

    /// True after at least one real geometry reading. Distinguishes "the anchor
    /// is not mounted yet" (initial layout, before the lazy list renders the
    /// bottom of the transcript) from "the anchor was measurable and then went
    /// away" (the user scrolled far up in a lazy list).
    private var hasMeasuredBottom = false

    public init(bottomThreshold: CGFloat = 32) {
        self.bottomThreshold = max(0, bottomThreshold)
        self.isFollowing = true
        self.hasNewMessages = false
        self.isScrollSettling = false
        self.lastDistance = nil
        self.hasMeasuredBottom = false
    }

    /// Observe the current distance from the bottom of the visible area to the
    /// bottom of the transcript content. `nil` means the bottom anchor is not
    /// currently measurable (for example the user scrolled far away in a lazy
    /// list). Before any real reading (initial layout) a `nil` observation
    /// changes nothing; after one it means the user is far from the bottom, so
    /// following stops — a missing reading must never keep the view following —
    /// and any in-flight settling latch is released. The new-messages flag is
    /// left alone: only `contentArrived()` marks content as unseen.
    public mutating func observeBottomDistance(_ distance: CGFloat?) {
        guard let distance else {
            if hasMeasuredBottom {
                isFollowing = false
                isScrollSettling = false
            }
            return
        }
        hasMeasuredBottom = true
        if distance <= bottomThreshold {
            isFollowing = true
            hasNewMessages = false
            isScrollSettling = false
            lastDistance = distance
            return
        }
        if isScrollSettling, let last = lastDistance, distance > last {
            // A programmatic scroll is in flight but the view is moving away
            // from the bottom: the user took over. Stop following and flag the
            // not-yet-seen content.
            isFollowing = false
            hasNewMessages = true
            isScrollSettling = false
            lastDistance = distance
            return
        }
        if !isScrollSettling {
            isFollowing = false
        }
        lastDistance = distance
    }

    /// Notify that new content arrived at the bottom of the transcript (a new
    /// or updated item, the working indicator, a pending bubble). Returns `true`
    /// when the view should auto-scroll to the bottom (the user is following);
    /// otherwise the new-messages flag is set.
    @discardableResult
    public mutating func contentArrived() -> Bool {
        if isFollowing {
            isScrollSettling = true
            lastDistance = nil
            return true
        }
        hasNewMessages = true
        return false
    }

    /// Jump back to the bottom and resume following: the "New messages" button
    /// click, sending a message, or selecting another row/session.
    public mutating func resumeFollowing() {
        isFollowing = true
        hasNewMessages = false
        isScrollSettling = true
        lastDistance = nil
    }
}
