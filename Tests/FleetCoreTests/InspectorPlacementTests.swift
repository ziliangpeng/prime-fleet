import CoreGraphics
import FleetCore
import Foundation
import Testing

@Test func inspectorPlacementTable() {
    #expect(InspectorPlacement.placement(windowWidth: 1020, windowHeight: 680) == .trailing)
    #expect(InspectorPlacement.placement(windowWidth: 900, windowHeight: 900) == .trailing)
    #expect(InspectorPlacement.placement(windowWidth: 1200, windowHeight: 1200) == .trailing)
    #expect(InspectorPlacement.placement(windowWidth: 899, windowHeight: 600) == .top)
    #expect(InspectorPlacement.placement(windowWidth: 1000, windowHeight: 1001) == .top)
    #expect(InspectorPlacement.placement(windowWidth: 900, windowHeight: 901) == .top)
    #expect(InspectorPlacement.placement(windowWidth: 740, windowHeight: 480) == .top)
}

@Test func inspectorMaxTopHeightBounds() {
    #expect(InspectorPlacement.topEmptyHeight == 44)
    #expect(InspectorPlacement.topDividerHeight == 1)

    #expect(InspectorPlacement.maxTopHeight(paneHeight: 480) == 179)
    #expect(InspectorPlacement.maxTopHeight(paneHeight: 499) == 198)
    #expect(InspectorPlacement.maxTopHeight(paneHeight: 500) == 199)
    #expect(InspectorPlacement.maxTopHeight(paneHeight: 501) == 200)
    #expect(InspectorPlacement.maxTopHeight(paneHeight: 680) == 272)
    #expect(InspectorPlacement.maxTopHeight(paneHeight: 800) == 320)
    #expect(InspectorPlacement.maxTopHeight(paneHeight: 1000) == 320)
    #expect(InspectorPlacement.maxTopHeight(paneHeight: 2000) == 320)

    // Never below the 132 pt floor, even at unsupported small heights.
    #expect(InspectorPlacement.maxTopHeight(paneHeight: 433) == 132)
    #expect(InspectorPlacement.maxTopHeight(paneHeight: 432) == 132)
    #expect(InspectorPlacement.maxTopHeight(paneHeight: 400) == 132)
    #expect(InspectorPlacement.maxTopHeight(paneHeight: 200) == 132)
    #expect(InspectorPlacement.maxTopHeight(paneHeight: 0) == 132)

    // At every supported window height (>= 480), the conversation keeps >= 300 pt
    // after subtracting both the top inspector strip and its 1 pt bottom hairline.
    for height in 480...2000 {
        let paneHeight = CGFloat(height)
        let cap = InspectorPlacement.maxTopHeight(paneHeight: paneHeight)
        #expect(cap >= InspectorPlacement.topMinHeight)
        #expect(cap <= InspectorPlacement.topMaxHeight)
        #expect(
            paneHeight - cap - InspectorPlacement.topDividerHeight
                >= InspectorPlacement.topReservedConversationHeight
        )
    }
}

@Test func sideQuestionEffectiveLayoutFollowsPlacement() {
    #expect(SideQuestionLayoutMode.panel.effectiveLayout(placement: .trailing) == .panel)
    #expect(SideQuestionLayoutMode.panel.effectiveLayout(placement: .top) == .inline)
    #expect(SideQuestionLayoutMode.inline.effectiveLayout(placement: .trailing) == .inline)
    #expect(SideQuestionLayoutMode.inline.effectiveLayout(placement: .top) == .inline)
}
