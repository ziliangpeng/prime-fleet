/// Observable view model wiring RosterService/RosterRefresher, sidebar ordering +
/// StateStore persistence, and live DaemonClient attach + ConversationModel
/// (requirements/product.md P1–P5; architecture.md A2–A7).
import Foundation
import Observation

/// Connection lifecycle of the conversation pane for the currently selected bot.
public enum ConversationConnectionState: Equatable, Sendable {
    case none
    case offline
    case attaching
    case attached
    case reconnecting(String)
    case error(String)
}

@MainActor
@Observable
public final class FleetViewModel {
    // MARK: - Observable UI state

    public private(set) var pinnedBots: [Bot] = []
    public private(set) var recentBots: [Bot] = []
    public private(set) var selectedBotName: String?
    public private(set) var rosterFailure: RosterFailure?
    public private(set) var hasLoadedRoster: Bool = false
    public private(set) var unreadBots: Set<String> = []
    public private(set) var conversation: ConversationModel = ConversationModel()
    public private(set) var connectionState: ConversationConnectionState = .none
    public private(set) var state: AppState
    public private(set) var draftsByBot: [String: String] = [:]
    public private(set) var pendingMessagesByBot: [String: [PendingMessage]] = [:]
    public private(set) var sendErrorByBot: [String: String] = [:]
    public private(set) var wakingBots: Set<String> = []
    public private(set) var sendingBots: Set<String> = []
    public private(set) var terminalError: String?
    public let isDemoMode: Bool

    // MARK: - Dependencies & internals

    private let store: StateStore
    private let rosterService: RosterService
    private let attacher: any SessionAttacher
    private let sender: any SessionSender
    private let terminalLauncher: any TerminalLaunching
    private let sessionPath: @Sendable (String) -> String
    private let cliPath: String
    private let now: @Sendable () -> Date
    private let foregroundInterval: TimeInterval
    private let backgroundInterval: TimeInterval
    private let reconnectDelay: TimeInterval
    private let activityFlag = ActiveFlag(isActive: true)

    private var refresher: RosterRefresher?
    private var botsByName: [String: Bot] = [:]
    private var baselineActivityAt: [String: Date] = [:]
    private var previousWorking: [String: Bool] = [:]

    private struct RecentlyWoken {
        let sessionId: String
        let activeSessionId: String
        let wokenAt: Date
    }

    private var recentlyWoken: [String: RecentlyWoken] = [:]

    private struct AttachTarget: Equatable {
        let botName: String
        let sessionId: String
        let activeSessionId: String
    }

    private var currentTarget: AttachTarget?
    private var loadedBotName: String?
    private var loadedSessionId: String?
    private var attachGeneration: UInt64 = 0
    private var attachTask: Task<Void, Never>?
    private var activeHandle: (any AttachedSessionHandle)?
    private var isStarted: Bool = false

    public init(
        store: StateStore,
        rosterService: RosterService,
        attacher: any SessionAttacher,
        sender: any SessionSender = DaemonSessionSender(),
        terminalLauncher: any TerminalLaunching = AppleScriptTerminalLauncher(),
        sessionPath: @escaping @Sendable (String) -> String = {
            AgentPaths.transcriptURL(sessionId: $0).path
        },
        cliPath: String = DaemonDiscovery.cliPath,
        isDemoMode: Bool = false,
        foregroundInterval: TimeInterval = RosterRefresher.foregroundInterval,
        backgroundInterval: TimeInterval = RosterRefresher.backgroundInterval,
        reconnectDelay: TimeInterval = 1.0,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.rosterService = rosterService
        self.attacher = attacher
        self.sender = sender
        self.terminalLauncher = terminalLauncher
        self.sessionPath = sessionPath
        self.cliPath = cliPath
        self.isDemoMode = isDemoMode
        self.foregroundInterval = foregroundInterval
        self.backgroundInterval = backgroundInterval
        self.reconnectDelay = reconnectDelay
        self.now = now
        self.state = store.load()
    }

