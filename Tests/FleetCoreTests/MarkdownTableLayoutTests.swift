import Foundation
import Testing
@testable import FleetCore

struct MarkdownTableLayoutTests {
    @Test(arguments: [2, 3, 4, 5, 6, 7, 8, 9, 10])
    func typicalTablesWrapOnWidePanes(columns: Int) {
        #expect(!shouldScroll(columns: columns, width: 1200))
    }

    @Test func portraitWidthWrapsWhenAllColumnsFit() {
        #expect(!shouldScroll(columns: 2, width: 560))
        #expect(!shouldScroll(columns: 7, width: 560))
        #expect(shouldScroll(columns: 10, width: 560))
    }

    @Test func veryNarrowPaneFallsBackToScrolling() {
        #expect(shouldScroll(columns: 2, width: 120))
    }

    @Test func manyColumnsScrollUntilThePaneIsWideEnough() {
        #expect(shouldScroll(columns: 15, width: 1024))
        #expect(!shouldScroll(columns: 15, width: 1440))
        #expect(shouldScroll(columns: 20, width: 1440))
    }

    @Test func widthThresholdIncludesGapsAndBothInsets() {
        // Three 60 pt columns, two 14 pt gaps, and two 8 pt insets.
        #expect(!shouldScroll(columns: 3, width: 224))
        #expect(shouldScroll(columns: 3, width: 223.5))
        #expect(!shouldScroll(columns: 3, width: 208, padding: 0))
        #expect(shouldScroll(columns: 3, width: 207.5, padding: 0))
        #expect(!shouldScroll(columns: 3, width: 180, spacing: 0, padding: 0))
    }

    @Test func singleOrMissingColumnsDoNotScroll() {
        for columns in [-1, 0, 1] {
            #expect(!shouldScroll(columns: columns, width: 1))
        }
    }

    @Test func unmeasuredWidthDoesNotTriggerScrolling() {
        #expect(!shouldScroll(columns: 15, width: 0))
        #expect(!shouldScroll(columns: 15, width: -1))
    }

    private func shouldScroll(
        columns: Int,
        width: CGFloat,
        spacing: CGFloat = 14,
        padding: CGFloat = 8
    ) -> Bool {
        MarkdownTableLayout.shouldScrollHorizontally(
            columnCount: columns,
            availableWidth: width,
            horizontalSpacing: spacing,
            horizontalPadding: padding
        )
    }
}
