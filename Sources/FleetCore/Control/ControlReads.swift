import Foundation

/// Facts that depend on AppKit or the packaged build, not on the view model.
@MainActor public protocol ControlAppFacts: AnyObject {
    var controlBuildCommit: String? { get }
    var controlFrontmost: Bool { get }
    var controlOpenDialog: String? { get }
}

/// The three reads use the same state and row ordering as the window. They
/// never select, refresh, attach, load a transcript, or write state.
@MainActor public final class ControlReads {
    private let viewModel: FleetViewModel
    private weak var app: (any ControlAppFacts)?

    public init(viewModel: FleetViewModel, app: any ControlAppFacts) {
        self.viewModel = viewModel
        self.app = app
    }

    func snapshot(_ route: ControlRoute) -> ControlSnapshot {
        let vm = viewModel
        let visible = vm.visibleList
        let selection = vm.selectedEntry.map { ControlSelection(entry: $0, tab: visible) }
        switch route {
        case .status:
            let tabCounts = Dictionary(uniqueKeysWithValues: SidebarListKind.allCases.map { list in
                (list.rawValue, ControlStatus.Counts(vm.tabCounts(for: list)))
            })
            var notices: [ControlStatus.Notice] = []
            if vm.lifecycleError != nil { notices.append(.lifecycle) }
            if vm.botLinkNotice != nil { notices.append(.botLink) }
            if vm.childViewNotice != nil { notices.append(.childView) }
            if vm.currentSendError != nil { notices.append(.send) }
            if vm.selectedRebirthNotice != nil { notices.append(.rebirth) }
            if vm.savedTranscriptRefreshError != nil { notices.append(.savedTranscriptRefresh) }
            return .status(ControlStatus(
                mode: vm.isDemoMode ? .demo : .real, pid: ProcessInfo.processInfo.processIdentifier,
                buildCommit: .init(app?.controlBuildCommit),
                permission: .init(state: vm.isDemoMode ? "demo" : "readOnly"), visibleTab: visible,
                selection: .init(selection), tabCounts: tabCounts, rosterFailure: .init(vm.rosterFailure?.controlName),
                openDialog: .init(app?.controlOpenDialog), notices: notices, frontmost: app?.controlFrontmost ?? false
            ))
        case .rows(let tab):
            let lists = tab.map { [$0] } ?? SidebarListKind.allCases
            let rows = lists.flatMap { list in
                let sections = vm.sectionsByList[list] ?? .empty
                let staff = Set(sections.staff.map(\.entry.listID))
                let pinned = Set(sections.pinned.map(\.listID))
                let selected = vm.selectedEntry(in: list)?.listID
                return vm.presentedEntries(in: list).map { entry in
                    let section: ControlRow.Section
                    if staff.contains(entry.listID) { section = .staff }
                    else if pinned.contains(entry.listID) { section = .pinned }
                    else if list == .bots && entry.kind == .sessions { section = .sessions }
                    else { section = .recent }
                    return ControlRow(tab: list, kind: entry.kind, section: section, key: entry.key,
                                      name: entry.displayName, sessionId: entry.sessionId, online: entry.isOnline,
                                      working: vm.isWorking(entry), unread: vm.unreadByList[entry.kind]?.contains(entry.key) == true,
                                      selected: selected == entry.listID, shownInBots: vm.isShownInBots(entry))
                }
            }
            return .rows(ControlRows(visibleTab: visible, rows: rows))
        case .conversation(let last):
            let root = ControlConversation(
                selection: .init(selection), viewingSubagent: vm.isViewingSubagentChild,
                connectionState: vm.connectionState.controlName, source: vm.transcriptSource.controlName,
                working: vm.isSelectedEntryWorking, rebirth: .init(vm.selectedRebirthItem?.controlName),
                continueState: .init(vm.selectedContinueAction.map { .init(state: $0.status.controlName, canActivate: $0.canActivate) }),
                draftLength: selection == nil ? 0 : vm.currentDraft.count
            )
            let tail = selection == nil ? [] : Array(vm.conversation.items.suffix(last))
            return .conversation(root, tail)
        }
    }
}

// The case payloads are Sendable. In particular, bounded text projection and
// activity summaries run with JSON encoding on the socket worker, not on MainActor.
enum ControlSnapshot: Sendable {
    case status(ControlStatus)
    case rows(ControlRows)
    case conversation(ControlConversation, [ConversationItem])

    func encode() throws -> Data {
        let encoder = JSONEncoder()
        switch self {
        case .status(let value): return try encoder.encode(value)
        case .rows(let value): return try encoder.encode(value)
        case .conversation(var value, let tail):
            value.items = tail.map(ControlItem.init)
            return try encoder.encode(value)
        }
    }
}