    /// Production factory wiring `FleetFile`, `DaemonSessionLister`, `DaemonSessionAttacher`,
    /// `DaemonSessionSender`, `AppleScriptTerminalLauncher`, transcript-mtime fallback for
    /// offline bots, and `StateStore`.
    public static func makeProduction(
        agentDirectory: URL = AgentPaths.agentDirectory(),
        stateStore: StateStore = StateStore(),
        cliPath: String = DaemonDiscovery.cliPath,
        socketPath: String? = nil,
        isDemoMode: Bool = false
    ) -> FleetViewModel {
        let fleetFile = FleetFile(agentDirectory: agentDirectory)
        let lister = DaemonSessionLister(cliPath: cliPath, socketPath: socketPath)
        let offlineLastActivity: @Sendable (String) -> Date? = { sessionId in
            let url = AgentPaths.transcriptURL(sessionId: sessionId, agentDirectory: agentDirectory)
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            return attrs?[.modificationDate] as? Date
        }
        let rosterService = RosterService(
            fleetFile: fleetFile,
            lister: lister,
            offlineLastActivity: offlineLastActivity
        )
        let attacher = DaemonSessionAttacher(cliPath: cliPath, socketPath: socketPath)
        let sender = DaemonSessionSender(cliPath: cliPath, socketPath: socketPath)
        let resolveSessionPath: @Sendable (String) -> String = { sessionId in
            AgentPaths.transcriptURL(sessionId: sessionId, agentDirectory: agentDirectory).path
        }
        return FleetViewModel(
            store: stateStore,
            rosterService: rosterService,
            attacher: attacher,
            sender: sender,
            terminalLauncher: AppleScriptTerminalLauncher(),
            sessionPath: resolveSessionPath,
            cliPath: cliPath,
            isDemoMode: isDemoMode
        )
    }

    // MARK: - Computed helpers

    public var selectedBot: Bot? {
        guard let selectedBotName else { return nil }
        return botsByName[selectedBotName]
    }

    /// Visible sidebar bots in top-to-bottom order: Pinned first, then Recent (P3, P4).
    public var sidebarBots: [Bot] {
        pinnedBots + recentBots
    }

    /// Returns the bot at the 0-based top-to-bottom sidebar index (Pinned first,
    /// then Recent), or `nil` when `index` is out of range (P3, P4).
    public func bot(atSidebarIndex index: Int) -> Bot? {
        guard index >= 0 else { return nil }
        if index < pinnedBots.count {
            return pinnedBots[index]
        }
        let recentIndex = index - pinnedBots.count
        guard recentIndex < recentBots.count else { return nil }
        return recentBots[recentIndex]
    }

    /// Whether the currently selected bot is actively working (prefers live attached
    /// conversation events over the 3 s roster poll when attached).
    public var isSelectedBotWorking: Bool {
        guard let bot = selectedBot else { return false }
        return isWorking(bot)
    }

    public func isWorking(_ bot: Bot) -> Bool {
        if bot.name == selectedBotName,
            connectionState == .attached,
            currentTarget?.botName == bot.name
        {
            return conversation.isWorking
        }
        return bot.isWorking
    }

    public func isPinned(_ name: String) -> Bool {
        state.pinned.contains(name)
    }

    /// The Cmd+N shortcut number for `bot` in the visible sidebar order (Pinned
    /// first, then Recent): 1…9 for the first nine visible bots, `nil` beyond 9
    /// or when the bot is not visible (P4).
    public func shortcutNumber(for bot: Bot) -> Int? {
        guard let index = sidebarBots.firstIndex(where: { $0.name == bot.name }),
            index < 9
        else { return nil }
        return index + 1
    }

    /// Whether the currently selected bot is pinned (P3, P4).
    public var isSelectedBotPinned: Bool {
        guard let bot = selectedBot else { return false }
        return isPinned(bot.name)
    }

    public func isUnread(_ name: String) -> Bool {
        unreadBots.contains(name)
    }

    /// Effective refresh interval given current foreground/background state.
    public var currentRefreshInterval: TimeInterval {
        activityFlag.isActive ? foregroundInterval : backgroundInterval
    }

    // MARK: - Lifecycle

