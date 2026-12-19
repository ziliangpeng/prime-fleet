import AppKit
import FleetCore
import SwiftUI

/// Attaches to the enclosing `NSScrollView` of a SwiftUI `ScrollView` and
/// distinguishes explicit user scrolling from programmatic `ScrollViewProxy`
/// jumps and lazy-layout shifts (issue #35).
///
/// AppKit posts `willStartLiveScroll` / `didLiveScroll` / `didEndLiveScroll`
/// for trackpad, mouse wheel, scroller drag, and `pageUp:`/`pageDown:` — and
/// never for programmatic `ScrollViewProxy.scrollTo`. A scoped `.keyDown`
/// monitor also covers keyboard scroll keys (`Page Up`, `Page Down`, `Home`,
/// `End`, `Up`, `Down`) when focus is inside the transcript scroll view.
///
/// Geometry callbacks also cover the document view's frame changes (issue
/// #90): a programmatic `scrollTo` lands on estimated row heights, and when
/// lazy rows later measure their real heights the document grows *below* the
/// viewport without moving the clip view's bounds — only a document frame
/// change signals that drift.
struct TranscriptScrollObserver: NSViewRepresentable {
    /// Called when the user scrolls the transcript, with the current bottom
    /// distance (points; positive = scrolled up) and whether the gesture moved
    /// upward (away from the bottom).
    let onUserScroll: (CGFloat, Bool) -> Void

    /// Called whenever the scroll geometry changes — the visible bounds
    /// (momentum landing, window resize, programmatic scrolls) or the
    /// document frame (lazy rows measuring their real heights, content
    /// growth) — with the current bottom distance (points; positive =
    /// scrolled up) and whether a user scroll gesture is in flight (live
    /// scroll or a keyboard scroll step), so the follow state can resume at
    /// the bottom and re-anchor after layout drift without fighting the
    /// user's own scrolling.
    let onBottomDistanceChanged: (CGFloat, Bool) -> Void

