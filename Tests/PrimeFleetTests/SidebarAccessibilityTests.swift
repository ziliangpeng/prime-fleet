import AppKit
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

    @Test func renderedRowsExposeButtonsAndDispatchAccessibilityPress() throws {
        let app = NSApplication.shared
        // Enable the accessibility tree for this test process without VoiceOver or a visible window.
        let enhancedUI = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let priorEnhancedUI = app.accessibilityAttributeValue(enhancedUI) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhancedUI)
        defer { app.accessibilitySetValue(priorEnhancedUI, forAttribute: enhancedUI) }

        let bot = SidebarEntry(kind: .longRunning, key: "bot-alpha", labels: [
            BotLabel(id: "long-running", displayName: "Long Running", color: .blue),
            BotLabel(id: "fixture", displayName: "Fixture", color: .gray, description: "Fixture label"),
        ])
        let session = SidebarEntry(kind: .sessions, key: "fake-session", displayName: "Fixture session")
        let hidden = SidebarEntry(kind: .sessions, key: "fake-hidden", displayName: "Hidden fixture")
        var lifecycleActions: [SidebarEntryID] = []
        var rowSelectionCount = 0
        var openedResult: SidebarEntryID?
        var openedTab: SidebarListKind?
        let root = VStack {
            lifecycleRow(bot, isSelected: true, showsBotsBadge: true, onSelect: { rowSelectionCount += 1 }) {
                lifecycleActions.append(bot.listID)
            }
            lifecycleRow(session, isSelected: true) { lifecycleActions.append(session.listID) }
            lifecycleRow(hidden, isSelected: false) { lifecycleActions.append(hidden.listID) }
            QuickSearchResultRow(entry: bot, tab: .longRunning, tint: .idle, highlightedEntryID: bot.listID) { _, _ in }
            QuickSearchResultRow(entry: session, tab: .bots, tint: .idle, highlightedEntryID: bot.listID) {
                openedResult = $0.listID
                openedTab = $1
            }
        }
        let size = CGSize(width: 300, height: 200)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: true)
        let host = NSHostingView(rootView: root.frame(width: size.width, height: size.height))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil) }

        let nodes = accessibilityNodes(in: host)
        let rowLabels = nodes.compactMap { accessibilityObject($0, "accessibilityLabel") as? String }
        #expect(rowLabels.filter { $0.contains("Shown in Bots") } == [
            "bot-alpha, Shown in Bots, Labels: Long Running; Fixture: Fixture label",
        ])
        #expect(!rowLabels.contains("B"))
        let buttons = nodes.filter {
            accessibilityObject($0, "accessibilityRole") as? String == NSAccessibility.Role.button.rawValue
        }
        let labels = buttons.compactMap { accessibilityObject($0, "accessibilityLabel") as? String }
        #expect(labels.sorted() == ["Archive session, Fixture session", "Fixture session, Bots",
                                    "Retire bot, bot-alpha", "bot-alpha, Long Running"].sorted())
        func button(named label: String) throws -> NSObject {
            try #require(buttons.first { accessibilityObject($0, "accessibilityLabel") as? String == label })
        }
        let retire = try button(named: "Retire bot, bot-alpha")
        let archive = try button(named: "Archive session, Fixture session")
        let highlighted = try button(named: "bot-alpha, Long Running")
        let other = try button(named: "Fixture session, Bots")
        #expect(accessibilityBool(highlighted, "isAccessibilitySelected"))
        #expect(!accessibilityBool(other, "isAccessibilitySelected"))
        #expect(accessibilityBool(retire, "accessibilityPerformPress"))
        #expect(accessibilityBool(archive, "accessibilityPerformPress"))
        #expect(accessibilityBool(other, "accessibilityPerformPress"))
        #expect(lifecycleActions == [bot.listID, session.listID])
        #expect(rowSelectionCount == 0)
        #expect(openedResult == session.listID)
        #expect(openedTab == .bots)
    }

    // SwiftUI's accessibility nodes respond to these selectors without conforming to NSAccessibilityProtocol.
    private func accessibilityNodes(in node: NSObject) -> [NSObject] {
        let children = accessibilityObject(node, "accessibilityChildren") as? [NSObject] ?? []
        return [node] + children.flatMap { accessibilityNodes(in: $0) }
    }

    private func accessibilityObject(_ node: NSObject, _ name: String) -> AnyObject? {
        let selector = NSSelectorFromString(name)
        guard node.responds(to: selector) else { return nil }
        return node.perform(selector)?.takeUnretainedValue()
    }

    private func accessibilityBool(_ node: NSObject, _ name: String) -> Bool {
        let selector = NSSelectorFromString(name)
        guard node.responds(to: selector) else { return false }
        typealias Method = @convention(c) (AnyObject, Selector) -> ObjCBool
        return unsafeBitCast(node.method(for: selector), to: Method.self)(node, selector).boolValue
    }

    private func lifecycleRow(
        _ entry: SidebarEntry, isSelected: Bool, showsBotsBadge: Bool = false,
        onSelect: @escaping () -> Void = {}, activate: @escaping () -> Void
    ) -> QuietSidebarRow {
        QuietSidebarRow(
            entry: entry, isSelected: isSelected, isWorking: false, statusTint: .idle, isUnread: false,
            hasSubagentFailure: false, isPinned: false, showsBotsBadge: showsBotsBadge, lastActivityText: nil,
            shortcutNumber: nil, onSelect: onSelect, onPinToggle: nil, botsVisibilityAction: nil,
            onRetireOrArchive: activate
        )
    }
}
