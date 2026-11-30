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
    public let isDemoMode: Bool

    // MARK: - Dependencies & internals

    private let store: StateStore
    private let rosterService: RosterService
    private let attacher: any SessionAttacher
    private let now: @Sendable () -> Date
    private let foregroundInterval: TimeInterval
    private let backgroundInterval: TimeInterval
    private let reconnectDelay: TimeInterval
    private let activityFlag = ActiveFlag(isActive: true)

    private var refresher: RosterRefresher?
    private var botsByName: [String: Bot] = [:]
    private var baselineActivityAt: [String: Date] = [:]
    private var previousWorking: [String: Bool] = [:]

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
        isDemoMode: Bool = false,
        foregroundInterval: TimeInterval = RosterRefresher.foregroundInterval,
        backgroundInterval: TimeInterval = RosterRefresher.backgroundInterval,
        reconnectDelay: TimeInterval = 1.0,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.rosterService = rosterService
        self.attacher = attacher
        self.isDemoMode = isDemoMode
        self.foregroundInterval = foregroundInterval
        self.backgroundInterval = backgroundInterval
        self.reconnectDelay = reconnectDelay
        self.now = now
        self.state = store.load()
    }

    /// Production factory wiring `FleetFile`, `DaemonSessionLister`, `DaemonSessionAttacher`,
    /// transcript-mtime fallback for offline bots, and `StateStore`.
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
        return FleetViewModel(
            store: stateStore,
            rosterService: rosterService,
            attacher: attacher,
            isDemoMode: isDemoMode
        )
    }

    // MARK: - Computed helpers

    public var selectedBot: Bot? {
        guard let selectedBotName else { return nil }
        return botsByName[selectedBotName]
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
            }
        }

        botsByName = Dictionary(uniqueKeysWithValues: snapshot.bots.map { ($0.name, $0) })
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
        if changed && selectedBotName == target.botName {
            markBotSeen(target.botName)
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