    /// Handle for scrolling the attached scroll view to its measured bottom
    /// (issue #90): `ScrollViewProxy.scrollTo` lands on estimated row
    /// heights, so the view re-anchors through the real AppKit bounds when
    /// layout drift leaves the true bottom below the viewport.
    let bottomScroller: TranscriptBottomScroller
    let rebirthDialog: RebirthDialog?

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onUserScroll: onUserScroll,
            onBottomDistanceChanged: onBottomDistanceChanged,
            bottomScroller: bottomScroller,
            rebirthDialog: rebirthDialog
        )
    }

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        let coordinator = context.coordinator
        view.onScrollViewFound = { scrollView in
            coordinator.attach(to: scrollView)
        }
        return view
    }

    func updateNSView(_ nsView: AnchorView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onUserScroll = onUserScroll
        coordinator.onBottomDistanceChanged = onBottomDistanceChanged
        nsView.onScrollViewFound = { scrollView in
            coordinator.attach(to: scrollView)
        }
        nsView.locateScrollViewIfNeeded()
    }

    static func dismantleNSView(_ nsView: AnchorView, coordinator: Coordinator) {
        nsView.onScrollViewFound = nil
        coordinator.detach()
    }

    /// Lightweight `NSView` placed inside the scroll view's content so walking
    /// `superview` locates the enclosing SwiftUI `HostingScrollView`.
    final class AnchorView: NSView {
        var onScrollViewFound: ((NSScrollView) -> Void)?

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            locateScrollViewIfNeeded()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            locateScrollViewIfNeeded()
        }

        func locateScrollViewIfNeeded() {
            var current: NSView? = superview
            while let view = current {
                if let scrollView = view as? NSScrollView {
                    onScrollViewFound?(scrollView)
                    return
                }
                current = view.superview
            }
        }
    }

    @MainActor
    final class Coordinator {
        var onUserScroll: (CGFloat, Bool) -> Void
        var onBottomDistanceChanged: (CGFloat, Bool) -> Void
        let bottomScroller: TranscriptBottomScroller
        let rebirthDialog: RebirthDialog?

        private weak var scrollView: NSScrollView?
        private var lastKnownOriginY: CGFloat?
        private var liveScrollStartOriginY: CGFloat?
        private var liveScrollLastOriginY: CGFloat?
        private var liveScrollStartDistance: CGFloat?
        private var liveScrollMovedUp = false
        /// True between a keyboard scroll key press and the completion of its
        /// async origin measurement, so geometry changes in that window count
        /// as user-driven (issue #90).
        private var keyboardScrollInFlight = false
        /// The document view currently observed for frame changes; SwiftUI
        /// can swap it, and the observers must follow (issue #90).
        private weak var observedDocumentView: NSView?

        private let tokens = ObserverTokens()

        private final class ObserverTokens: @unchecked Sendable {
            var observers: [any NSObjectProtocol] = []
            var documentObservers: [any NSObjectProtocol] = []
            var keyMonitor: Any?
        }

        private static let scrollSpecialKeys: Set<NSEvent.SpecialKey> = [
            .pageUp, .pageDown, .home, .end, .upArrow, .downArrow,
        ]

        init(
            onUserScroll: @escaping (CGFloat, Bool) -> Void,
            onBottomDistanceChanged: @escaping (CGFloat, Bool) -> Void,
            bottomScroller: TranscriptBottomScroller,
            rebirthDialog: RebirthDialog?
        ) {
            self.onUserScroll = onUserScroll
            self.onBottomDistanceChanged = onBottomDistanceChanged
            self.bottomScroller = bottomScroller
            self.rebirthDialog = rebirthDialog
        }

        func attach(to scrollView: NSScrollView) {
            guard self.scrollView !== scrollView else { return }
            detach()
            self.scrollView = scrollView
            scrollView.identifier = TranscriptSelectionQuoter.scrollIdentifier
            lastKnownOriginY = scrollView.contentView.bounds.origin.y
            bottomScroller.attach(scrollView)

            let center = NotificationCenter.default
            scrollView.contentView.postsBoundsChangedNotifications = true
            syncDocumentObservers()

            tokens.observers.append(
                center.addObserver(
                    forName: NSScrollView.willStartLiveScrollNotification,
                    object: scrollView,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handleWillStartLiveScroll() }
                }
            )
            tokens.observers.append(
                center.addObserver(
                    forName: NSScrollView.didLiveScrollNotification,
                    object: scrollView,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handleDidLiveScroll() }
                }
            )
            tokens.observers.append(
                center.addObserver(
                    forName: NSScrollView.didEndLiveScrollNotification,
                    object: scrollView,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handleDidEndLiveScroll() }
                }
            )
            tokens.observers.append(
                center.addObserver(
                    forName: NSView.boundsDidChangeNotification,
                    object: scrollView.contentView,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handleBoundsDidChange() }
                }
            )

            tokens.keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                MainActor.assumeIsolated {
                    self?.handleKeyDown(event)
                }
                return event
            }
        }

        func detach() {
            for observer in tokens.observers {
                NotificationCenter.default.removeObserver(observer)
            }
            tokens.observers.removeAll()
            removeDocumentObservers()
            if let keyMonitor = tokens.keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
                tokens.keyMonitor = nil
            }
            scrollView?.identifier = nil
            scrollView = nil
            bottomScroller.detach()
            resetLiveScrollTracking()
        }

        /// Whether a user scroll gesture currently owns the viewport: a live
        /// scroll (trackpad, wheel, scroller drag, momentum) or a keyboard
        /// scroll step between key press and measurement.
        var userScrollActive: Bool {
            liveScrollStartOriginY != nil || keyboardScrollInFlight
        }

        /// Observe the scroll view's current document view for frame changes
        /// (issue #90): when lazy rows measure their real heights after a
        /// programmatic scroll, the document frame grows without the clip
        /// view's bounds moving. Re-installs when SwiftUI swaps the document
        /// view.
        func syncDocumentObservers() {
            guard let scrollView, let documentView = scrollView.documentView else { return }
            guard observedDocumentView !== documentView else { return }
            removeDocumentObservers()
            observedDocumentView = documentView
            documentView.postsFrameChangedNotifications = true
            tokens.documentObservers.append(
                NotificationCenter.default.addObserver(
                    forName: NSView.frameDidChangeNotification,
                    object: documentView,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handleGeometryChange() }
                }
            )
        }

        private func removeDocumentObservers() {
            for observer in tokens.documentObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            tokens.documentObservers.removeAll()
            observedDocumentView = nil
        }

        deinit {
            for observer in tokens.observers {
                NotificationCenter.default.removeObserver(observer)
            }
            for observer in tokens.documentObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            if let keyMonitor = tokens.keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
            }
        }

        private func resetLiveScrollTracking() {
            liveScrollStartOriginY = nil
            liveScrollLastOriginY = nil
            liveScrollStartDistance = nil
            liveScrollMovedUp = false
        }

        private func bottomDistance(of scrollView: NSScrollView) -> CGFloat? {
            guard let documentView = scrollView.documentView else { return nil }
            return ConversationFollowState.bottomDistance(
                contentBounds: documentView.bounds,
                visibleBounds: scrollView.contentView.bounds,
                isFlipped: documentView.isFlipped
            )
        }

        private func didMoveUp(from previousY: CGFloat, to currentY: CGFloat, isFlipped: Bool) -> Bool {
            isFlipped ? (currentY < previousY) : (currentY > previousY)
        }

        private func handleWillStartLiveScroll() {
            guard let scrollView else { return }
            let originY = scrollView.contentView.bounds.origin.y
            liveScrollStartOriginY = originY
            liveScrollLastOriginY = originY
            liveScrollStartDistance = bottomDistance(of: scrollView)
            liveScrollMovedUp = false
        }

        private func handleDidLiveScroll() {
            guard let scrollView, let distance = bottomDistance(of: scrollView) else { return }
            let originY = scrollView.contentView.bounds.origin.y
            let isFlipped = scrollView.documentView?.isFlipped ?? true

            // Without a preceding willStartLiveScroll there is no gesture
            // start to compare against; the fallbacks default to false (not
            // "moved up"), so a stray didLiveScroll cannot stop following on
            // its own (#62).
            let movedUpStep: Bool
            if let previousY = liveScrollLastOriginY ?? lastKnownOriginY {
                movedUpStep = didMoveUp(from: previousY, to: originY, isFlipped: isFlipped)
            } else {
                movedUpStep = false
            }

            let movedUpFromStart: Bool
            if let startY = liveScrollStartOriginY {
                movedUpFromStart = didMoveUp(from: startY, to: originY, isFlipped: isFlipped)
            } else {
                movedUpFromStart = movedUpStep
            }

            let movedAwayFromBottom: Bool
            if let startDistance = liveScrollStartDistance {
                movedAwayFromBottom = distance > startDistance
            } else {
                movedAwayFromBottom = false
            }

            if movedUpStep || movedUpFromStart || movedAwayFromBottom {
                liveScrollMovedUp = true
            }
            liveScrollLastOriginY = originY
            lastKnownOriginY = originY

            onUserScroll(distance, liveScrollMovedUp)
        }

        private func handleDidEndLiveScroll() {
            defer { resetLiveScrollTracking() }
            guard let scrollView, let distance = bottomDistance(of: scrollView) else { return }
            let originY = scrollView.contentView.bounds.origin.y
            let isFlipped = scrollView.documentView?.isFlipped ?? true
            if let startY = liveScrollStartOriginY,
               didMoveUp(from: startY, to: originY, isFlipped: isFlipped) {
                liveScrollMovedUp = true
            }
            if let startDistance = liveScrollStartDistance, distance > startDistance {
                liveScrollMovedUp = true
            }
            lastKnownOriginY = originY
            onUserScroll(distance, liveScrollMovedUp)
        }

        private func handleBoundsDidChange() {
            handleGeometryChange()
        }

        /// One geometry reading: visible-bounds and document-frame changes
        /// both land here, with the user-gesture flag so the follow state can
        /// tell layout drift from the user's own scrolling (issue #90).
        private func handleGeometryChange() {
            guard let scrollView else { return }
            // A re-anchor scroll from `TranscriptBottomScroller` emits
            // geometry notifications synchronously; those are our own doing,
            // not layout drift, and must not re-enter the follow state to
            // burn the re-anchor budget or schedule another scroll
            // (issue #105).
            guard !bottomScroller.isScrollingToBottom else { return }
            syncDocumentObservers()
            lastKnownOriginY = scrollView.contentView.bounds.origin.y
            guard let distance = bottomDistance(of: scrollView) else { return }
            onBottomDistanceChanged(distance, userScrollActive)
        }

        private func handleKeyDown(_ event: NSEvent) {
            guard rebirthDialog?.blocksMainWindow != true,
                  let scrollView,
                  let window = scrollView.window,
                  event.window === window,
                  window === NSApp.keyWindow,
                  window.attachedSheet == nil,
                  NSApp.modalWindow == nil,
                  let specialKey = event.specialKey,
                  Self.scrollSpecialKeys.contains(specialKey),
                  let responder = window.firstResponder as? NSView,
                  responder.isDescendant(of: scrollView)
            else {
                return
            }

            let beforeOriginY = scrollView.contentView.bounds.origin.y
            keyboardScrollInFlight = true
            DispatchQueue.main.async { [weak self, weak scrollView] in
                defer { self?.keyboardScrollInFlight = false }
                guard let self, let scrollView else { return }
                let afterOriginY = scrollView.contentView.bounds.origin.y
                guard afterOriginY != beforeOriginY,
                      let afterDistance = self.bottomDistance(of: scrollView)
                else {
                    return
                }
                // Direction only (issue #77): during a downward keyboard
                // scroll (End, Page Down) lazy rows keep mounting below the
                // viewport, so the bottom distance can grow across the step
                // even though the user scrolled toward the bottom. That
                // growth is new content arriving, not the user moving up,
                // and must not stop following again.
                let movedUp = ConversationFollowState.keyboardScrollMovedUp(
                    beforeOriginY: beforeOriginY,
                    afterOriginY: afterOriginY,
                    isFlipped: scrollView.documentView?.isFlipped ?? true
                )
                self.lastKnownOriginY = afterOriginY
                self.onUserScroll(afterDistance, movedUp)
            }
        }
    }
}

