import FleetCore
import SwiftUI
import Testing
@testable import PrimeFleet

@Suite @MainActor struct SidebarAccessibilityTests {
    @Test(arguments: SidebarListKind.botLists)
    func selectedBotHasNamedRetireButtonWithoutSelectingTheRowAgain(kind: SidebarListKind) throws {
        let entry = SidebarEntry(kind: kind, key: "bot-alpha")
        var retireCount = 0
        var selectionCount = 0
        let row = lifecycleRow(entry, isSelected: true, onSelect: { selectionCount += 1 }) {
            retireCount += 1
        }
        let action = try #require(row.lifecycleActionAccessibility)
        #expect(action.label == "Retire bot, bot-alpha")
        #expect(action.traits == .isButton)

        action.activate()
        #expect(retireCount == 1)
        #expect(selectionCount == 0)
    }

    @Test func ordinarySessionHasArchiveButtonOnlyWhenRevealed() throws {
        let entry = SidebarEntry(kind: .sessions, key: "fake-session", displayName: "Fixture session")
        var archiveCount = 0
        let hidden = lifecycleRow(entry, isSelected: false) { archiveCount += 1 }
        #expect(hidden.lifecycleActionAccessibility == nil)
        #expect(archiveCount == 0)

        let selected = lifecycleRow(entry, isSelected: true) { archiveCount += 1 }
        let action = try #require(selected.lifecycleActionAccessibility)
        #expect(action.label == "Archive session, Fixture session")
        #expect(action.traits == .isButton)
        action.activate()
        #expect(archiveCount == 1)
    }

    @Test func quickSearchHighlightsOnlyTheMatchingIdentityAndActivatesTheInvokedResult() {
        let bot = SidebarEntry(kind: .longRunning, key: "bot-alpha")
        // A session shown in Bots can share a key with a bot on a different tab.
        let session = SidebarEntry(kind: .sessions, key: bot.key, displayName: "Fixture session")
        let entries = [session, bot]
        var state = QuickSearchState()
        state.open(in: entries)
        state.moveSelection(1, in: entries)
        var activatedEntries: [SidebarEntry] = []
        var activatedTabs: [SidebarListKind] = []

        func row(_ entry: SidebarEntry, tab: SidebarListKind) -> QuickSearchResultRow {
            QuickSearchResultRow(entry: entry, tab: tab, tint: .idle, highlightedEntryID: state.highlightedEntryID) {
                activatedEntries.append($0)
                activatedTabs.append($1)
            }
        }

        let selected = row(bot, tab: .longRunning).actionAccessibility
        let other = row(session, tab: .bots).actionAccessibility
        #expect(selected.label == "bot-alpha, Long Running")
        #expect(selected.traits == [.isButton, .isSelected])
        #expect(other.label == "Fixture session, Bots")
        #expect(other.traits == .isButton)
        #expect(activatedEntries.isEmpty)

        other.activate()
        #expect(activatedEntries == [session])
        #expect(activatedTabs == [.bots])

        state.moveSelection(-1, in: entries)
        #expect(row(bot, tab: .longRunning).actionAccessibility.traits == .isButton)
        #expect(row(session, tab: .bots).actionAccessibility.traits == [.isButton, .isSelected])
    }

    private func lifecycleRow(
        _ entry: SidebarEntry, isSelected: Bool, onSelect: @escaping () -> Void = {}, activate: @escaping () -> Void
    ) -> QuietSidebarRow {
        QuietSidebarRow(
            entry: entry, isSelected: isSelected, isWorking: false, statusTint: .idle, isUnread: false,
            hasSubagentFailure: false, isPinned: false, showsBotsBadge: false, lastActivityText: nil,
            shortcutNumber: nil, onSelect: onSelect, onPinToggle: nil, botsVisibilityAction: nil,
            onRetireOrArchive: activate
        )
    }
}
