import Testing
@testable import FleetCore

struct HoverTooltipTests {
    @Test func enteringShowsOnlyAfterDelay() throws {
        var state = HoverTooltipState()
        state.hoverChanged(isHovering: true)
        let generation = try #require(state.pendingGeneration)
        #expect(!state.isVisible)

        state.delayElapsed(generation: generation)
        #expect(state.isVisible)
        #expect(state.pendingGeneration == nil)
    }

    @Test func exitingBeforeDelayCancelsShow() throws {
        var state = HoverTooltipState()
        state.hoverChanged(isHovering: true)
        let generation = try #require(state.pendingGeneration)

        state.hoverChanged(isHovering: false)
        state.delayElapsed(generation: generation)
        #expect(!state.isVisible)
        #expect(state.pendingGeneration == nil)
    }

    @Test func exitingAfterDelayHidesImmediately() throws {
        var state = HoverTooltipState()
        state.hoverChanged(isHovering: true)
        state.delayElapsed(generation: try #require(state.pendingGeneration))
        #expect(state.isVisible)

        state.hoverChanged(isHovering: false)
        #expect(!state.isVisible)
    }

    @Test func reenteringIgnoresStaleDelay() throws {
        var state = HoverTooltipState()
        state.hoverChanged(isHovering: true)
        let first = try #require(state.pendingGeneration)
        state.hoverChanged(isHovering: false)
        state.hoverChanged(isHovering: true)
        let second = try #require(state.pendingGeneration)

        state.delayElapsed(generation: first)
        #expect(!state.isVisible)
        state.delayElapsed(generation: second)
        #expect(state.isVisible)
    }

    @Test func alignsToNearerEdgeWithCenterLeading() {
        #expect(HoverTooltipAlignment.resolve(itemMidX: 30, containerWidth: 200) == .leading)
        #expect(HoverTooltipAlignment.resolve(itemMidX: 100, containerWidth: 200) == .leading)
        #expect(HoverTooltipAlignment.resolve(itemMidX: 170, containerWidth: 200) == .trailing)
    }
}