/// Scrolls the transcript's enclosing `NSScrollView` to the measured bottom
/// of its document view (issue #90).
///
/// SwiftUI's `ScrollViewProxy.scrollTo(bottomID, anchor: .bottom)` computes
/// its target offset from the *estimated* heights of not-yet-materialized
/// lazy rows; when those rows measure their real (taller) heights, the
/// document grows below the viewport and the view stops short of the true
/// bottom. The document view's AppKit bounds are the real, measured layout,
/// so scrolling the clip view to `document.maxY - clip.height` lands at the
/// true bottom and converges.
@MainActor
final class TranscriptBottomScroller {
    private weak var scrollView: NSScrollView?

    /// Issue #105: a re-anchor scroll is already queued, so the geometry
    /// callbacks of one layout pass coalesce into a single scroll.
    private var isReAnchorScheduled = false

    /// Issue #105: a re-anchor scroll is executing right now. Synchronous
    /// geometry notifications emitted by our own `clip.scroll(to:)` /
    /// `reflectScrolledClipView` must not re-enter re-anchoring. Read by the
    /// observer's coordinator.
    private(set) var isScrollingToBottom = false

    /// Current measured distance from the visible area's bottom to the
    /// document's bottom (`nil` while detached).
    var currentBottomDistance: CGFloat? {
        guard let scrollView, let documentView = scrollView.documentView else { return nil }
        return ConversationFollowState.bottomDistance(
            contentBounds: documentView.bounds,
            visibleBounds: scrollView.contentView.bounds,
            isFlipped: documentView.isFlipped
        )
    }

