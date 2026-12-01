/// Bottom-anchored render window for very long transcripts (issue #71).
///
/// Mounting a multi-thousand-item session in one `LazyVStack` kept SwiftUI's
/// lazy layout machinery working over the whole transcript on every change
/// (the freeze in issue #71: `LazyStack.place(subviews:)` pegged at 100% of
/// the main thread). The transcript renders only its tail; the hidden head
/// stays in the model (ids stable), and a "Show earlier messages" control
/// grows the window on demand.
public enum TranscriptWindow {
    /// Items mounted in the lazy stack initially: enough to fill a tall
    /// window several times over, small enough that layout stays cheap.
    public static let initialSize = 300

    /// The next window size after one "Show earlier messages" click: double
    /// the current size, so repeated clicks reach the top in O(log n).
    public static func grown(from size: Int) -> Int {
        max(size * 2, size + initialSize)
    }

    /// The visible slice of `items` for a window of `windowSize`: the last
    /// `windowSize` items, or everything when the transcript is shorter.
    /// Slicing never renumbers item ids, so growing the window prepends rows
    /// without moving anything already on screen.
    public static func windowedItems<Item>(_ items: [Item], windowSize: Int) -> ArraySlice<Item> {
        guard items.count > windowSize else { return items[...] }
        return items.suffix(windowSize)
    }

    /// How many items are hidden above a window of `windowSize`.
    public static func hiddenCount(itemCount: Int, windowSize: Int) -> Int {
        max(0, itemCount - windowSize)
    }
}
