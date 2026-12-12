import Foundation

public enum HoverTooltipTiming {
    public static let showDelay: Duration = .milliseconds(250)
    public static let showDelaySeconds: TimeInterval = 0.25
}

public struct HoverTooltipState {
    public private(set) var isVisible = false
    private var isHovering = false
    private var generation: UInt64 = 0

    public init() {}

    public var pendingGeneration: UInt64? {
        isHovering && !isVisible ? generation : nil
    }

    public mutating func hoverChanged(isHovering: Bool) {
        guard self.isHovering != isHovering else { return }
        self.isHovering = isHovering
        generation &+= 1
        if !isHovering {
            isVisible = false
        }
    }

    public mutating func delayElapsed(generation: UInt64) {
        guard pendingGeneration == generation else { return }
        isVisible = true
    }
}

public enum HoverTooltipAlignment {
    public enum HorizontalEdge {
        case leading, trailing
    }

    public static func resolve(itemMidX: Double, containerWidth: Double) -> HorizontalEdge {
        itemMidX > containerWidth / 2 ? .trailing : .leading
    }
}