    /// Called by `TranscriptScrollObserver` when it locates the scroll view.
    fileprivate func attach(_ scrollView: NSScrollView) {
        self.scrollView = scrollView
    }

    /// Called by `TranscriptScrollObserver` when the observer goes away.
    fileprivate func detach() {
        scrollView = nil
        isReAnchorScheduled = false
        isScrollingToBottom = false
    }

    /// Queue one scroll to the measured bottom on the next run-loop turn
    /// (issue #105). At most one scroll is pending at a time, and none while
    /// a scroll is in flight, so a burst of geometry callbacks cannot queue a
    /// scroll storm that pegs the main thread at 100% CPU.
    func scheduleScrollToMeasuredBottom() {
        guard !isReAnchorScheduled, !isScrollingToBottom else { return }
        isReAnchorScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isReAnchorScheduled = false
            self.scrollToMeasuredBottom()
        }
    }

    /// Scroll so the bottom of the document view's measured bounds aligns
    /// with the bottom of the visible area. A no-op while detached, guarded
    /// against re-entrancy, and skipped when the clip view already sits at
    /// the constrained target (a redundant scroll would only emit more
    /// geometry notifications and feed a re-anchor loop, issue #105).
    func scrollToMeasuredBottom() {
        guard !isScrollingToBottom,
              let scrollView,
              let documentView = scrollView.documentView
        else { return }
        let clip = scrollView.contentView
        // A flipped document view has its origin at the top: target the
        // bottom edge minus the viewport height. An unflipped one has its
        // origin at the bottom already.
        let rawTargetY: CGFloat
        if documentView.isFlipped {
            rawTargetY = max(
                documentView.bounds.minY,
                documentView.bounds.maxY - clip.bounds.height
            )
        } else {
            rawTargetY = documentView.bounds.minY
        }
        // Constrain through the clip view so AppKit's own limits (content
        // insets, elastic scroll) decide the real target.
        let constrained = clip.constrainBoundsRect(
            NSRect(origin: CGPoint(x: clip.bounds.origin.x, y: rawTargetY), size: clip.bounds.size)
        ).origin
        // Already at the target within half a point: scrolling again would
        // notify geometry without moving anything.
        guard abs(constrained.y - clip.bounds.origin.y) >= 0.5 else { return }
        isScrollingToBottom = true
        defer { isScrollingToBottom = false }
        clip.scroll(to: constrained)
        scrollView.reflectScrolledClipView(clip)
    }
}