    /// Start periodic roster refreshes (first refresh runs immediately). Idempotent.
    public func start() {
        guard !isStarted else { return }
        isStarted = true
        let flag = activityFlag
        let fg = foregroundInterval
        let bg = backgroundInterval
        let service = rosterService
        let refresher = RosterRefresher(
            refresh: { await service.refresh() },
            interval: { flag.isActive ? fg : bg },
            onUpdate: { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    self?.applyRosterSnapshot(snapshot)
                }
            }
        )
        self.refresher = refresher
        refresher.start()
    }

    /// Stop periodic refreshes and detach from any attached session cleanly.
    public func stop() {
        isStarted = false
        refresher?.stop()
        refresher = nil
        teardownAttachment(resetConversation: false)
    }

    /// Trigger an immediate roster refresh outside the periodic timer.
    @discardableResult
    public func refreshNow() async -> RosterSnapshot {
        let snapshot = await rosterService.refresh()
        applyRosterSnapshot(snapshot)
        return snapshot
    }

    /// Update foreground/background status so the refresh cadence switches between 3 s and 15 s (P2).
    public func setAppActive(_ isActive: Bool) {
        let wasActive = activityFlag.set(isActive)
        if isActive && !wasActive && isStarted {
            Task { [weak self] in
                await self?.refreshNow()
            }
        }
    }

    // MARK: - User actions

    /// Select a bot in the sidebar. Clears unread state without changing Recent order (P3, P4).
    public func selectBot(_ name: String?) {
        guard name != selectedBotName else { return }
        if let previous = selectedBotName, botsByName[previous] != nil {
            markBotSeen(previous)
        }
        selectedBotName = name
        if state.selected != name {
            state.selected = name
            persistState()
        }
        if let name {
            markBotSeen(name)
        }
        syncAttachmentForSelection(forceReconnect: false)
    }

    /// Select the bot at the 0-based top-to-bottom sidebar index (Pinned first,
    /// then Recent). Out-of-range indices are a no-op. Delegates to `selectBot(_:)`
    /// so attaching, clearing unread, persisting selection, and preserving Recent
    /// order match clicking the row (P3, P4).
    public func selectBot(atSidebarIndex index: Int) {
        guard let bot = bot(atSidebarIndex: index) else { return }
        selectBot(bot.name)
    }

    /// Pin a bot (appends to the end of Pinned and persists; P3).
    public func pin(_ name: String) {
        let before = state
        state.pin(name)
        guard state != before else { return }
        persistState()
        recomputeSections()
    }

    /// Unpin a bot (moves back to Recent by automatic order and persists; P3).
    public func unpin(_ name: String) {
        let before = state
        state.unpin(name)
        guard state != before else { return }
        persistState()
        recomputeSections()
    }

    /// Toggle pin/unpin for `name`, delegating to `pin(_:)` / `unpin(_:)` (P3, P4).
    public func togglePin(_ name: String) {
        if isPinned(name) {
            unpin(name)
        } else {
            pin(name)
        }
    }

    /// Toggle pin/unpin for the currently selected bot; no-op when no bot is selected (P3, P4).
    public func togglePinSelectedBot() {
        guard let bot = selectedBot else { return }
        togglePin(bot.name)
    }

    /// Drag-reorder within the visible Pinned section, preserving any retired names in `state.pinned` (P3, A6).
    public func movePinned(fromOffsets source: IndexSet, toOffset destination: Int) {
        var visible = pinnedBots.map(\.name)
        guard !visible.isEmpty, !source.isEmpty else { return }
        let sortedSource = source.sorted().filter { visible.indices.contains($0) }
        guard !sortedSource.isEmpty else { return }

        let moving = sortedSource.map { visible[$0] }
        var adjustedDestination = destination
        for idx in sortedSource.reversed() {
            visible.remove(at: idx)
            if idx < adjustedDestination {
                adjustedDestination -= 1
            }
        }
        let clamped = min(max(adjustedDestination, 0), visible.count)
        visible.insert(contentsOf: moving, at: clamped)

        let visibleSet = Set(visible)
        var nextVisible = visible.makeIterator()
        var updatedPinned: [String] = []
        updatedPinned.reserveCapacity(state.pinned.count)
        for name in state.pinned {
            if visibleSet.contains(name), let replacement = nextVisible.next() {
                updatedPinned.append(replacement)
            } else {
                updatedPinned.append(name)
            }
        }

        guard updatedPinned != state.pinned else { return }
        state.pinned = updatedPinned
        persistState()
        recomputeSections()
    }

    /// Retry attaching to the currently selected online bot.
    public func retryAttach() {
        syncAttachmentForSelection(forceReconnect: true)
    }

    // MARK: - Input, send mode, sending, waking, Open in Terminal (P6, P7)

    /// Persisted send mode: `.followUp` (default) or `.steer` (P6, A6).
    public var sendMode: SendMode {
        state.sendMode
    }

    public func setSendMode(_ mode: SendMode) {
        guard state.sendMode != mode else { return }
        state.sendMode = mode
        persistState()
    }

    public func draft(for botName: String) -> String {
        draftsByBot[botName] ?? ""
    }

    public func setDraft(_ text: String, for botName: String) {
        if text.isEmpty {
            draftsByBot.removeValue(forKey: botName)
        } else {
            draftsByBot[botName] = text
        }
    }

    public var currentDraft: String {
        get {
            guard let name = selectedBotName else { return "" }
            return draft(for: name)
        }
        set {
            guard let name = selectedBotName else { return }
            setDraft(newValue, for: name)
        }
    }

    public func pendingMessages(for botName: String) -> [PendingMessage] {
        pendingMessagesByBot[botName] ?? []
    }

    public var currentPendingMessages: [PendingMessage] {
        guard let name = selectedBotName else { return [] }
        return pendingMessages(for: name)
    }

    public func sendError(for botName: String) -> String? {
        sendErrorByBot[botName]
    }

    public var currentSendError: String? {
        guard let name = selectedBotName else { return nil }
        return sendError(for: name)
    }

    public func clearSendError(for botName: String) {
        sendErrorByBot.removeValue(forKey: botName)
    }

    public func clearTerminalError() {
        terminalError = nil
    }

    public func isWaking(_ botName: String) -> Bool {
        wakingBots.contains(botName)
    }

    public func isSending(_ botName: String) -> Bool {
        sendingBots.contains(botName)
    }

    public var isSelectedBotWaking: Bool {
        guard let name = selectedBotName else { return false }
        return isWaking(name)
    }

    public var isSelectedBotSending: Bool {
        guard let name = selectedBotName else { return false }
        return isSending(name)
    }

    public var canSendCurrentDraft: Bool {
        guard let name = selectedBotName, botsByName[name] != nil else { return false }
        guard !sendingBots.contains(name), !wakingBots.contains(name) else { return false }
        return !draft(for: name).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Submit the selected bot's current draft through the daemon.
    public func sendMessage() async {
        guard let botName = selectedBotName else { return }
        await sendMessage(for: botName)
    }

    /// Submit `botName`'s draft as a genuine user message (P6, A3).
    /// Wakes an offline bot automatically (`openSavedSession`), attaches so live
    /// events arrive immediately, sends using `state.sendMode`, records `lastSentAt`,
    /// and updates Recent ordering. On failure, keeps the text in the draft and sets
    /// an error line without changing `lastSentAt`.
    public func sendMessage(for botName: String) async {
        guard let bot = botsByName[botName] else { return }
        guard !sendingBots.contains(botName), !wakingBots.contains(botName) else { return }

        let originalDraft = draft(for: botName)
        let messageText = originalDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !messageText.isEmpty else { return }

        let mode = state.sendMode
        sendErrorByBot.removeValue(forKey: botName)
        draftsByBot.removeValue(forKey: botName)
        sendingBots.insert(botName)

        let baseline = computePendingBaseline(for: botName, text: messageText)
        let pending = PendingMessage(
            text: messageText,
            mode: mode,
            sentAt: now(),
            baselineMatchingCount: baseline
        )
        pendingMessagesByBot[botName, default: []].append(pending)

        var didWake = false
        do {
            let activeSessionId: String
            if bot.isOnline, let liveId = bot.activeSessionId {
                activeSessionId = liveId
            } else {
                didWake = true
                wakingBots.insert(botName)
                let path = sessionPath(bot.sessionId)
                let wokenId = try await sender.openSavedSession(sessionPath: path)
                let wokenAt = now()
                recentlyWoken[botName] = RecentlyWoken(
                    sessionId: bot.sessionId,
                    activeSessionId: wokenId,
                    wokenAt: wokenAt
                )
                let updatedBot = Bot(
                    name: bot.name,
                    sessionId: bot.sessionId,
                    activeSessionId: wokenId,
                    isOnline: true,
                    isWorking: false,
                    lastActivityAt: bot.lastActivityAt ?? wokenAt
                )
                botsByName[botName] = updatedBot
                recomputeSections()

                // Attach before sending when viewing this bot so history loads first,
                // giving an exact baseline for pending-bubble reconciliation and
                // capturing the immediate live events of the reply.
                if selectedBotName == botName {
                    await attachForWake(
                        botName: botName,
                        sessionId: bot.sessionId,
                        activeSessionId: wokenId
                    )
                    updatePendingBaseline(
                        id: pending.id,
                        botName: botName,
                        text: messageText
                    )
                }
                activeSessionId = wokenId
            }

            try await sender.send(
                activeSessionId: activeSessionId,
                message: messageText,
                mode: mode
            )

            wakingBots.remove(botName)
            sendingBots.remove(botName)

            let sentAt = now()
            state.recordSent(botName, at: sentAt)
            markBotSeen(botName)
            persistState()
            recomputeSections()
            reconcilePendingMessages(for: botName)

            if didWake {
                Task { [weak self] in
                    await self?.refreshNow()
                }
            }
        } catch {
            wakingBots.remove(botName)
            sendingBots.remove(botName)
            removePendingMessage(id: pending.id, for: botName)
            if draftsByBot[botName]?.isEmpty ?? true {
                draftsByBot[botName] = originalDraft
            }
            sendErrorByBot[botName] = String(describing: error)
        }
    }

    /// Build the configured (or default) terminal command for `botName` and open
    /// it in Terminal.app (P4, P7).
    public func openInTerminal(_ botName: String) async {
        guard let bot = botsByName[botName] else { return }
        terminalError = nil
        let command = TerminalCommandBuilder.buildCommand(
            for: bot,
            template: state.terminalCommand,
            cliPath: cliPath
        )
        do {
            try await terminalLauncher.launch(command: command)
        } catch {
            terminalError = String(describing: error)
        }
    }

    // MARK: - Roster application

    func applyRosterSnapshot(_ snapshot: RosterSnapshot) {
        hasLoadedRoster = true
        rosterFailure = snapshot.failure

        var stateChanged = false

        if !snapshot.renames.isEmpty {
            let before = state
            state.applyRenames(snapshot.renames)
            if state != before {
                stateChanged = true
            }
            for rename in snapshot.renames {
                if selectedBotName == rename.from {
                    selectedBotName = rename.to
                }
                if unreadBots.remove(rename.from) != nil {
                    unreadBots.insert(rename.to)
                }
                if let baseline = baselineActivityAt.removeValue(forKey: rename.from),
                    baselineActivityAt[rename.to] == nil
                {
                    baselineActivityAt[rename.to] = baseline
                }
                if let wasWorking = previousWorking.removeValue(forKey: rename.from),
                    previousWorking[rename.to] == nil
                {
                    previousWorking[rename.to] = wasWorking
                }
                if let draft = draftsByBot.removeValue(forKey: rename.from),
                    draftsByBot[rename.to] == nil
                {
                    draftsByBot[rename.to] = draft
                }
                if let pending = pendingMessagesByBot.removeValue(forKey: rename.from),
                    pendingMessagesByBot[rename.to] == nil
                {
                    pendingMessagesByBot[rename.to] = pending
                }
                if let sendErr = sendErrorByBot.removeValue(forKey: rename.from),
                    sendErrorByBot[rename.to] == nil
                {
                    sendErrorByBot[rename.to] = sendErr
                }
                if wakingBots.remove(rename.from) != nil {
                    wakingBots.insert(rename.to)
                }
                if sendingBots.remove(rename.from) != nil {
                    sendingBots.insert(rename.to)
                }
                if let woken = recentlyWoken.removeValue(forKey: rename.from),
                    recentlyWoken[rename.to] == nil
                {
                    recentlyWoken[rename.to] = woken
                }
            }
        }

        let previousBots = botsByName
        var nextBots = Dictionary(uniqueKeysWithValues: snapshot.bots.map { ($0.name, $0) })
        let currentTime = now()
        for (name, bot) in nextBots {
            if let old = previousBots[name], old.sessionId != bot.sessionId {
                pendingMessagesByBot.removeValue(forKey: name)
                recentlyWoken.removeValue(forKey: name)
            }
            if let woken = recentlyWoken[name] {
                if bot.isOnline {
                    recentlyWoken.removeValue(forKey: name)
                } else if bot.sessionId == woken.sessionId
                    && (wakingBots.contains(name) || currentTime.timeIntervalSince(woken.wokenAt) < 5.0)
                {
                    nextBots[name] = Bot(
                        name: bot.name,
                        sessionId: bot.sessionId,
                        activeSessionId: woken.activeSessionId,
                        isOnline: true,
                        isWorking: bot.isWorking,
                        lastActivityAt: bot.lastActivityAt ?? woken.wokenAt
                    )
                } else if !wakingBots.contains(name) {
                    recentlyWoken.removeValue(forKey: name)
                }
            }
        }
        botsByName = nextBots
        recomputeSections()

        // Resolve selection: restore saved selection on initial load, or fall back to
        // the first ordered bot if the selected bot retired (P2).
        let orderedFirst = pinnedBots.first?.name ?? recentBots.first?.name
        if selectedBotName == nil {
            if let saved = state.selected, botsByName[saved] != nil {
                selectedBotName = saved
            } else if let first = orderedFirst {
                selectedBotName = first
                if state.selected != first {
                    state.selected = first
                    stateChanged = true
                }
            }
        } else if let current = selectedBotName, botsByName[current] == nil {
            selectedBotName = orderedFirst
            if state.selected != orderedFirst {
                state.selected = orderedFirst
                stateChanged = true
            }
        }

        // Update unread indicators across all active bots.
        let activeNames = Set(snapshot.bots.map(\.name))
        unreadBots = unreadBots.intersection(activeNames)

        for bot in snapshot.bots {
            let wasWorking = previousWorking[bot.name] ?? false
            previousWorking[bot.name] = bot.isWorking

            if bot.name == selectedBotName {
                unreadBots.remove(bot.name)
                baselineActivityAt.removeValue(forKey: bot.name)
                let seenCandidate = latestTimestamp(
                    now(),
                    bot.lastActivityAt,
                    loadedBotName == bot.name ? conversation.lastAssistantReplyAt : nil
                )
                if state.lastSeenAt[bot.name] == nil || state.lastSeenAt[bot.name]! < seenCandidate {
                    state.recordSeen(bot.name, at: seenCandidate)
                    stateChanged = true
                }
                continue
            }

            if let seenAt = state.lastSeenAt[bot.name] {
                if let activity = bot.lastActivityAt, activity > seenAt {
                    unreadBots.insert(bot.name)
                } else if wasWorking && !bot.isWorking {
                    unreadBots.insert(bot.name)
                }
            } else {
                if let baseline = baselineActivityAt[bot.name] {
                    if let activity = bot.lastActivityAt, activity > baseline {
                        unreadBots.insert(bot.name)
                    } else if wasWorking && !bot.isWorking {
                        unreadBots.insert(bot.name)
                    }
                } else if let activity = bot.lastActivityAt {
                    baselineActivityAt[bot.name] = activity
                } else if wasWorking && !bot.isWorking {
                    unreadBots.insert(bot.name)
                }
            }
        }

        if stateChanged {
            persistState()
        }

        syncAttachmentForSelection(forceReconnect: false)
    }

    // MARK: - Attachment & streaming

    private func syncAttachmentForSelection(forceReconnect: Bool) {
        guard let bot = selectedBot else {
            teardownAttachment(resetConversation: true)
            loadedBotName = nil
            loadedSessionId = nil
            connectionState = .none
            return
        }

        guard let activeSessionId = bot.activeSessionId, bot.isOnline else {
            let sameLoadedSession = loadedBotName == bot.name && loadedSessionId == bot.sessionId
            teardownAttachment(resetConversation: !sameLoadedSession)
            loadedBotName = bot.name
            loadedSessionId = bot.sessionId
            connectionState = .offline
            return
        }

        let target = AttachTarget(
            botName: bot.name,
            sessionId: bot.sessionId,
            activeSessionId: activeSessionId
        )

        if !forceReconnect, currentTarget == target {
            switch connectionState {
            case .attaching, .attached, .reconnecting:
                return
            case .none, .offline, .error:
                break
            }
        }

        let isNewSession = loadedBotName != bot.name || loadedSessionId != bot.sessionId
        teardownAttachment(resetConversation: isNewSession)
        loadedBotName = bot.name
        loadedSessionId = bot.sessionId
        currentTarget = target

        beginAttach(target: target, isReconnect: false)
    }

    private func beginAttach(target: AttachTarget, isReconnect: Bool) {
        attachGeneration += 1
        let generation = attachGeneration
        attachTask?.cancel()

        if !isReconnect {
            connectionState = .attaching
        }

        let cursor = isReconnect ? conversation.resumeCursor : nil
        let attacher = self.attacher

        attachTask = Task { @MainActor [weak self] in
            do {
                let result = try await attacher.attach(
                    activeSessionId: target.activeSessionId,
                    resumeCursor: cursor,
                    onEvent: { [weak self] frame in
                        Task { @MainActor [weak self] in
                            self?.handleLiveEvent(frame, generation: generation, target: target)
                        }
                    },
                    onDisconnect: { [weak self] in
                        Task { @MainActor [weak self] in
                            self?.handleUnexpectedDisconnect(generation: generation, target: target)
                        }
                    }
                )

                guard let self, self.attachGeneration == generation, !Task.isCancelled else {
                    await result.handle.detach()
                    return
                }

                self.activeHandle = result.handle
                // On a resume-cursor reconnect where the daemon replays deltas rather than
                // resending the full transcript, preserve existing items.
                let keepExistingOnReplay = isReconnect
                    && result.snapshot.activeSessionId == self.conversation.activeSessionId
                    && result.snapshot.messages.isEmpty
                    && !self.conversation.items.isEmpty
                if !keepExistingOnReplay {
                    self.conversation.load(snapshot: result.snapshot)
                }
                self.connectionState = .attached
                self.reconcilePendingMessages(for: target.botName)
                self.markBotSeen(target.botName)
                result.handle.startDeliveringEvents()
            } catch {
                guard let self, self.attachGeneration == generation, !Task.isCancelled else {
                    return
                }
                if isReconnect {
                    self.scheduleReconnect(
                        generation: generation,
                        target: target,
                        reason: String(describing: error)
                    )
                } else {
                    self.connectionState = .error(String(describing: error))
                }
            }
        }
    }

    private func handleLiveEvent(
        _ frame: DaemonEventFrame,
        generation: UInt64,
        target: AttachTarget
    ) {
        guard attachGeneration == generation, currentTarget == target else { return }

        if frame.type == "daemon_closing" {
            handleUnexpectedDisconnect(generation: generation, target: target)
            return
        }

        if frame.type == "session_closed" {
            _ = conversation.apply(frame)
            let handle = activeHandle
            activeHandle = nil
            currentTarget = nil
            connectionState = .offline
            if let handle {
                Task { await handle.detach() }
            }
            Task { [weak self] in
                await self?.refreshNow()
            }
            return
        }

        let changed = conversation.apply(frame)
        if changed {
            reconcilePendingMessages(for: target.botName)
            if selectedBotName == target.botName {
                markBotSeen(target.botName)
            }
        }
    }

    private func handleUnexpectedDisconnect(generation: UInt64, target: AttachTarget) {
        guard attachGeneration == generation, currentTarget == target else { return }
        activeHandle = nil
        scheduleReconnect(generation: generation, target: target, reason: "Reconnecting to daemon…")
    }

    private func scheduleReconnect(generation: UInt64, target: AttachTarget, reason: String) {
        guard attachGeneration == generation, currentTarget == target else { return }
        connectionState = .reconnecting(reason)
        let delay = reconnectDelay
        attachTask?.cancel()
        attachTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard let self, self.attachGeneration == generation, !Task.isCancelled else { return }
            guard self.currentTarget == target else { return }
            self.beginAttach(target: target, isReconnect: true)
        }
    }

    private func teardownAttachment(resetConversation: Bool) {
        attachGeneration += 1
        attachTask?.cancel()
        attachTask = nil
        currentTarget = nil
        let handle = activeHandle
        activeHandle = nil
        if let handle {
            Task { await handle.detach() }
        }
        if resetConversation {
            conversation = ConversationModel()
        }
    }

    /// Attach synchronously during an offline wake before sending the user's message,
    /// so saved history loads first and live events from the new turn arrive immediately.
    private func attachForWake(botName: String, sessionId: String, activeSessionId: String) async {
        let target = AttachTarget(
            botName: botName,
            sessionId: sessionId,
            activeSessionId: activeSessionId
        )
        let isNewSession = loadedBotName != botName || loadedSessionId != sessionId
        teardownAttachment(resetConversation: isNewSession)
        loadedBotName = botName
        loadedSessionId = sessionId
        currentTarget = target
        attachGeneration += 1
        let generation = attachGeneration
        connectionState = .attaching

        do {
            let result = try await attacher.attach(
                activeSessionId: activeSessionId,
                resumeCursor: nil,
                onEvent: { [weak self] frame in
                    Task { @MainActor [weak self] in
                        self?.handleLiveEvent(frame, generation: generation, target: target)
                    }
                },
                onDisconnect: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.handleUnexpectedDisconnect(generation: generation, target: target)
                    }
                }
            )
            guard attachGeneration == generation, currentTarget == target else {
                await result.handle.detach()
                return
            }
            activeHandle = result.handle
            conversation.load(snapshot: result.snapshot)
            connectionState = .attached
            reconcilePendingMessages(for: botName)
            markBotSeen(botName)
            result.handle.startDeliveringEvents()
        } catch {
            // Do not abort the send if pre-send attach failed; the post-wake roster
            // refresh or user retry will attach cleanly.
            if attachGeneration == generation, currentTarget == target {
                connectionState = .error(String(describing: error))
            }
        }
    }

    // MARK: - Pending message reconciliation

    private func computePendingBaseline(for botName: String, text: String) -> Int {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let transcriptMatches = (loadedBotName == botName)
            ? matchingUserMessageCount(for: normalized)
            : 0
        let existingPendingMatches = (pendingMessagesByBot[botName] ?? []).filter {
            $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == normalized
        }.count
        return transcriptMatches + existingPendingMatches
    }

    private func updatePendingBaseline(id: UUID, botName: String, text: String) {
        guard var list = pendingMessagesByBot[botName],
            let idx = list.firstIndex(where: { $0.id == id })
        else { return }
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let transcriptMatches = (loadedBotName == botName)
            ? matchingUserMessageCount(for: normalized)
            : 0
        let earlierMatches = list[..<idx].filter {
            $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == normalized
        }.count
        let old = list[idx]
        list[idx] = PendingMessage(
            id: old.id,
            text: old.text,
            mode: old.mode,
            sentAt: old.sentAt,
            baselineMatchingCount: transcriptMatches + earlierMatches
        )
        pendingMessagesByBot[botName] = list
    }

    private func removePendingMessage(id: UUID, for botName: String) {
        guard var list = pendingMessagesByBot[botName] else { return }
        list.removeAll { $0.id == id }
        if list.isEmpty {
            pendingMessagesByBot.removeValue(forKey: botName)
        } else {
            pendingMessagesByBot[botName] = list
        }
    }

    private func reconcilePendingMessages(for botName: String) {
        guard loadedBotName == botName,
            let existing = pendingMessagesByBot[botName],
            !existing.isEmpty
        else { return }
        let remaining = existing.filter { pending in
            let normalized = pending.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return matchingUserMessageCount(for: normalized) <= pending.baselineMatchingCount
        }
        if remaining.isEmpty {
            pendingMessagesByBot.removeValue(forKey: botName)
        } else if remaining != existing {
            pendingMessagesByBot[botName] = remaining
        }
    }

    private func matchingUserMessageCount(for normalizedText: String) -> Int {
        conversation.items.reduce(0) { count, item in
            switch item {
            case let .startPrompt(user), let .user(user):
                let trimmed = user.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed == normalizedText ? count + 1 : count
            default:
                return count
            }
        }
    }

    // MARK: - Helpers

    private func recomputeSections() {
        let sidebarBots = botsByName.values.map(\.sidebarBot)
        let sections = orderSidebar(sidebarBots, state: state)
        pinnedBots = sections.pinned.compactMap { botsByName[$0.name] }
        recentBots = sections.recent.compactMap { botsByName[$0.name] }
    }

    private func markBotSeen(_ name: String) {
        unreadBots.remove(name)
        baselineActivityAt.removeValue(forKey: name)
        let candidate = latestTimestamp(
            now(),
            botsByName[name]?.lastActivityAt,
            loadedBotName == name ? conversation.lastAssistantReplyAt : nil
        )
        if let existing = state.lastSeenAt[name], existing >= candidate {
            return
        }
        state.recordSeen(name, at: candidate)
        persistState()
    }

    private func latestTimestamp(_ first: Date, _ others: Date?...) -> Date {
        var best = first
        for other in others {
            if let other, other > best {
                best = other
            }
        }
        return best
    }

    private func persistState() {
        try? store.save(state)
    }
}

/// Thread-safe foreground/background boolean read by `RosterRefresher`'s background loop.
private final class ActiveFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var active: Bool

    init(isActive: Bool) {
        self.active = isActive
    }

    var isActive: Bool {
        lock.withLock { active }
    }

    @discardableResult
    func set(_ newValue: Bool) -> Bool {
        lock.withLock {
            let old = active
            active = newValue
            return old
        }
    }
}
