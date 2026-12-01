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
struct TranscriptScrollObserver: NSViewRepresentable {
    /// Called when the user scrolls the transcript, with the current bottom
    /// distance (points; positive = scrolled up) and whether the gesture moved
    /// upward (away from the bottom).
    let onUserScroll: (CGFloat, Bool) -> Void

    /// Called whenever the scroll view's visible bounds change (for example
    /// momentum landing at the bottom or a window resize), so the follow state
    /// can resume when the bottom comes back into view.
    let onBottomDistanceChanged: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onUserScroll: onUserScroll,
            onBottomDistanceChanged: onBottomDistanceChanged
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
        var onBottomDistanceChanged: (CGFloat) -> Void

        private weak var scrollView: NSScrollView?
        private var lastKnownOriginY: CGFloat?
        private var liveScrollStartOriginY: CGFloat?
        private var liveScrollLastOriginY: CGFloat?
        private var liveScrollStartDistance: CGFloat?
        private var liveScrollMovedUp = false

        private let tokens = ObserverTokens()

        private final class ObserverTokens: @unchecked Sendable {
            var observers: [any NSObjectProtocol] = []
            var keyMonitor: Any?
        }

        private static let scrollSpecialKeys: Set<NSEvent.SpecialKey> = [
            .pageUp, .pageDown, .home, .end, .upArrow, .downArrow,
        ]

        init(
            onUserScroll: @escaping (CGFloat, Bool) -> Void,
            onBottomDistanceChanged: @escaping (CGFloat) -> Void
        ) {
            self.onUserScroll = onUserScroll
            self.onBottomDistanceChanged = onBottomDistanceChanged
        }

        func attach(to scrollView: NSScrollView) {
            guard self.scrollView !== scrollView else { return }
            detach()
            self.scrollView = scrollView
            lastKnownOriginY = scrollView.contentView.bounds.origin.y

            let center = NotificationCenter.default
            scrollView.contentView.postsBoundsChangedNotifications = true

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
            if let keyMonitor = tokens.keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
                tokens.keyMonitor = nil
            }
            scrollView = nil
            resetLiveScrollTracking()
        }

        deinit {
            for observer in tokens.observers {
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
            guard let scrollView else { return }
            lastKnownOriginY = scrollView.contentView.bounds.origin.y
            guard let distance = bottomDistance(of: scrollView) else { return }
            onBottomDistanceChanged(distance)
        }

        private func handleKeyDown(_ event: NSEvent) {
            guard let scrollView,
                  let window = scrollView.window,
                  event.window === window,
                  let specialKey = event.specialKey,
                  Self.scrollSpecialKeys.contains(specialKey),
                  let responder = window.firstResponder as? NSView,
                  responder.isDescendant(of: scrollView)
            else {
                return
            }

            let beforeOriginY = scrollView.contentView.bounds.origin.y
            DispatchQueue.main.async { [weak self, weak scrollView] in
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