struct ControlNullable<Value: Encodable & Sendable>: Encodable, Sendable {
    let value: Value?
    init(_ value: Value?) { self.value = value }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        if let value { try container.encode(value) }
        else { try container.encodeNil() }
    }
}

struct ControlSelection: Encodable, Sendable {
    let tab: SidebarListKind
    let kind: SidebarListKind
    let key: String
    let sessionId: String

    init(entry: SidebarEntry, tab: SidebarListKind) {
        self.tab = tab
        kind = entry.kind
        key = entry.key
        sessionId = entry.sessionId
    }
}

struct ControlStatus: Encodable, Sendable {
    enum Mode: String, Encodable, Sendable { case demo, real }
    enum Notice: String, Encodable, Sendable { case lifecycle, botLink, childView, send, rebirth, savedTranscriptRefresh }

    struct Permission: Encodable, Sendable {
        let state: String
        let expiresAt = ControlNullable<String>(nil)
    }

    struct Counts: Encodable, Sendable {
        let attention: Int
        let running: Int
        let total: Int

        init(_ counts: SidebarTabCounts) {
            attention = counts.attention
            running = counts.running
            total = counts.total
        }
    }

    let apiVersion = 1
    let mode: Mode
    let pid: Int32
    let buildCommit: ControlNullable<String>
    let permission: Permission
    let visibleTab: SidebarListKind
    let selection: ControlNullable<ControlSelection>
    let tabCounts: [String: Counts]
    let rosterFailure: ControlNullable<String>
    let openDialog: ControlNullable<String>
    let notices: [Notice]
    let frontmost: Bool
}

struct ControlRows: Encodable, Sendable {
    let visibleTab: SidebarListKind
    let rows: [ControlRow]
}

struct ControlRow: Encodable, Sendable {
    enum Section: String, Encodable, Sendable { case staff, pinned, sessions, recent }

    let tab: SidebarListKind
    let kind: SidebarListKind
    let section: Section
    let key: String
    let name: String
    let sessionId: String
    let online: Bool
    let working: Bool
    let unread: Bool
    let selected: Bool
    let shownInBots: Bool
    // No shared menu policy yet. Null is unknown, not an empty menu.
    let actions = ControlNullable<[String]>(nil)
}

struct ControlConversation: Encodable, Sendable {
    struct ContinueState: Encodable, Sendable {
        let state: String
        let canActivate: Bool
    }

    let selection: ControlNullable<ControlSelection>
    let viewingSubagent: Bool
    let connectionState: String
    let source: String
    let working: Bool
    let rebirth: ControlNullable<String>
    let continueState: ControlNullable<ContinueState>
    let draftLength: Int
    var items: [ControlItem] = []
}

struct ControlItem: Encodable, Sendable {
    let kind: String
    let text: String
    let truncated: Bool

    init(_ item: ConversationItem) {
        let raw: String
        switch item {
        case .startPrompt(let value): (kind, raw) = ("startPrompt", value.text)
        case .user(let value): (kind, raw) = ("user", value.text)
        case .assistant(let value): (kind, raw) = ("assistant", value.text)
        case .activityGroup(let value): (kind, raw) = ("activityGroup", value.summary)
        case .compaction: (kind, raw) = ("compaction", "Context compacted")
        case .error(let value): (kind, raw) = ("error", value.isAborted ? "Turn aborted" : "Turn failed")
        case .spawnLine(let value): (kind, raw) = ("spawnLine", value.name)
        case .voiceClip: (kind, raw) = ("voiceClip", "Voice clip")
        }
        let end = raw.index(raw.startIndex, offsetBy: 4_000, limitedBy: raw.endIndex) ?? raw.endIndex
        text = String(raw[..<end])
        truncated = end != raw.endIndex
    }
}

private extension RosterFailure {
    var controlName: String {
        switch self {
        case .fleetFileUnreadable: "fleetFileUnreadable"
        case .daemonUnreachable: "daemonUnreachable"
        case .cliNotFound: "cliNotFound"
        }
    }
}

private extension ConversationConnectionState {
    var controlName: String {
        switch self {
        case .none: "none"
        case .offline: "offline"
        case .attaching: "attaching"
        case .attached: "attached"
        case .reconnecting: "reconnecting"
        case .error: "error"
        }
    }
}

private extension TranscriptSource {
    var controlName: String {
        switch self {
        case .none: "none"
        case .saved: "saved"
        case .live: "live"
        }
    }
}

private extension RebirthStatusItem {
    var controlName: String {
        switch self {
        case .available: "available"
        case .requesting: "requesting"
        case .requested: "requested"
        case .deliveryUnknown: "deliveryUnknown"
        }
    }
}

private extension ContinueAction.Status {
    var controlName: String {
        switch self {
        case .available: "available"
        case .claiming: "claiming"
        case .notSent: "notSent"
        case .deliveryUnknown: "deliveryUnknown"
        }
    }
}
