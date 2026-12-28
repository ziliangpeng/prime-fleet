/// Observable view model wiring RosterService/RosterRefresher, sidebar ordering +
/// StateStore persistence, and live DaemonClient attach + ConversationModel
/// (requirements/system.md).
///
/// Issue #24 generalizes the sidebar to two lists — Bots (keyed by bot name)
/// and Sessions (keyed by session id) — that share ordering, pins, unread,
/// shortcuts, sending and waking. Only the visible list drives the
/// conversation pane, the input bar and the shortcuts; each list keeps its
/// own selection and records.
///
/// Issue #27 adds creating a new root session through the daemon ("+" in the
/// Sessions sidebar): `createSession` sends the daemon `create` command,
/// refreshes the roster so the session appears right away, selects and
/// attaches to it, and asks the input bar to take focus.
///
/// Issue #36 makes that flow immune to roster lag: the create response's ids
/// select and attach the new session immediately, and a provisional Sessions
/// row stands in until the roster lists the real one.
///
/// Issue #38 adds the status line's actions for the selected entry: switching
/// its model and thinking level (each behind an explicit confirmation — no
/// command is sent until the user confirms) and viewing its heartbeats and
/// subagents in popovers. The daemon sends no session event after
/// `set_model` / `set_thinking_level`, so both refresh the roster on success.
///
/// Issue #48 factors the offline wake out of the send path into one
/// `wake(entry:)` used by both: sending to an offline row (requirements/system/sending.md) and waking a
/// row without sending anything.
///
/// Issue #82 moves that wake state and logic into `WakeCoordinator`
/// (waking rows, wake errors, post-wake overlay); the view model keeps thin
/// forwards (`wake(_:)`, `isWaking`, `wakeError`).
///
/// Issue #83 replaces the sidebar's wake controls with a 1 s selection
/// dwell: staying on a selected offline row wakes it through the same single
/// wake path. The dwell timer and its cancel rules live in the coordinator
/// (injectable sleep and clock); `select(_:)` and list switching only notify
/// it, and the conversation area renders the dwell, wake and error states.
///
/// Issue #49 adds the one-click path: `quickCreateSession` reuses the create
/// flow with the home directory and no model, so "+" and Cmd+N need no sheet.
///
/// Issue #51 makes the main pane follow the subagent tree selection: a
/// loaded child is attached read-only while (and only while) it is viewed
/// (`childConversation`), an unloaded or finished child shows a summary
/// page built from roster rows and the parent's child-terminal notices, and
/// a deleted viewed child falls back to its parent with a notice. Nothing is
/// ever sent to a child.
///
/// Issue #115 adds click-to-record voice input to the composer: the mic
/// records a 16 kHz WAV clip, a user-configured OpenAI-compatible endpoint
/// transcribes it, and the transcript auto-sends to the row the mic was
/// pressed on — never touching the user's unsent draft.
///
/// Issue #127 turns each recording into a playable voice clip bubble: the
/// WAV is saved into a `VoiceClipStore` with retained clip history, the
/// clip appears in the chat at once with duration and waveform, the input
/// bar returns to idle immediately, and transcription runs silently in the
/// background — recording the elapsed time on the clip and delivering the
/// transcript when it finishes.
///
/// Issue #99 adds the zero-token lifecycle actions: Retire Bot (a confirmed
/// `fleet.json` edit plus a best-effort daemon `kill` of the live worker)
/// and Archive Session (a `state.json` key plus the same best-effort kill),
/// each with its recovery path — Reinstate in the Retired footer, Undo and
/// the Archived footer's Restore. Files and transcripts are never deleted.
import Foundation
import Observation

/// Reconnect delay schedule (issue #61): the base delay doubles with each
/// consecutive failed attempt, capped, so an unreachable daemon is not
/// hammered every second. Reset happens on a successful attach.
public enum ReconnectBackoff {
    /// The cap of the exponential schedule.
    public static let maxDelay: TimeInterval = 30

    /// The delay before reconnect attempt `attempt` (0-based, counting
    /// failures since the last successful attach).
    public static func delay(base: TimeInterval, attempt: Int) -> TimeInterval {
        guard base > 0 else { return 0 }
        let doubled = base * pow(2.0, Double(max(0, attempt)))
        return min(doubled, maxDelay)
    }
}

/// Spaces worker-replacement attaches of one live id. The first starts at once; each further one
/// is scheduled no earlier than the backoff delay after the previous scheduled start.
struct ReplacementAttachPacing {
    private var liveID: String?
    private var count = 0
    private var lastStart = Date.distantPast

    /// Seconds to wait before the replacement attach needed at `now`; records its scheduled start.
    mutating func nextDelay(liveID: String, now: Date, base: TimeInterval) -> TimeInterval {
        let elapsed = now.timeIntervalSince(lastStart)
        if self.liveID != liveID || elapsed >= ReconnectBackoff.maxDelay {
            self.liveID = liveID
            count = 0
        }
        let window = count == 0 ? 0 : ReconnectBackoff.delay(base: base, attempt: count - 1)
        let wait = min(window, max(0, window - elapsed))
        count += 1
        lastStart = now.addingTimeInterval(wait)
        return wait
    }
}

/// Connection lifecycle of the conversation pane for the currently selected row.
public enum ConversationConnectionState: Equatable, Sendable {
    case none
    case offline
    case attaching
    case attached
    case reconnecting(String)
    case error(String)
}

public enum TranscriptSource: Equatable, Sendable {
    case none, saved, live
}

/// Which form the loaded child pane shows for a connection state (#344): a
/// pure mapping so tests can assert the presentation without a render
/// harness (the `QuietContinueTail.showsButton` pattern); the child view
/// switches on it.
public enum ChildConnectionPresentation: Equatable, Sendable {
    /// The transcript alone (attached, or nothing in flight).
    case transcript
    /// The centered attaching spinner.
    case attaching
    /// The standalone error state with a Retry button (empty transcript —
    /// the normal case, a first attach that failed before anything loaded).
    case errorEmpty(String)
    /// The error banner with a Retry button above the kept transcript.
    case errorBanner(String)
    /// The reconnecting banner above the kept transcript.
    case reconnectingBanner(String)

    public static func presenting(
        state: ConversationConnectionState,
        itemsEmpty: Bool
    ) -> ChildConnectionPresentation {
        switch state {
        case .none, .offline, .attached: .transcript
        case .attaching: .attaching
        case let .error(reason): itemsEmpty ? .errorEmpty(reason) : .errorBanner(reason)
        case let .reconnecting(reason): .reconnectingBanner(reason)
        }
    }
}

/// Shared composer submission action for the Send button, its tooltip, and
/// Return / Option+Return key submission.
public enum ComposerSubmitAction: Equatable, Sendable {
    case none
    case sendDraft
    case sendUnsentVoiceClips
}

@MainActor
@Observable
public final class FleetViewModel {
    // MARK: - Observable UI state

    /// Which sidebar list is visible; persisted in `state.sidebarList` (#24).
    public private(set) var visibleList: SidebarListKind
    public private(set) var rosterFailure: RosterFailure?
    public private(set) var staffFailure: StaffFileError?
    public private(set) var botLinkNotice: String?
    public private(set) var hasLoadedRoster: Bool = false
    public private(set) var conversation: ConversationModel = ConversationModel()
    public private(set) var transcriptSource: TranscriptSource = .none
    public private(set) var savedTranscriptRefreshError: String?
    public private(set) var showsSavedTranscriptUpdatingTag = false
    @ObservationIgnored private var presentedSavedTranscript: TranscriptCacheEntry?
    @ObservationIgnored private var rejectedSavedTranscript = false
    @ObservationIgnored private var savedTagTask: Task<Void, Never>?
    public private(set) var connectionState: ConversationConnectionState = .none
    public private(set) var state: AppState
    public private(set) var draftsByEntry: [SidebarEntryID: String] = [:]
    public private(set) var pendingMessagesByEntry: [SidebarEntryID: [PendingMessage]] = [:]
    public private(set) var sendErrorByEntry: [SidebarEntryID: String] = [:]
    public var sendingEntries: Set<SidebarEntryID> {
        Set(inFlightSends.values.compactMap { send in
            !send.isRebirth || currentSendTarget(send) != nil ? send.row : nil
        })
    }
    public let isDemoMode: Bool

    private static let rebirthRequestsEnabledDefaultsKey = "rebirthRequestsEnabled"
    private static let transcriptCacheEnabledDefaultsKey = "transcriptCacheEnabled"
    private var rebirthEnabled = false
    private var rebirthEvidence: RebirthEvidence?
    private var rebirthHasMatchingAttach = false
    private var rebirthVerifiedAttachedDurableID: String?
    private var rebirthAttachedInstanceID: String?
    private var rebirthAttachmentObservedAt: ContinuousClock.Instant?
    private var rebirthAttachedWorkAt: ContinuousClock.Instant?
    private var rebirthIdentityChangedAt: ContinuousClock.Instant?
    private var rebirthObservedLiveTurnAt: ContinuousClock.Instant?
    private var rebirthRetryAt: ContinuousClock.Instant?
    private var rebirthObservedCompactionAt: ContinuousClock.Instant?
    private var stagedRebirth: RebirthConfirmation?
    private var rebirthOperations: [String: RebirthOperation] = [:]
    private var explicitSettingsWrites: [String: Int] = [:]
    private var modelSwitchClaims: [String: Int] = [:]
    private var rebirthSettingsRevision: [String: UInt64] = [:]
    @ObservationIgnored private var sendSettingsRevisions: [String: UInt64] = [:]
    @ObservationIgnored private var guardedActions: [UUID: GuardedAction] = [:]
    @ObservationIgnored private var guardedEcho = GuardedEchoReconciler()
    @ObservationIgnored private var provenSendCommit: (ProvenAttachment, GuardedSendModel?)?
    @ObservationIgnored var sendAdmissionClock: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    private struct RebirthOperation {
        enum Phase { case requesting, dispatched, requested, deliveryUnknown, notSent }
        let token: UUID
        var phase: Phase
    }

    // MARK: - Side questions (issue #235)

    public var rightInspectorTab: RightInspectorTab = .subagents
    public private(set) var isSideQuestionModeActive = false
    public var windowSize: CGSize = CGSize(width: CGFloat.infinity, height: 0) {
        didSet {
            let oldPlacement = InspectorPlacement.placement(
                windowWidth: oldValue.width,
                windowHeight: oldValue.height
            )
            let newPlacement = inspectorPlacement
            guard oldPlacement != newPlacement, isSideQuestionModeActive else { return }
            if newPlacement == .trailing, effectiveSideQuestionLayout == .panel {
                revealSideQuestions()
            } else if newPlacement == .top {
                revealSideQuestions()
            }
        }
    }
    private var sideQuestionsBySession: [SideQuestionSessionKey: SideQuestionSessionState] = [:]
    private struct LocalWorkIdentity: Hashable {
        let durableID: String?
        let liveID: String?

        init(durableID: String?, liveID: String?) {
            self.durableID = durableID
            self.liveID = liveID
        }

        init(_ entry: SidebarEntry) {
            self.init(durableID: entry.durableSessionId, liveID: entry.activeSessionId)
        }

        var isUnknown: Bool { durableID == nil && liveID == nil }

        func mayAffect(durableID: String, liveID: String) -> Bool {
            isUnknown || matches(durableID: durableID, liveID: liveID)
        }

        func matches(durableID: String, liveID: String) -> Bool {
            self.durableID == durableID || self.liveID == liveID
        }
    }
    private struct ObservedWorker: Hashable {
        let identity: LocalWorkIdentity
        let instanceID: String?
        let observedAt: ContinuousClock.Instant

        init(_ identity: LocalWorkIdentity, instanceID: String?, observedAt: ContinuousClock.Instant = .now) {
            self.identity = identity
            self.instanceID = instanceID
            self.observedAt = observedAt
        }

        func matches(durableID: String, liveID: String) -> Bool {
            identity.matches(durableID: durableID, liveID: liveID)
        }
    }
    private var sideQuestionRunTargets: [String: String] = [:]
    private var localSideQuestionWork: [String: ObservedWorker] = [:]
    // This local command may still reach a successor after the predecessor dies.
    private var sideQuestionStartsInFlight: [String: LocalWorkIdentity] = [:]
    private var localSideQuestionStreams: [String: LocalWorkIdentity] = [:]
    private var settledLocalSideQuestionStreams: Set<String> = []
    private struct AttachedSideQuestionKey: Hashable {
        let identity: LocalWorkIdentity
        let runID: String
    }
    private struct AttachedSideQuestionObservation {
        let worker: ObservedWorker
        let generation: UInt64
        var identity: LocalWorkIdentity { worker.identity }

        func matches(durableID: String, liveID: String) -> Bool {
            worker.matches(durableID: durableID, liveID: liveID)
        }
    }
    private var attachedSideQuestionRuns: [AttachedSideQuestionKey: AttachedSideQuestionObservation] = [:]

    private struct SideQuestionSessionKey: Hashable {
        let row: SidebarEntryID
        let sessionId: String

        init(row: SidebarEntryID, sessionId: String) {
            self.row = row
            self.sessionId = sessionId
        }

        init(_ entry: SidebarEntry) {
            row = entry.listID
            sessionId = entry.sessionId
        }
    }

    public var sideQuestions: SideQuestionSessionState {
        selectedEntry.map { sideQuestionsBySession[SideQuestionSessionKey($0), default: .init()] } ?? .init()
    }

    public var inspectorPlacement: InspectorPlacement {
        InspectorPlacement.placement(windowWidth: windowSize.width, windowHeight: windowSize.height)
    }

    public var sideQuestionLayoutMode: SideQuestionLayoutMode { state.sideQuestionLayoutMode }
    public var effectiveSideQuestionLayout: SideQuestionLayoutMode {
        sideQuestionLayoutMode.effectiveLayout(placement: inspectorPlacement)
    }

    /// Whether the inspector can show the `Subagents | BTW` tab bar in `placement`.
    public func showsInspectorTabs(for placement: InspectorPlacement) -> Bool {
        sideQuestionLayoutMode.effectiveLayout(placement: placement) == .panel
            && selectedEntry != nil
            && !isViewingSubagentChild
    }

    /// Whether the inspector can show the `Subagents | BTW` tab bar at the current window size.
    public var showsInspectorTabs: Bool {
        showsInspectorTabs(for: inspectorPlacement)
    }

    /// Whether the inspector is currently displaying the `BTW` tab body.
    public var isShowingBTWInspectorTab: Bool {
        isSubagentPanelVisible && showsInspectorTabs && rightInspectorTab == .btw
    }

    public var isInlineSideQuestionComposerActive: Bool {
        isSideQuestionModeActive && effectiveSideQuestionLayout == .inline
    }

    public var isRecordingSideQuestion: Bool {
        if case .recording = voiceInputState {
            return isSideQuestionModeActive
        }
        return false
    }

    // MARK: - Voice input state (issues #115, #127)

    /// The voice input's state machine (issues #115, #127): idle →
    /// recording for one row → idle. The recording's target row is captured
    /// at start, so the clip and its transcript go to the row the mic was
    /// pressed on even if the user switches rows while speaking.
    public private(set) var voiceInputState: VoiceInputState = .idle
    /// When true, main-conversation voice recordings transcribe into unsent
    /// clips held for an explicit batch Send; when false (default), each
    /// single clip transcribes and auto-sends as before.
    public private(set) var isMultiClipVoiceMode: Bool = false
    /// Error of the last voice input or its local persistence; shown inline
    /// under the composer with a dismiss button (issue #115).
    public private(set) var voiceInputError: String?
    /// Recording engine behind the mic button (issue #115); injected so
    /// tests can substitute a fake.
    public let voiceRecorder: any VoiceRecording
    /// Transcription client (issue #115); injected so tests can substitute
    /// a fake.
    public let voiceTranscriber: any VoiceTranscribing
    /// Voice clip persistence (issue #127); defaults to the directory
    /// holding `state.json` so clips live next to the app state, or the
    /// state's configured `voiceClipsDirectory`/`voiceClipsMaxCount`
    /// (issue #169). Injected so tests use a temp directory.
    public let voiceClipStore: VoiceClipStore
    /// Voice clips recorded for each sidebar row key (issue #127): merged
    /// chronologically into `conversationItems` for the selected row and
    /// reloaded from the store whenever the selection changes, so clips
    /// stay playable across row switches and app restarts.
    public private(set) var voiceClipsByKey: [String: [VoiceClipItem]] = [:]
    /// Monotonic revision of `voiceClipsByKey` (issue #127), bumped on every
    /// clip change; `conversationItemsRevision` combines it with the
    /// conversation model's own revision so views observe both through one
    /// integer.
    public private(set) var voiceClipsRevision: UInt64 = 0
    /// Background transcription tasks of saved voice clips (issue #127),
    /// one per clip. `awaitPendingVoiceTranscriptions()` awaits them, so
    /// tests verify the post-transcription state deterministically without
    /// sleeping.
    public private(set) var voiceTranscriptionTasks: [Task<Void, Never>] = []

    // MARK: - Status-line action state (issue #38)

    /// Models the selected entry can switch to (`get_available_models`).
    public private(set) var availableModels: [AvailableModel] = []
    public private(set) var isFetchingModels: Bool = false
    /// Error of the last `get_available_models` fetch; shown inline.
    public private(set) var modelsError: String?
    /// A model switch awaiting the context-window warning's confirmation
    /// (issue #89); `nil` when none.
    public private(set) var pendingModelSwitch: PendingModelSwitch?
    /// Error of the last `set_model` / `set_thinking_level`; shown inline.
    public private(set) var statusActionError: String?
    /// Thinking levels reported for the selected model; empty when unknown.
    public var availableThinkingLevels: [String] { reportedThinkingLevels ?? [] }
    private var reportedThinkingLevels: [String]?
    /// Heartbeat jobs of the selected entry (`cron_list`, active only): the
    /// ⏱ popover's list and, since issue #111, the status bar's ⏱ item.
    /// Fetched proactively on select/attach and on every
    /// `heartbeats_changed` broadcast of an online entry.
    public private(set) var heartbeatJobs: [HeartbeatJob] = []
    public private(set) var isFetchingHeartbeats: Bool = false
    public private(set) var heartbeatError: String?
    /// True while the ⏱ popover is shown: opening it refetches the list and a
    /// `heartbeats_changed` broadcast refetches it again (issue #38).
    public private(set) var isHeartbeatPopoverOpen: Bool = false
    /// Context size vs window of the selected entry (`get_session_stats`,
    /// issue #42); `nil` hides the status line's context item (older daemons,
    /// offline entries, or a failed query).
    public private(set) var contextStats: ContextStats?
    /// Skill slash commands of the selected entry (`get_commands`, issue
    /// #94) — the slash popover's level-1 rows beyond the builtin commands.
    /// Empty while offline or when the daemon reports none (graceful
    /// fallback: skills are decoration, never a hard dependency).
    public private(set) var skillCommands: [SkillCommand] = []

    // MARK: - Subagent tree panel state (issue #50)

    /// Whether the subagent tree panel is shown. Per window (this view model
    /// is per window): it survives sidebar switches and app restarts do not
    /// persist it (issue #50). Starts open on every launch (issue #274);
    /// closing hides it for the current window only.
    public private(set) var isSubagentPanelVisible: Bool = true
    /// The subagent panel's width in points (issue #64): the user's chosen
    /// width, clamped into `SubagentPanelWidth`'s range; the default while
    /// the user never dragged the handle. Persisted in
    /// `state.subagentPanelWidth`, unlike visibility (per-window).
    public private(set) var subagentPanelWidth: Double
    /// The tree node selected in the panel; `nil` means the root (issue #50).
    /// Reset to the root whenever the sidebar selection changes roots.
    public private(set) var selectedSubagentNodeID: String?

    // MARK: - Subagent child view state (issue #51)

    /// The viewed child's live transcript (issue #51): a second conversation
    /// model, separate from the root's, loaded only while a loaded child is
    /// viewed.
    public private(set) var childConversation = ConversationModel()
    /// Connection state of the viewed child's attachment (issue #51).
    public private(set) var childConnectionState: ConversationConnectionState = .none
    /// Context size vs window of the viewed child (`get_session_stats`,
    /// issue #51); `nil` hides the child's ctx readout.
    public private(set) var childContextStats: ContextStats?
    /// The viewed child's active heartbeat jobs (`cron_list` for its session
    /// id, issue #421); empty hides the child status row's ⏱ item.
    public private(set) var childHeartbeatJobs: [HeartbeatJob] = []
    /// Notice shown in the pane a missing child fell back to (issue #51).
    /// Dismissed explicitly or cleared when the user leaves that pane.
    public private(set) var childViewNotice: String?
    /// Keys a captured final-answer preview by the verified parent's
    /// durable session id and the child id within that parent (issue #323):
    /// `rlmChildId` is unique per parent only, never daemon-wide, so the
    /// parent must be part of the key.
    private struct ChildAnswerPreviewKey: Hashable {
        let parentID: String
        let rlmChildId: String
    }

    /// Final-answer previews of finished children (issue #51): captured
    /// from the attached root's child-terminal notices keyed by the root's
    /// durable session id, and from a viewed child's transcript keyed by
    /// the child's parent durable session id (issue #323).
    private var childAnswerPreviews: [ChildAnswerPreviewKey: String] = [:]

    // MARK: - New-session sheet state (issue #27)

    /// True while a `create` command is in flight; Create is disabled and a
    /// second submit is ignored, so a double-click never creates two sessions.
    public private(set) var isCreatingSession: Bool = false
    /// Error of the last failed create attempt; shown inline in the sheet,
    /// which stays open so the user can retry (requirements/system/session-lifecycle.md).
    public private(set) var createSessionError: String?
    /// Incremented after a successful create so the input bar focuses itself
    /// for the new session's first message (requirements/system/session-lifecycle.md).
    public private(set) var inputFocusRequestID: UInt64 = 0
    // The composer editor can be removed and recreated during voice recording.
    @ObservationIgnored private var lastConsumedInputFocusRequestID: UInt64 = 0

    public var pendingInputFocusRequestID: UInt64? {
        let id = inputFocusRequestID
        guard id > 0, id != lastConsumedInputFocusRequestID else { return nil }
        return id
    }

    // MARK: - Retire / Archive state (issue #99)

    /// The bot awaiting the Retire confirmation dialog; `nil` when none.
    public private(set) var pendingRetireBot: SidebarEntry?
    /// Durable bot sessions with a claimed retirement, through the final roster refresh.
    private(set) var retiringBotSessionIDs: Set<String> = []
    /// Durable sessions being archived, even if a roster refresh moves them to a bot tab.
    private var archivingSessionIDs: Set<String> = []
    /// Live workers targeted by Archive, including rows without a durable ID yet.
    private var archivingLiveIDs: Set<String> = []
    /// Retired `fleet.json` entries of the last roster snapshot, in file
    /// order (the Retired footer, issue #99).
    public private(set) var retiredBots: [FleetEntry] = []
    /// The archived session of the 5-second Undo banner; `nil` when none.
    public private(set) var undoBanner: ArchivedUndoBanner?
    private enum LifecycleNotice {
        case error(String)
        case unverifiedRetireStop(sessionId: String, botName: String)

        var text: String {
            switch self {
            case let .error(text): text
            case let .unverifiedRetireStop(_, botName):
                "\(botName) was retired, but its worker stop could not be verified."
            }
        }
    }

    private var lifecycleNotice: LifecycleNotice?
    /// A dismissible lifecycle warning or error shown in the sidebar.
    public var lifecycleError: String? { lifecycleNotice?.text }

    // MARK: - Dependencies & internals

    private let store: StateStore
    private let rosterService: RosterService
    private let attacher: any SessionAttacher
    private let transcriptCache: TranscriptCache?
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let sender: any SessionSender
    private let creator: any SessionCreator
    private let statusController: (any SessionStatusController)?
    /// Writes `fleet.json` for Retire / Reinstate (issue #99); `nil` in old
    /// test rigs that never exercise the actions.
    private let fleetStore: FleetStore?
    /// Sends the daemon `kill` for Retire / Archive (issue #99); `nil` in
    /// test rigs using a recording fake instead.
    private let killer: (any SessionKiller)?
    /// How long the archive Undo banner stays (issue #99).
    private let undoBannerDuration: TimeInterval
    /// Wake state and logic shared by the dwell wake, Retry and send-on-offline
    /// (issues #82, #83): waking rows, wake errors, the selection dwell and
    /// the post-wake overlay.
    private let wakeCoordinator: WakeCoordinator
    @ObservationIgnored private var activeWakeTasks: [
        SidebarEntryID: (token: UUID, sessionId: String, task: Task<Void, Never>)
    ] = [:]
    private var standaloneWakeTargets: [UUID: LocalWorkIdentity] = [:]
    private let now: @Sendable () -> Date
    private let turnLatencyTracer: TurnLatencyTracer?
    @ObservationIgnored let rpcMetrics: DaemonRPCMetrics?
    @ObservationIgnored var conversationTimingClock = ConversationTimingClock()
    @ObservationIgnored private var firstRosterStarted: ContinuousClock.Instant?
    @ObservationIgnored private var hasRecordedFirstRoster = false
    @ObservationIgnored private var hasTimedSelection = false
    @ObservationIgnored private var timedSelectionIdentity: TimedSelectionIdentity?
    @ObservationIgnored private var selectionTiming: SelectionTiming?
    @ObservationIgnored private var attemptTiming: AttachTrace?
    @ObservationIgnored private var wakeTiming: AttachTrace?
    @ObservationIgnored private var observedSpinner: AttachTrace?
    private var timingPresentationRevision: UInt64 = 0

    private enum TimedSelectionIdentity: Equatable {
        case durable(String)
        case live(String)
        case row(SidebarEntryID, String)

        init(_ entry: SidebarEntry) {
            if let durable = entry.durableSessionId { self = .durable(durable) }
            else if let live = entry.activeSessionId { self = .live(live) }
            else { self = .row(entry.listID, entry.sessionId) }
        }
    }
    @ObservationIgnored private var waitingTurnTraces: [WaitingTurnTrace] = []
    @ObservationIgnored private var activeTurnTrace: ActiveTurnTrace?
    @ObservationIgnored private var finishedTracedTurnInAgentRun = false

    private struct WaitingTurnTrace {
        let turn: TurnLatencyTracer.Turn
        let sentText: String
        // Busy sends cannot use the previous run's end alone as evidence of
        // delivery. A steer may still join that run if we observe its opening.
        var awaitingPreviousAgentEnd: Bool
        var openedAfterTracedCompletion = false
        var completedUnmatchedTurnAfterTracedCompletion = false
        var openingEvent: (kind: TurnLatencyTracer.EventKind, receipt: ContinuousClock.Instant, speculative: Bool)?
    }

    private struct ActiveTurnTrace {
        let turn: TurnLatencyTracer.Turn
        let projectionBoundary: Int
    }

    private let foregroundInterval: TimeInterval
    private let backgroundInterval: TimeInterval
    private let reconnectDelay: TimeInterval
    @ObservationIgnored private var rootReplacementPacing = ReplacementAttachPacing()
    @ObservationIgnored private var childReplacementPacing = ReplacementAttachPacing()
    private let activityFlag = ActiveFlag(isActive: true)
    /// Consecutive failed reconnect attempts of the root attachment (backoff).
    private var reconnectAttempts: Int = 0
    /// Consecutive failed reconnect attempts of the child attachment (backoff).
    private var childReconnectAttempts: Int = 0
    @ObservationIgnored private var reconnectScheduledGeneration: UInt64?
    @ObservationIgnored private var childReconnectScheduledGeneration: UInt64?
    /// Consecutive failed first attaches of the viewed child (error-state
    /// backoff, mirroring the root's #331 rule): roster ticks retry no
    /// earlier than `ReconnectBackoff` allows, while a manual Retry,
    /// another node, or a new live id attaches at once.
    private var childAttachRetryAttempts: Int = 0
    private var childAttachRetryFailedAt: Date?
    /// Consecutive failed first attaches of the root (error-state backoff,
    /// #331): roster ticks retry no earlier than `ReconnectBackoff` allows,
    /// while a manual Retry, another row, or a new live id attaches at once.
    private var attachRetryAttempts: Int = 0
    private var attachRetryFailedAt: Date?
    /// The last (at most 4) cursor generations committed for the current
    /// root live id, most recent last (#331). Frames of an earlier entry are
    /// ignored outright; a generation outside the ring is a worker
    /// replacement.
    @ObservationIgnored private var rootGenerationRing: [String] = []
    /// The live id the generation ring belongs to: a new live id for the
    /// same row starts an empty ring (its daemon's generations are
    /// unrelated to the previous worker's).
    @ObservationIgnored private var rootGenerationRingLiveID: String?
    /// The attach generation a worker-replacement reconnect was scheduled
    /// for (#331): redelivered unknown-generation frames during the detach
    /// window must not restart the pending replacement.
    @ObservationIgnored private var workerReplacementScheduledGeneration: UInt64?

    private var refresher: RosterRefresher?
    /// Debounced streaming-render flush (issue #71): one scheduled task while
    /// a throttled streaming delta waits to be re-projected.
    private var streamingRenderFlushTask: Task<Void, Never>?

    /// Every root's subagent tree of the last roster snapshot (issue #50).
    private var subagentForest: SubagentForest = .empty
    /// Durable session id by roster row key (issue #323): a row's key is its
    /// live activeSessionId while the worker is loaded and its durable
    /// sessionId once unloaded, so the answer-preview cache keys parents by
    /// the stable durable id; identity when the row reports no durable id.
    private var durableSessionIDByRowID: [String: String] = [:]
    /// Roster rows of archived sessions (issue #99): the active Sessions
    /// list hides them, the Archived footer lists them. Keyed by session key;
    /// rows the daemon stops reporting keep their last known shape.
    private var archivedEntries: [String: SidebarEntry] = [:]
    /// The auto-dismiss task of the archive Undo banner (issue #99).
    private var undoBannerTask: Task<Void, Never>?
    /// Sidebar keys whose root has a failed descendant the user has not
    /// seen yet (the red dot, issue #50).
    private var subagentFailureKeys: Set<String> = []
    private let fixedBotNames: [String]
    private var staffRoster: StaffRoster?
    private var entriesByList: [SidebarListKind: [String: SidebarEntry]] = [:]
    private var sectionsByList: [SidebarListKind: SidebarSections] = [:]
    private var selectedKeys: [SidebarListKind: String] = [:]
    private var unreadByList: [SidebarListKind: Set<String>] = [:]
    private var baselineActivityAt: [SidebarEntryID: Date] = [:]
    private var previousWorking: [SidebarEntryID: Bool] = [:]

    private struct AttachTarget: Equatable {
        let list: SidebarListKind
        let key: String
        let sessionId: String
        let activeSessionId: String

        let durableSessionId: String?
    }

    private var currentTarget: AttachTarget?

    /// One attach attempt (#331): the target plus the row's raw durable
    /// session id captured before the request, and what started it. The
    /// durable id feeds the full-snapshot proof and the commit staleness
    /// check; it is never taken from a response and is not part of
    /// `AttachTarget` equality.
    private struct AttachRequest {
        let target: AttachTarget
        let durableSessionId: String?
        let trigger: AttachTrigger
    }
    /// The row the current voice recording belongs to (issue #115); the
    /// observable state only carries its key for the UI.
    private var voiceTarget: SidebarEntry?
    private var voiceStartedFromSavedCopy = false
    /// The temporary WAV of the current voice recording (issue #115),
    /// deleted on every exit path (sent, cancelled, failed).
    private var voiceAudioURL: URL?
    private struct VoiceClipSelection: Equatable {
        let row: SidebarEntryID
        let sessionId: String
    }

    private var loadedVoiceClipSelection: VoiceClipSelection?
    private struct VoiceTranscriptionAttempt {
        var target: SidebarEntry
        var clip: VoiceClipItem
        let guarded: GuardedAction?
    }

    // Even a legacy clip's active retry belongs to the session that started it.
    private var transcribingVoiceClips: [String: VoiceTranscriptionAttempt] = [:]
    private var transcribingSideQuestions: [LocalWorkIdentity: Int] = [:]
    /// In-flight multi-clip batch sends keyed by the routing session ID.
    private struct VoiceBatchSend {
        let clipIDs: Set<String>
        var identity: LocalWorkIdentity
    }
    private var inFlightVoiceBatchSends: [String: VoiceBatchSend] = [:]
    // Accepted clip IDs whose sent state has not been committed to disk yet.
    private var unpersistedAcceptedVoiceClipIDs: Set<String> = []
    // Local transcript write failures that may not be recorded in the index.
    private var unsavedVoiceTranscriptIDs: Set<String> = []
    private var loadedTarget: SidebarEntryID?
    private var loadedSessionId: String?
    private var loadedDurableSessionId: String?
    private var attachGeneration: UInt64 = 0
    private(set) var attachTask: Task<Void, Never>?
    @ObservationIgnored private var switchingModels: Set<String> = []
    private struct ModelSwitchEvidence {
        let revision = UUID()
        var awaitingRosterConfirmation: ModelIdentity?
    }
    @ObservationIgnored private var modelSwitchEvidence: [String: ModelSwitchEvidence] = [:]
    private struct RootAttachment {
        let generation: UInt64
        let handle: any AttachedSessionHandle
        let coalescer: DaemonFrameCoalescer
        var sideQuestionRoute: LocalWorkIdentity?
    }
    private struct RetainedSideQuestionAttachment {
        let attachment: RootAttachment
        let route: LocalWorkIdentity
        var attachedKeys: Set<AttachedSideQuestionKey>
        let localIDs: Set<String>
        let eventGenerations: [String]
    }
    private var rootAttachment: RootAttachment?
    // The current generation may still report work after losing its handle or
    // settlement authority. Keep its observation identity until it is superseded.
    @ObservationIgnored private var rootSideQuestionObservationRoute: LocalWorkIdentity?
    @ObservationIgnored private var retainedSideQuestionAttachments: [UInt64: RetainedSideQuestionAttachment] = [:]
    private var activeHandle: (any AttachedSessionHandle)? { rootAttachment?.handle }
    var rootFrameCoalescer: DaemonFrameCoalescer? { rootAttachment?.coalescer }
    @ObservationIgnored private var continueEpisode: ContinueEpisode?
    @ObservationIgnored private var continueAttachedAt: ContinuousClock.Instant?
    private var continueConflictAt: ContinuousClock.Instant?
    private var continueOfferID = UUID()
    @ObservationIgnored private var continueRosterReceivedThrough: UInt64 = 0
    @ObservationIgnored private var continueRosterReceivedOutOfOrder: Set<UInt64> = []
    private var continueFailure: ContinueFailure?
    private var continueOperation: ContinueOperation?
    private var continueListSample: ContinueListSample?
    private var continuePendingPrompts: [UUID: ContinuePendingPrompt] = [:]
    @ObservationIgnored private var consumedContinueEchoes: [String: Set<PendingEchoWitness>] = [:]
    @ObservationIgnored private var continueUnknownIdleCheckpoint: (failureID: UUID, receivedAt: ContinuousClock.Instant)?

    private struct ContinuePendingPrompt {
        let identity: LocalWorkIdentity
        let workerID: String?
        let wireText: String
        let dispatchedAt: Date
        let dispatchUptime: ContinuousClock.Instant
        var deliveryUnknownAt: ContinuousClock.Instant? = nil
    }
    private var isStarted: Bool = false

    public init(
        store: StateStore,
        rosterService: RosterService,
        attacher: any SessionAttacher,
        sender: any SessionSender = DaemonSessionSender(),
        voiceRecorder: any VoiceRecording = AVFoundationVoiceRecorder(),
        voiceTranscriber: any VoiceTranscribing = OpenAIVoiceTranscriber(),
        voiceClipStore: VoiceClipStore? = nil,
        onCorruptIndex: @escaping @Sendable (VoiceClipStore.CorruptIndexRecovery) -> Void = { _ in },
        creator: any SessionCreator = DaemonSessionCreator(),
        statusController: (any SessionStatusController)? = nil,
        fleetStore: FleetStore? = nil,
        killer: (any SessionKiller)? = DaemonSessionKiller(),
        undoBannerDuration: TimeInterval = 5,
        sessionPath: @escaping @Sendable (String) -> String = {
            AgentPaths.transcriptURL(sessionId: $0).path
        },
        isDemoMode: Bool = false,
        foregroundInterval: TimeInterval = RosterRefresher.foregroundInterval,
        backgroundInterval: TimeInterval = RosterRefresher.backgroundInterval,
        reconnectDelay: TimeInterval = 1.0,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        },
        turnLatencyTracer: TurnLatencyTracer? = nil,
        rpcMetrics: DaemonRPCMetrics? = nil,
        fixedBotNames: [String] = [],
        transcriptCache: TranscriptCache? = nil
    ) {
        self.fixedBotNames = fixedBotNames
        self.store = store
        self.rosterService = rosterService
        self.attacher = attacher
        self.transcriptCache = isDemoMode ? nil : transcriptCache
        self.sender = sender
        self.turnLatencyTracer = turnLatencyTracer
        self.rpcMetrics = isDemoMode ? nil : rpcMetrics
        self.voiceRecorder = voiceRecorder
        self.voiceTranscriber = voiceTranscriber
        // The clip store follows the loaded state's voice clip settings
        // (issue #169) unless the caller injected one: the configured
        // directory (tilde-expanded, defaulting to the directory holding
        // `state.json`, issue #127) and the configured retention cap.
        let loaded = store.load()
        // An injected store keeps its own corrupt-index callback (issue
        // #340); the internally built one reports through this view model's
        // `onCorruptIndex` so the app can present the recovery alert.
        self.voiceClipStore = voiceClipStore
            ?? VoiceClipStore(
                clipsDirectory: VoiceClipStore.resolveClipsDirectory(
                    configuredPath: loaded.voiceClipsDirectory,
                    fallbackBaseDirectory: store.url.deletingLastPathComponent()
                ),
                maxClips: loaded.voiceClipsMaxCount ?? VoiceClipStore.defaultMaxClips,
                onCorruptIndex: onCorruptIndex
            )
        self.creator = creator
        self.statusController = statusController
        self.fleetStore = fleetStore
        self.killer = killer
        self.undoBannerDuration = undoBannerDuration
        self.wakeCoordinator = WakeCoordinator(
            openSavedSession: { try await sender.openSavedSession(sessionPath: $0) },
            sessionPath: sessionPath,
            now: now,
            sleep: sleep
        )
        self.isDemoMode = isDemoMode
        self.foregroundInterval = foregroundInterval
        self.backgroundInterval = backgroundInterval
        self.reconnectDelay = reconnectDelay
        self.sleep = sleep
        self.now = now
        self.state = loaded
        self.visibleList = loaded.sidebarList
        self.subagentPanelWidth = SubagentPanelWidth.effective(loaded.subagentPanelWidth)
        // The coordinator owns the dwell timer (#83); when it elapses, the
        // row is woken at once through the same single wake path a send-wake
        // and Retry use.
        wakeCoordinator.onDwellElapsed = { [weak self] entry in
            await self?.wake(list: entry.kind, key: entry.key)
        }
        if timingMetrics != nil {
            firstRosterStarted = conversationTimingClock.now()
            wakeCoordinator.observeDwell = { [weak self] event in
                guard let timing = self?.selectionTiming else { return }
                switch event {
                case .started: timing.begin(.dwell)
                case .elapsed: timing.end(.dwell)
                case .cancelled: timing.end(.dwell, outcome: .cancelled)
                }
            }
        }
    }

    /// Production factory wiring `FleetFile`, `DaemonSessionLister`, `DaemonSessionAttacher`,
    /// `DaemonSessionSender`, transcript-mtime fallback for offline bots, and `StateStore`.
    public static func makeProduction(
        agentDirectory: URL = AgentPaths.agentDirectory(),
        stateStore: StateStore = StateStore(),
        cliPath: String = DaemonDiscovery.cliPath,
        socketPath: String? = nil,
        isDemoMode: Bool = false,
        rpcMetrics: DaemonRPCMetrics? = nil,
        userDefaults: UserDefaults = .standard,
        onCorruptIndex: @escaping @Sendable (VoiceClipStore.CorruptIndexRecovery) -> Void = { _ in }
    ) -> FleetViewModel {
        let fleetFile = FleetFile(agentDirectory: agentDirectory)
        let resolvedRPCMetrics = isDemoMode
            ? nil
            : (rpcMetrics ?? DaemonRPCMetrics.makeFromUserDefaults(userDefaults))
        let lister = DaemonSessionLister(
            cliPath: cliPath,
            socketPath: socketPath,
            metrics: resolvedRPCMetrics
        )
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
        let attacher = DaemonSessionAttacher(
            cliPath: cliPath,
            socketPath: socketPath,
            metrics: resolvedRPCMetrics
        )
        let sender = DaemonSessionSender(
            cliPath: cliPath,
            socketPath: socketPath,
            metrics: resolvedRPCMetrics
        )
        let creator = DaemonSessionCreator(
            cliPath: cliPath,
            socketPath: socketPath,
            metrics: resolvedRPCMetrics
        )
        let statusController = DaemonStatusController(
            cliPath: cliPath,
            socketPath: socketPath,
            metrics: resolvedRPCMetrics
        )
        let killer = DaemonSessionKiller(
            cliPath: cliPath,
            socketPath: socketPath,
            metrics: resolvedRPCMetrics
        )
        let resolveSessionPath: @Sendable (String) -> String = { sessionId in
            AgentPaths.transcriptURL(sessionId: sessionId, agentDirectory: agentDirectory).path
        }
        let cacheEnabled = !isDemoMode && (userDefaults.object(forKey: transcriptCacheEnabledDefaultsKey) == nil
            || userDefaults.bool(forKey: transcriptCacheEnabledDefaultsKey))
        let viewModel = FleetViewModel(
            store: stateStore,
            rosterService: rosterService,
            attacher: attacher,
            sender: sender,
            onCorruptIndex: onCorruptIndex,
            creator: creator,
            statusController: statusController,
            fleetStore: FleetStore(url: fleetFile.url),
            killer: killer,
            sessionPath: resolveSessionPath,
            isDemoMode: isDemoMode,
            turnLatencyTracer: isDemoMode ? nil : TurnLatencyTracer(),
            rpcMetrics: resolvedRPCMetrics,
            fixedBotNames: isDemoMode ? [] : loadFixedBotNames(from: userDefaults),
            transcriptCache: cacheEnabled ? TranscriptCache() : nil
        )
        if !isDemoMode, userDefaults.bool(forKey: rebirthRequestsEnabledDefaultsKey) {
            viewModel.enableRebirth()
        }
        return viewModel
    }

    // MARK: - Computed helpers

    /// Staff rows of the visible list with their place in the reporting tree.
    public var staffRows: [StaffTreeRow] {
        sectionsByList[visibleList]?.staff ?? []
    }

    /// Fixed rows of the visible list (requirements/ui/sidebar.md).
    public var fixedEntries: [SidebarEntry] {
        sectionsByList[visibleList]?.fixed ?? []
    }

    /// Pinned rows of the visible list in top-to-bottom order (requirements/ui/sidebar.md).
    public var pinnedEntries: [SidebarEntry] {
        sectionsByList[visibleList]?.pinned ?? []
    }

    public var isPinnedOrderLocked: Bool { state.listState(visibleList).pinnedOrderLocked }

    /// Recent rows of the visible list (requirements/ui/sidebar.md).
    public var recentEntries: [SidebarEntry] {
        sectionsByList[visibleList]?.recent ?? []
    }

    public var sessionsInBotsEntries: [SidebarEntry] {
        visibleList == .bots ? projectedSessionsInBots : []
    }

    /// Long Running bots projected into the Bots tab, below Recent (requirements/ui/sidebar.md).
    public var longRunningInBotsEntries: [SidebarEntry] {
        visibleList == .bots ? projectedLongRunningInBots : []
    }

    /// All visible sidebar rows in top-to-bottom order (requirements/ui/sidebar.md).
    public var visibleEntries: [SidebarEntry] {
        presentedEntries(in: visibleList)
    }

    private func presentedEntries(in list: SidebarListKind) -> [SidebarEntry] {
        let sections = sectionsByList[list] ?? .empty
        guard list == .bots else { return sections.presentedEntries() }
        return sections.presentedEntries(
            projected: projectedSessionsInBots,
            trailing: projectedLongRunningInBots
        )
    }

    private var projectedSessionsInBots: [SidebarEntry] {
        state.botsSessions.compactMap { key in
            guard let entry = presentedEntry(forKey: key, in: .bots), entry.kind == .sessions else { return nil }
            return entry
        }.sorted(by: hasNewerActivity)
    }

    /// Every active Long Running bot, projected into Bots below Recent (requirements/ui/sidebar.md).
    /// Built through the resolver so a key that also exists as a native Bots row or an opted-in
    /// session never presents twice; the canonical `.longRunning` identity is kept.
    private var projectedLongRunningInBots: [SidebarEntry] {
        (entriesByList[.longRunning] ?? [:]).keys.compactMap { key in
            guard let entry = presentedEntry(forKey: key, in: .bots), entry.kind == .longRunning else { return nil }
            return entry
        }.sorted(by: hasNewerActivity)
    }

    /// Resolves presentation keys without changing a row's canonical identity.
    private func presentedEntry(forKey key: String, in list: SidebarListKind) -> SidebarEntry? {
        if let entry = entriesByList[list]?[key] { return entry }
        guard list == .bots else { return nil }
        if let session = entriesByList[.sessions]?[key],
           let id = session.durableSessionId, state.botsSessions.contains(id) {
            return session
        }
        return entriesByList[.longRunning]?[key]
    }

    private func selectedEntry(in list: SidebarListKind) -> SidebarEntry? {
        selectedKeys[list].flatMap { presentedEntry(forKey: $0, in: list) }
    }

    /// All active bot rows across the bot tabs (`B`, `L`, `C`) in sidebar order,
    /// independent of which list is visible. Does not include projected Sessions.
    public var activeBots: [SidebarEntry] {
        SidebarListKind.botLists.flatMap { sectionsByList[$0]?.presentedEntries() ?? [] }
    }

    public var botLinkRoster: BotLinkRoster {
        BotLinkRoster(names: activeBots.filter { $0.kind.isBotList }.map(\.key))
    }

    /// Visible rows in sidebar order. A projected row (an opted-in session, or a
    /// Long Running bot) is included only in its first tab (Bots).
    public var allSearchableEntries: [SidebarEntry] {
        var seen: Set<SidebarEntryID> = []
        return SidebarListKind.allCases.flatMap { presentedEntries(in: $0) }
            .filter { seen.insert($0.listID).inserted }
    }

    /// The presentation used both by the quick-search badge and by activation.
    public func quickSearchTab(for entry: SidebarEntry) -> SidebarListKind {
        presentedEntry(forKey: entry.key, in: .bots)?.listID == entry.listID ? .bots : entry.kind
    }

    @discardableResult
    public func selectSearchResult(_ entry: SidebarEntry, in tab: SidebarListKind) -> Bool {
        guard presentedEntry(forKey: entry.key, in: tab)?.listID == entry.listID else { return false }
        return select(key: entry.key, in: tab)
    }

    @discardableResult
    public func openBotLink(named name: String) -> Bool {
        guard let list = SidebarListKind.botLists.first(where: { presentedEntry(forKey: name, in: $0)?.kind == $0 }) else {
            botLinkNotice = "\(name) is not in the sidebar."
            return false
        }
        clearBotLinkNotice()
        return select(key: name, in: list)
    }

    public func clearBotLinkNotice() {
        botLinkNotice = nil
    }

    /// Number of visible (non-retired / non-archived) rows in `list`.
    public func entryCount(for list: SidebarListKind) -> Int {
        presentedEntries(in: list).count
    }

    /// Per-tab yellow (attention / idle unread), green (running / working), and total
    /// row counts for `list`, independent of which list is currently selected.
    /// Uses the same precedence as `rowStatusTint(for:)` (working overrides unread).
    public func tabCounts(for list: SidebarListKind) -> SidebarTabCounts {
        tabTally(for: list, countOnline: false).switcher
    }

    private func tabTally(for list: SidebarListKind, countOnline: Bool) -> (switcher: SidebarTabCounts, online: Int) {
        let entries = presentedEntries(in: list)
        var attention = 0
        var running = 0
        var online = 0
        for entry in entries {
            if countOnline && entry.isOnline { online += 1 }
            switch rowStatusTint(for: entry) {
            case .running:
                running += 1
            case .needsAttention:
                attention += 1
            case .idle:
                break
            }
        }
        return (SidebarTabCounts(attention: attention, running: running, total: entries.count), online)
    }

    /// The visible list's selected row key (requirements/ui/sidebar.md).
    public var selectedKey: String? {
        selectedKeys[visibleList]
    }

    /// The visible list's selected row (requirements/ui/sidebar.md).
    public var selectedEntry: SidebarEntry? {
        selectedEntry(in: visibleList)
    }

    /// Resolve relative image paths against the conversation actually on screen.
    public var transcriptWorkingDirectory: String? {
        if let child = viewedSubagentChild { return child.workingDirectory }
        return selectedEntry?.workingDirectory
    }

    /// The selected row's transcript merged with its voice clips (issue
    /// #127): the conversation model's own projection with the row's clips
    /// interleaved chronologically. Reads both observable sources, so clip
    /// and transcript changes both re-render the transcript view.
    ///
    /// The clips are held back while the selected row's initial transcript
    /// load has not resolved (issues #157, #173): between the selection
    /// change and the attach snapshot arriving, `conversation.items` is
    /// temporarily empty, and merging the synchronously disk-loaded clips
    /// would flash bare clip bubbles before the text transcript pops in.
    /// A selected offline row counts as unresolved too: it shows the
    /// dwell-wake countdown on an empty transcript until the wake attaches,
    /// and its saved clips must not pre-empt that screen with bare audio
    /// bubbles. Every other state is settled — an attached (even genuinely
    /// empty) transcript, a failed attach, or a reconnect that kept the
    /// loaded items — and clips merge chronologically in all of them.
    public var conversationItems: [ConversationItem] {
        let base = conversation.items
        guard let key = selectedKey else { return base }
        guard let clips = voiceClipsByKey[key], !clips.isEmpty else { return base }
        guard !isAwaitingInitialTranscriptLoad else { return base }
        return VoiceClipMerge.items(clips: clips, into: base)
    }

    /// True while the selected row's first transcript load has not resolved
    /// (issues #157, #173): an initial attach is running against a
    /// conversation that was reset for the newly selected row, so
    /// `conversation.items` is empty only because the snapshot has not
    /// arrived yet. A selected offline row is awaiting as well: it dwells
    /// on the wake countdown until the wake attaches, and its saved
    /// clips stay behind the gate until then. A `.reconnecting` attach and
    /// a forced re-attach of the same session keep the already loaded
    /// items, so they never count as awaiting.
    private var isAwaitingInitialTranscriptLoad: Bool {
        (connectionState == .attaching || connectionState == .offline)
            && conversation.items.isEmpty
    }

    /// Revision of `conversationItems` (issue #127): the conversation
    /// model's revision plus the voice clip revision, so a view observing
    /// one integer sees both transcript and clip changes. When the initial
    /// transcript lands (issue #157) the load re-projects the model in the
    /// same main-actor turn that ends the attach, so the revision bumps
    /// exactly when the voice-clip gate opens — the merged transcript and
    /// clips appear together in one frame.
    public var conversationItemsRevision: UInt64 {
        conversation.itemsRevision + voiceClipsRevision
    }

    /// Returns the visible row at the 0-based top-to-bottom sidebar index.
    public func entry(atSidebarIndex index: Int) -> SidebarEntry? {
        let entries = visibleEntries
        return entries.indices.contains(index) ? entries[index] : nil
    }

    /// Whether the selected row is actively working (prefers live attached
    /// conversation events over the 3 s roster poll when attached).
    public var isSelectedEntryWorking: Bool {
        guard let entry = selectedEntry else { return false }
        return isWorking(entry)
    }

    public func isWorking(_ entry: SidebarEntry) -> Bool {
        if entry.listID == selectedEntry?.listID,
            connectionState == .attached,
            currentTarget?.list == entry.kind, currentTarget?.key == entry.key
        {
            return conversation.isWorking
        }
        return entry.isWorking
    }

    /// Live work takes precedence over unread output in the sidebar (requirements/ui/sidebar/rows.md).
    public func rowStatusTint(for entry: SidebarEntry) -> SidebarRowStatusTint {
        if isWorking(entry) || (entry.isOnline && entry.status?.hasRunningSubagents == true) {
            return .running
        }
        // Root activity (including the attached conversation) does not cover child turns.
        let tree = subagentForest.tree(matching: SubagentForest.RootIdentity(entry: entry))
        if let tree, !tree.runningDescendants.isEmpty { return .running }
        return unreadByList[entry.kind]?.contains(entry.key) == true ? .needsAttention : .idle
    }

    /// Projected rows (opted-in sessions, Long Running bots) can be pinned only
    /// in their own tab; fixed Bots rows cannot be pinned.
    public func canPin(_ entry: SidebarEntry) -> Bool {
        entry.kind == visibleList && !fixedEntries.contains { $0.listID == entry.listID }
    }

    public var canPinSelectedEntry: Bool { selectedEntry.map(canPin) ?? false }

    /// Whether `key` is pinned in the visible list (requirements/ui/sidebar.md).
    public func isPinned(_ key: String) -> Bool {
        guard let entry = presentedEntry(forKey: key, in: visibleList), canPin(entry) else { return false }
        return state.listState(visibleList).pinned.contains(key)
    }

    /// The Cmd+1…9 shortcut number for `entry`, in visible sidebar order.
    /// Returns `nil` if the row is hidden or beyond the first nine.
    public func shortcutNumber(for entry: SidebarEntry) -> Int? {
        guard let index = visibleEntries.firstIndex(where: { $0.listID == entry.listID }),
            index < 9
        else { return nil }
        return index + 1
    }

    /// Title of the Sidebar menu's "Go to Bot/Session N" item (issue #11):
    /// names the target row so the user can see what the shortcut selects.
    /// Without a row at that position (the item is disabled anyway) it stays
    /// positional.
    public func goToMenuTitle(position: Int) -> String {
        guard let entry = entry(atSidebarIndex: position - 1) else {
            return "Go to \(visibleList.rowNoun) \(position)"
        }
        return "Go to \(entry.kind.rowNoun) \(position) — \(entry.displayName)"
    }

    /// Whether the visible list's selected row is pinned (requirements/ui/sidebar.md).
    public var isSelectedEntryPinned: Bool {
        guard let entry = selectedEntry else { return false }
        return isPinned(entry.key)
    }

    /// Whether the visible-list row `key` has unread output (requirements/system/roster.md).
    public func isUnread(_ key: String) -> Bool {
        let id = presentedEntry(forKey: key, in: visibleList)?.listID
        return id.map { unreadByList[$0.list]?.contains($0.key) == true } ?? false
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
        if timingMetrics != nil, firstRosterStarted == nil, !hasRecordedFirstRoster {
            firstRosterStarted = conversationTimingClock.now()
        }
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
        rpcMetrics?.startExporting()
    }

    /// Stop periodic refreshes and detach from any attached session cleanly.
    public func stop() {
        refuseGuarded(.quit) { _ in true }
        isStarted = false
        refresher?.stop()
        refresher = nil
        stopConversationTiming()
        teardownChildAttachment(resetConversation: false)
        teardownAttachment(resetConversation: false)
        for generation in Array(retainedSideQuestionAttachments.keys) {
            closeRetainedSideQuestionAttachment(generation)
        }
        rpcMetrics?.stopExporting()
    }

    /// Quit path (#170): preserve the child's bounded detach wait and share
    /// the root's separate budget with held side-question listeners. A
    /// scheduled async detach may not run before `willTerminateNotification` returns.
    public func stopBlocking(
        detachTimeout: TimeInterval = 0.5,
        metricsFlushTimeout: TimeInterval = OTLPMetricsExporter.defaultQuitFlushTimeout
    ) {
        refuseGuarded(.quit) { _ in true }
        isStarted = false
        refresher?.stop()
        refresher = nil
        stopConversationTiming()
        teardownChildAttachment(resetConversation: false, detachTimeout: detachTimeout)
        let heldGenerations = Array(retainedSideQuestionAttachments.keys)
        let rootHandleCount = heldGenerations.count + (activeHandle == nil ? 0 : 1)
        let perRootTimeout = detachTimeout / Double(max(1, rootHandleCount))
        teardownAttachment(resetConversation: false, detachTimeout: perRootTimeout)
        for generation in heldGenerations {
            closeRetainedSideQuestionAttachment(generation, detachTimeout: perRootTimeout)
        }
        rpcMetrics?.flushAndStopBlocking(timeout: metricsFlushTimeout)
    }

    /// Trigger an immediate roster refresh outside the periodic timer.
    @discardableResult
    public func refreshNow() async -> RosterSnapshot {
        let snapshot = await rosterService.refresh()
        applyRosterSnapshot(snapshot)
        return snapshot
    }

    /// Update foreground/background status so the refresh cadence switches between 3 s and 15 s (requirements/system/roster.md).
    public func setAppActive(_ isActive: Bool) {
        let wasActive = activityFlag.set(isActive)
        if isActive && !wasActive && isStarted {
            Task { [weak self] in
                await self?.refreshNow()
            }
        }
    }

    // MARK: - User actions: lists and selection

    public var isSidebarVisible: Bool { state.sidebarVisible ?? true }

    public func setSidebarVisible(_ visible: Bool) {
        guard state.sidebarVisible != visible else { return }
        state.sidebarVisible = visible
        persistState()
    }

    public func toggleSidebar() {
        setSidebarVisible(!isSidebarVisible)
    }

    /// Switch the sidebar between Bots and Sessions (#24). Persists the choice,
    /// keeps each list's own selection, and re-points the conversation pane at
    /// the newly visible list's selection.
    public func setVisibleList(_ list: SidebarListKind) {
        guard list != visibleList else { return }
        visibleList = list
        if state.sidebarList != list {
            state.sidebarList = list
            persistState()
        }
        activateSelection(selectedEntry, changedTab: true)
    }

    /// Cmd+E / Ctrl+Tab: cycle the sidebar tabs `B → S → L → C → B` (requirements/ui/sidebar.md).
    public func toggleVisibleList() {
        setVisibleList(visibleList.next)
    }

    /// Cmd+Shift+E: cycle the sidebar tabs in reverse `B → C → L → S → B`
    /// (requirements/ui/sidebar.md).
    public func toggleVisibleListBackward() {
        setVisibleList(visibleList.previous)
    }

    /// Select a row in the visible list. Clears unread state without changing
    /// Recent order (requirements/ui/sidebar.md).
    public func select(_ key: String?) {
        let list = visibleList
        guard key != selectedKeys[list] else { return }
        if let key, presentedEntry(forKey: key, in: list) == nil { return }
        if let previous = selectedEntry {
            markEntrySeen(previous.listID)
        }
        selectedKeys[list] = key
        var listState = state.listState(list)
        if listState.selected != key {
            listState.selected = key
            state.updateList(list, with: listState)
            persistState()
        }
        activateSelection(selectedEntry)
    }

    /// Select the row at the 0-based visible sidebar index as if clicked.
    /// Out-of-range indices are a no-op (requirements/ui/sidebar.md).
    public func select(atSidebarIndex index: Int) {
        guard let entry = entry(atSidebarIndex: index) else { return }
        select(entry.key)
    }

    /// Select a row in a specific sidebar tab (`B`, `S`, `L`, or `C`),
    /// switching to that tab atomically when needed (`requirements/ui/sidebar/quick-search.md`).
    /// Uses the same persistence, unread-clearing, dwell-wake, and attachment
    /// path as clicking the row directly, without disturbing the target tab's
    /// previously selected row when switching tabs. Returns `false` if the row
    /// is no longer active in `list`.
    @discardableResult
    public func select(key: String, in list: SidebarListKind) -> Bool {
        guard let targetEntry = presentedEntry(forKey: key, in: list) else { return false }
        if list == visibleList {
            if selectedKeys[list] == key {
                if isViewingSubagentChild {
                    selectSubagentNode(nil)
                }
                return true
            }
            select(key)
            return true
        }

        if let previous = selectedEntry {
            markEntrySeen(previous.listID)
        }
        visibleList = list
        selectedKeys[list] = key
        var stateChanged = false
        if state.sidebarList != list {
            state.sidebarList = list
            stateChanged = true
        }
        var listState = state.listState(list)
        if listState.selected != key {
            listState.selected = key
            state.updateList(list, with: listState)
            stateChanged = true
        }
        if stateChanged {
            persistState()
        }
        if isViewingSubagentChild, statusActionStateKey == targetEntry.listID {
            selectSubagentNode(nil)
        }
        activateSelection(targetEntry, changedTab: true)
        return true
    }

    private func activateSelection(_ entry: SidebarEntry?, changedTab: Bool = false) {
        clearBotLinkNotice()
        // A tab change may keep the canonical row and attached worker.
        invalidateUndispatchedRebirths()
        if let entry { markEntrySeen(entry.listID) }
        // The new presentation gets a full dwell even if the canonical row is unchanged.
        if changedTab { wakeCoordinator.cancelDwell() }
        updateSelectionTiming(entry)
        wakeCoordinator.select(entry: entry)
        syncStatusActionState()
        syncVoiceClipsForSelection()
        syncAttachmentForSelection(forceReconnect: false, sidebarNavigation: true)
    }

    public func isShownInBots(_ entry: SidebarEntry) -> Bool {
        entry.kind == .sessions && entry.durableSessionId.map(state.botsSessions.contains) == true
    }

    /// Whether the row currently shows the passive `B` badge
    /// (requirements/ui/sidebar/rows.md): Sessions-tab rows only, for
    /// durable sessions also shown in the Bots list.
    public func showsBotsBadge(_ entry: SidebarEntry) -> Bool {
        visibleList == .sessions && isShownInBots(entry)
    }

    /// Changes only a durable session's presentation, never its roster kind or pin.
    public func setShownInBots(_ shown: Bool, for entry: SidebarEntry) {
        guard entry.kind == .sessions, let id = entry.durableSessionId,
              entriesByList[.sessions]?[entry.key]?.durableSessionId == id else { return }
        let previousSelection = selectedEntry?.listID
        if shown {
            guard state.botsSessions.insert(id).inserted else { return }
        } else {
            guard state.botsSessions.remove(id) != nil else { return }
        }
        _ = resolveSelection(.bots)
        persistState()
        syncRepairedSelection(previous: previousSelection)
    }

    private func syncRepairedSelection(previous: SidebarEntryID?) {
        guard selectedEntry?.listID != previous else { return }
        // Like a roster repair, fallback here is not an explicit offline selection.
        updateSelectionTiming(selectedEntry, passive: true)
        wakeCoordinator.rosterRefreshed(selectedEntry: selectedEntry)
        if let entry = selectedEntry { markEntrySeen(entry.listID) }
        syncStatusActionState()
        syncVoiceClipsForSelection()
        syncAttachmentForSelection(forceReconnect: false)
    }

    /// Pin a row of the visible list and persist its membership (requirements/ui/sidebar.md).
    public func pin(_ key: String) {
        guard let entry = presentedEntry(forKey: key, in: visibleList), canPin(entry) else { return }
        mutateVisibleListState { $0.pin(key) }
    }

    /// Unpin a row of the visible list (moves back to Recent by automatic order and persists; requirements/ui/sidebar.md).
    public func unpin(_ key: String) {
        guard let entry = presentedEntry(forKey: key, in: visibleList), canPin(entry) else { return }
        mutateVisibleListState { $0.unpin(key) }
    }

    /// Toggle pin/unpin for `key` in the visible list (requirements/ui/sidebar.md).
    public func togglePin(_ key: String) {
        if isPinned(key) {
            unpin(key)
        } else {
            pin(key)
        }
    }

    /// Toggle pin/unpin for the visible list's selected row; no-op when nothing is selected (requirements/ui/sidebar.md).
    public func togglePinSelected() {
        guard let entry = selectedEntry else { return }
        togglePin(entry.key)
    }

    /// Drag-reorder within the visible Pinned section, preserving any retired
    /// keys in the list's pinned records (requirements/ui/sidebar.md; requirements/system/persistence.md).
    public func movePinned(fromOffsets source: IndexSet, toOffset destination: Int) {
        let currentOrder = pinnedEntries.map(\.key)
        guard currentOrder.count >= 2, !source.isEmpty else { return }
        var visible = currentOrder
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

        guard visible != currentOrder else { return }
        mutateVisibleListState {
            $0.pinned = pinnedKeysReplacingVisibleOrder($0.pinned, with: visible)
            $0.pinnedOrderLocked = true
        }
    }

    /// Unlocks activity ordering or locks the currently displayed order (requirements/ui/sidebar.md).
    public func togglePinnedOrderLock(for list: SidebarListKind) {
        guard list == visibleList else { return }
        let visible = pinnedEntries.map(\.key)
        guard visible.count >= 2 else { return }
        mutateVisibleListState {
            if !$0.pinnedOrderLocked {
                $0.pinned = pinnedKeysReplacingVisibleOrder($0.pinned, with: visible)
            }
            $0.pinnedOrderLocked.toggle()
        }
    }

    private func mutateVisibleListState(_ mutate: (inout SidebarListState) -> Void) {
        let list = visibleList
        var listState = state.listState(list)
        let before = listState
        mutate(&listState)
        guard listState != before else { return }
        state.updateList(list, with: listState)
        persistState()
        recomputeSections(list)
    }

    /// Retry attaching to the selected online row.
    public func retryAttach() {
        if rejectedSavedTranscript { clearSavedTranscript() }
        syncAttachmentForSelection(forceReconnect: true, trigger: .userRetry)
    }

    // MARK: - Rebirth (requirements/ui/status-line.md, requirements/system/sending.md)

    // Opt in before attaching so busy evidence is captured for the whole attachment.
    func enableRebirth() {
        guard sender is any RebirthSessionSender else { return }
        rebirthEnabled = true
    }

    public var selectedRebirthItem: RebirthStatusItem? {
        guard rebirthEnabled, let entry = selectedEntry, visibleList.isBotList,
              entry.kind.isBotList, !isViewingSubagentChild else { return nil }
        switch rebirthOperations[entry.sessionId]?.phase {
        case .requesting, .dispatched: return .requesting
        case .requested: return .requested
        case .deliveryUnknown: return .deliveryUnknown
        case .notSent, nil: break
        }
        guard rebirthIdleRoot(for: entry) != nil else { return nil }
        return rebirthOperations[entry.sessionId]?.phase == .notSent
            ? .notSent(name: entry.key) : .available(name: entry.key)
    }

    public func stageRebirth() -> RebirthConfirmation? {
        guard stagedRebirth == nil, let entry = selectedEntry, let activeID = entry.activeSessionId,
              let item = selectedRebirthItem else { return nil }
        switch item {
        case .available, .notSent: break
        default: return nil
        }
        let confirmation = RebirthConfirmation(name: entry.key, sessionId: entry.sessionId,
            activeSessionId: activeID, row: entry.listID, attachmentGeneration: attachGeneration)
        stagedRebirth = confirmation
        return confirmation
    }

    /// The window shell observes the token, not just the projected row.
    public func isStagingRebirth(_ confirmation: RebirthConfirmation) -> Bool {
        stagedRebirth == confirmation && confirmation.attachmentGeneration == attachGeneration
    }

    public func cancelRebirth(_ confirmation: RebirthConfirmation) {
        if stagedRebirth == confirmation { stagedRebirth = nil }
    }

    /// Consume and claim synchronously, before the confirmation UI can dismiss.
    @discardableResult
    public func confirmRebirth(_ confirmation: RebirthConfirmation) -> Task<Void, Never>? {
        guard stagedRebirth == confirmation else { return nil }
        stagedRebirth = nil
        guard let entry = selectedEntry, rebirthMatches(confirmation, entry),
              rebirthIdleRoot(for: entry) != nil else { return nil }
        let phase = rebirthOperations[confirmation.sessionId]?.phase
        guard phase == nil || phase == .notSent else { return nil }
        refuseGuarded(.rebirth) { $0.token.facts.durableSessionId == confirmation.sessionId }
        rebirthOperations[confirmation.sessionId] = .init(token: confirmation.token, phase: .requesting)
        return Task { [weak self] in
            guard let self else { return }
            _ = await self.deliverMessage(
                Self.rebirthPrompt, mode: .followUp, list: confirmation.row.list, key: confirmation.row.key,
                draftToRestoreOnFailure: nil, publishSendError: false, rebirth: confirmation
            )
            // Early/preflight exits have no transport outcome and cannot have sent.
            self.finishRebirth(confirmation, outcome: .preAdmission)
        }
    }

    private static let rebirthPrompt = """
        Use the installed FleetOS fleet-bot Rebirth procedure on this current active root session only. First read the FleetOS lifecycle rules and verify that your durable session ID is the active FleetOS roster entry for this bot. If you cannot verify that, or if work would be interrupted, take no action and report why. Do not convert, create, rename, or stop anything as a fallback. If the installed Rebirth procedure is inconsistent or a step fails, stop the procedure and report the blocker; do not improvise or roll back.
        """

    private func rebirthMatches(_ confirmation: RebirthConfirmation, _ entry: SidebarEntry) -> Bool {
        confirmation.sessionId == entry.sessionId && confirmation.activeSessionId == entry.activeSessionId
            && confirmation.row == entry.listID && confirmation.attachmentGeneration == attachGeneration
    }

    private func rebirthIdleRoot(
        for entry: SidebarEntry, ignoring token: UUID? = nil
    ) -> DaemonSessionInfo? {
        guard rebirthEnabled, !isViewingSubagentChild, visibleList.isBotList, entry.kind.isBotList,
              entry.durableSessionId == entry.sessionId, rosterFailure == nil, selectedEntry?.listID == entry.listID,
              connectionState == .attached, activeHandle != nil, rebirthHasMatchingAttach,
              let activeID = entry.activeSessionId, entry.isOnline,
              currentTarget == AttachTarget(list: entry.kind, key: entry.key, sessionId: entry.sessionId,
                                            activeSessionId: activeID, durableSessionId: entry.durableSessionId),
              conversation.activeSessionId == activeID,
              rebirthAttachedWorkAt == nil, rebirthIdentityChangedAt == nil,
              rebirthObservedLiveTurnAt == nil, rebirthRetryAt == nil, rebirthObservedCompactionAt == nil,
              !wakeCoordinator.isWaking(entry.listID),
              !standaloneWakeTargets.values.contains(where: { $0.mayAffect(durableID: entry.sessionId, liveID: activeID) }),
              !inFlightSends.contains(where: { $0.key != token && $0.value.identity.mayAffect(durableID: entry.sessionId, liveID: activeID) }),
              !pendingSendEvidence.contains(where: { $0.identity.matches(durableID: entry.sessionId, liveID: activeID) }),
              pendingModelSwitch == nil, !switchingModels.contains(activeID),
              modelSwitchEvidence[activeID]?.awaitingRosterConfirmation == nil,
              explicitSettingsWrites[activeID] == nil,
              voiceTarget.map({ LocalWorkIdentity($0).mayAffect(durableID: entry.sessionId, liveID: activeID) }) != true,
              !transcribingVoiceClips.values.contains(where: { LocalWorkIdentity($0.target).mayAffect(durableID: entry.sessionId, liveID: activeID) }),
              !transcribingSideQuestions.keys.contains(where: { $0.mayAffect(durableID: entry.sessionId, liveID: activeID) }),
              !inFlightVoiceBatchSends.values.contains(where: { $0.identity.mayAffect(durableID: entry.sessionId, liveID: activeID) }),
              !sideQuestionStartsInFlight.values.contains(where: { $0.mayAffect(durableID: entry.sessionId, liveID: activeID) }),
              !localSideQuestionWork.values.contains(where: { $0.matches(durableID: entry.sessionId, liveID: activeID) }),
              !attachedSideQuestionRuns.values.contains(where: { $0.matches(durableID: entry.sessionId, liveID: activeID) }),
              pendingRetireBot?.sessionId != entry.sessionId,
              !retiringBotSessionIDs.contains(entry.sessionId),
              !archivingSessionIDs.contains(entry.sessionId), !archivingLiveIDs.contains(activeID) else { return nil }
        guard let expected = rebirthAttachedInstanceID,
              let root = rebirthEvidence?.idleRoot(name: entry.key, sessionId: entry.sessionId, activeSessionId: activeID),
              root.workerInstanceId == expected else { return nil }
        return root
    }

    private func finishRebirth(_ confirmation: RebirthConfirmation, outcome: RebirthDeliveryOutcome) {
        guard let operation = rebirthOperations[confirmation.sessionId], operation.token == confirmation.token,
              operation.phase == .requesting || operation.phase == .dispatched else { return }
        switch outcome {
        case .preHandshake, .preAdmission, .daemonRefusal: rebirthOperations[confirmation.sessionId]?.phase = .notSent
        case .accepted: rebirthOperations[confirmation.sessionId]?.phase = .requested
        case .postDispatchUnknown: rebirthOperations[confirmation.sessionId]?.phase = .deliveryUnknown
        }
    }

    private func forgetRebirthPendingSend(_ token: UUID) {
        if let send = inFlightSends.removeValue(forKey: token) {
            removePendingMessage(id: token, for: send.row)
        }
    }

    private func invalidateUndispatchedRebirths() {
        stagedRebirth = nil
        for (sessionID, operation) in rebirthOperations where operation.phase == .requesting {
            rebirthOperations[sessionID]?.phase = .notSent
            forgetRebirthPendingSend(operation.token)
        }
    }

    // MARK: - Continue (requirements/system/sending/continue.md)

    private static let continuePrompt = "Continue from where you left off."

    private struct ContinueOperation {
        enum Phase { case claiming, handedOff, notSent, consumed, deliveryUnknown }
        let failureID: UUID
        let token = UUID()
        var phase: Phase = .claiming
    }

    public var selectedContinueAction: ContinueAction? {
        guard let root = continueEpisode?.root, let entry = continueTarget(root),
              let failure = continueFailure else { return nil }
        if let operation = continueOperation, operation.failureID == failure.id {
            switch operation.phase {
            case .claiming, .handedOff:
                return ContinueAction(id: operation.token, status: .claiming, canActivate: false)
            case .consumed:
                return nil
            case .deliveryUnknown:
                return ContinueAction(id: operation.token, status: .deliveryUnknown, canActivate: false)
            case .notSent:
                return ContinueAction(id: operation.token, status: .notSent,
                                      canActivate: continueIdle(root, failure: failure, entry: entry))
            }
        }
        guard continueIdle(root, failure: failure, entry: entry) else { return nil }
        return ContinueAction(id: continueOfferID, status: .available, canActivate: true)
    }

    @discardableResult
    public func activateContinue(_ action: ContinueAction) -> Task<Void, Never>? {
        guard action.canActivate, selectedContinueAction == action,
              let sender = sender as? any ContinueSessionSender,
              let root = continueEpisode?.root, let failure = continueFailure,
              let entry = continueTarget(root) else { return nil }
        let operation = ContinueOperation(failureID: failure.id)
        continueOperation = operation
        let generation = attachGeneration
        let offerRevision = continueOfferID
        let model = ModelIdentity(entry.status)
        let modelRevision = modelSwitchEvidence[root.liveID]?.revision
        let wireMessage = Self.continuePrompt

        let validate: @MainActor @Sendable () throws -> SidebarEntry = { [weak self] in
            guard let self, !Task.isCancelled, self.attachGeneration == generation,
                  self.continueOfferID == offerRevision,
                  self.continueOperation?.token == operation.token,
                  self.continueOperation?.phase == .claiming, self.continueFailure?.id == failure.id,
                  let current = self.continueTarget(root),
                  self.continueIdle(root, failure: failure, entry: current)
            else { throw SendPreparationError.targetChanged }
            guard ModelIdentity(current.status) == model,
                  self.modelSwitchEvidence[root.liveID]?.revision == modelRevision
            else { throw SendPreparationError.settingsChanged }
            return current
        }

        return Task { [weak self] in
            guard let self else { return }
            let outcome: RebirthDeliveryOutcome
            do {
                _ = try validate()
                outcome = await sender.sendContinue(activeSessionId: root.liveID, message: wireMessage) { [self] sample, dispatch in
                    guard let current = try? validate(), continueSampleIsFresh(sample, for: failure) else { return false }
                    if root.hasDifferentWorker(in: sample.rows, scope: .liveOnly) {
                        resetContinueAttachment()
                        return false
                    }
                    guard let row = root.idleRow(in: sample.rows, scope: .liveOnly) else {
                        noteContinueConflict()
                        return false
                    }
                    guard ModelIdentity(SessionStatus(value: row)) == model else { return false }
                    let rowID = current.listID
                    let baseline = computePendingBaseline(for: rowID, text: Self.continuePrompt)
                    let dispatchedAt = now()
                    guard rootFrameCoalescer?.handoffIfDrained(dispatch) == true else { return false }
                    continueOperation?.phase = .handedOff
                    // The prompt went out with the handoff above, so its
                    // echo can arrive before the RPC result: mark it
                    // dispatched or the echo is kept as a duplicate bubble.
                    inFlightSends[operation.token] = InFlightSend(row: rowID, sessionId: current.sessionId,
                        identity: LocalWorkIdentity(current), isRebirth: false, dispatched: true)
                    trackContinueDelivery(operation.token, liveID: root.liveID, wireText: wireMessage)
                    if rebirthEnabled {
                        pendingSendEvidence.append(PendingSendEvidence(
                            token: operation.token, identity: LocalWorkIdentity(current), workerInstanceID: root.workerID,
                            wireText: wireMessage, dispatchedAt: dispatchedAt, dispatchedUptime: .now
                        ))
                    }
                    pendingMessagesByEntry[rowID, default: []].append(PendingMessage(id: operation.token,
                        text: Self.continuePrompt, mode: .followUp, sentAt: now(),
                        baselineMatchingCount: baseline))
                    return true
                }
            } catch {
                outcome = .preAdmission
            }
            finishContinue(operation, outcome: outcome)
        }
    }

    private func finishContinue(_ operation: ContinueOperation, outcome: RebirthDeliveryOutcome) {
        if outcome == .preHandshake || outcome == .preAdmission || outcome == .daemonRefusal {
            continuePendingPrompts.removeValue(forKey: operation.token)
            pruneConsumedContinueEchoes()
            pendingSendEvidence.removeAll { $0.token == operation.token }
            pruneConsumedPendingEchoes()
        } else if let index = pendingSendEvidence.firstIndex(where: { $0.token == operation.token }) {
            if outcome == .accepted { pendingSendEvidence[index].acknowledgedAt = .now }
            if pendingSendEvidence[index].workerInstanceID != rebirthAttachedInstanceID {
                pendingSendEvidence[index].workerInstanceID = nil
            }
        }
        if let current = finishSend(operation.token, didWake: false) {
            switch outcome {
            case .accepted:
                recordAcceptedMainSend(current)
            case .preHandshake, .preAdmission, .daemonRefusal, .postDispatchUnknown:
                removePendingMessage(id: operation.token, for: current.listID)
            }
        }
        if outcome == .postDispatchUnknown, continuePendingPrompts[operation.token] != nil {
            continuePendingPrompts[operation.token]?.deliveryUnknownAt = .now
        }
        guard continueOperation?.token == operation.token, continueFailure?.id == operation.failureID else { return }
        switch outcome {
        case .preHandshake, .preAdmission, .daemonRefusal: continueOperation?.phase = .notSent
        case .accepted: continueOperation?.phase = .consumed
        case .postDispatchUnknown: continueOperation?.phase = .deliveryUnknown
        }
    }

    private func continueTarget(_ root: ContinueRoot) -> SidebarEntry? {
        guard continueEpisode?.root == root, !isViewingSubagentChild,
              connectionState == .attached, activeHandle != nil,
              let entry = selectedEntry, entry.isOnline, entry.durableSessionId == root.durableID,
              entry.activeSessionId == root.liveID, currentTarget?.activeSessionId == root.liveID,
              conversation.activeSessionId == root.liveID else { return nil }
        return entry
    }

    private func continueIdle(_ root: ContinueRoot, failure: ContinueFailure, entry: SidebarEntry) -> Bool {
        let durable = root.durableID, live = root.liveID
        func matches(_ work: LocalWorkIdentity) -> Bool { work.mayAffect(durableID: durable, liveID: live) }
        guard rosterFailure == nil, let sample = continueListSample, continueSampleIsFresh(sample, for: failure),
              !wakeCoordinator.isWaking(entry.listID), !standaloneWakeTargets.values.contains(where: matches),
              !inFlightSends.values.contains(where: { matches($0.identity) }),
              !continuePendingPrompts.values.contains(where: { matches($0.identity) }),
              pendingModelSwitch == nil, !switchingModels.contains(live),
              modelSwitchEvidence[live]?.awaitingRosterConfirmation == nil,
              explicitSettingsWrites[live] == nil,
              voiceTarget.map({ matches(LocalWorkIdentity($0)) }) != true,
              !transcribingVoiceClips.values.contains(where: { matches(LocalWorkIdentity($0.target)) }),
              !transcribingSideQuestions.keys.contains(where: matches), !continueHasSideQuestionWork(root),
              !inFlightVoiceBatchSends.values.contains(where: { matches($0.identity) }),
              pendingRetireBot?.sessionId != durable, !retiringBotSessionIDs.contains(durable),
              !archivingSessionIDs.contains(durable), !archivingLiveIDs.contains(live)
        else { return false }
        return root.idleRow(in: sample.rows, scope: .roster) != nil
    }

    private func continueHasSideQuestionWork(_ root: ContinueRoot) -> Bool {
        func matches(_ work: LocalWorkIdentity) -> Bool {
            work.matches(durableID: root.durableID, liveID: root.liveID)
        }
        return sideQuestionStartsInFlight.values.contains(where: matches)
            || localSideQuestionWork.values.contains(where: { matches($0.identity) })
            || attachedSideQuestionRuns.values.contains(where: { matches($0.identity) })
    }

    private func continueSampleIsFresh(_ sample: ContinueListSample, for failure: ContinueFailure) -> Bool {
        guard let boundAt = continueAttachedAt, sample.startedAt > boundAt else { return false }
        return sample.startedAt > failure.settledAt && (continueConflictAt.map { sample.startedAt > $0 } ?? true)
    }

    private func noteContinueConflict() {
        continueConflictAt = .now
        continueUnknownIdleCheckpoint = nil
        continueOfferID = UUID()
        if let operation = continueOperation, operation.phase == .notSent {
            continueOperation = ContinueOperation(failureID: operation.failureID, phase: .notSent)
        }
    }

    private func resetContinueAttachment() {
        continueEpisode = nil
        continueAttachedAt = nil
        continueConflictAt = nil
        continueUnknownIdleCheckpoint = nil
        continueFailure = nil
        continueOperation = nil
    }

    private func bindContinueAttachment(_ snapshot: DaemonSnapshot, target: AttachTarget, durableID: String?) {
        guard sender is any ContinueSessionSender, let durableID,
              selectedEntry?.durableSessionId == durableID,
              selectedEntry?.activeSessionId == target.activeSessionId,
              let root = ContinueRoot(snapshot: snapshot, durableID: durableID, liveID: target.activeSessionId)
        else { return }
        rootFrameCoalescer?.requireStrictCollapse(ContinueEpisode.canCollapse)
        continueEpisode = ContinueEpisode(root: root)
        continueAttachedAt = .now
    }

    private func invalidateContinueEpisode() {
        continueEpisode?.invalidate()
        continueUnknownIdleCheckpoint = nil
        if continueFailure != nil { continueFailure = nil }
        if continueOperation != nil { continueOperation = nil }
    }

    private func noteContinueWork(_ identity: LocalWorkIdentity) {
        guard let root = continueEpisode?.root, identity.mayAffect(durableID: root.durableID, liveID: root.liveID) else { return }
        invalidateContinueEpisode()
    }

    // Root worker stop (Retire and Archive). The BTW Stop is a different lane.
    func noteContinueRootStop(durableID: String?, liveID: String?) {
        noteContinueWork(LocalWorkIdentity(durableID: durableID, liveID: liveID))
    }

    private func trackContinueDelivery(_ token: UUID, liveID: String, wireText: String,
                                       boundary: SendEchoBoundary? = nil) {
        guard sender is any ContinueSessionSender, let send = inFlightSends[token] else { return }
        let root = continueEpisode?.root
        continuePendingPrompts[token] = ContinuePendingPrompt(
            identity: LocalWorkIdentity(durableID: send.identity.durableID, liveID: liveID),
            workerID: root?.liveID == liveID && root?.durableID == send.identity.durableID
                ? root?.workerID : nil,
            wireText: wireText,
            dispatchedAt: boundary.map { Date(timeIntervalSince1970: Double($0.wallMilliseconds) / 1000) } ?? now(),
            dispatchUptime: boundary?.receipt ?? .now)
    }

    private func reconcileContinuePendingPrompts(from snapshot: DaemonSnapshot, root: ContinueRoot) {
        var candidates = continuePendingPrompts.filter { token, pending in
            guard inFlightSends[token] == nil else { return false }
            if let durableID = pending.identity.durableID { return durableID == root.durableID }
            return pending.identity.liveID == root.liveID
        }.sorted { lhs, rhs in
            if lhs.value.dispatchUptime != rhs.value.dispatchUptime {
                return lhs.value.dispatchUptime < rhs.value.dispatchUptime
            }
            return lhs.key.uuidString < rhs.key.uuidString
        }
        guard !candidates.isEmpty else { return }
        let texts = Set(candidates.map { $0.value.wireText })
        var witnesses: Set<PendingEchoWitness> = []
        for message in snapshot.messages {
            guard let text = Self.continuePromptEchoText(message),
                  let witness = Self.pendingEchoWitness(message, plainWireText: text),
                  !witness.text.isEmpty, texts.contains(witness.text),
                  !witness.isSlash || witness.text.hasPrefix("/") else { continue }
            witnesses.insert(witness)
        }
        // Older history gets first choice of the oldest causally matching send.
        for witness in witnesses.sorted(by: { $0.milliseconds < $1.milliseconds }) {
            guard let index = candidates.firstIndex(where: { _, pending in
                pending.wireText == witness.text
                    && witness.milliseconds >= Self.wireMilliseconds(pending.dispatchedAt)
            }) else { continue }
            if retireContinuePendingPrompt(candidates[index].key, witness: witness, durableID: root.durableID) {
                candidates.remove(at: index)
                if candidates.isEmpty { break }
            }
        }
    }

    private func retireContinuePendingPrompt(_ token: UUID, witness: PendingEchoWitness, durableID: String) -> Bool {
        guard continuePendingPrompts[token] != nil,
              consumedContinueEchoes[durableID, default: []].insert(witness).inserted else { return false }
        continuePendingPrompts.removeValue(forKey: token)
        pruneConsumedContinueEchoes()
        return true
    }

    private func pruneConsumedContinueEchoes() {
        // A live-only pending prompt may later acquire a durable store.
        guard !continuePendingPrompts.values.contains(where: { $0.identity.durableID == nil }) else { return }
        let pendingStores = Set(continuePendingPrompts.values.compactMap { $0.identity.durableID })
        consumedContinueEchoes = consumedContinueEchoes.filter { pendingStores.contains($0.key) }
    }

    private func observeContinue(_ frame: DaemonEventFrame) {
        guard let root = continueEpisode?.root else { return }
        var matchedEcho = false
        if continueEpisode?.acceptsLiveFrame(frame) == true, frame.sessionEventType == "message_end",
           let message = frame.value["event"]?["message"],
           let text = Self.continuePromptEchoText(message),
           let witness = Self.pendingEchoWitness(message, plainWireText: text), !witness.text.isEmpty {
            let matches = continuePendingPrompts.filter { _, pending in
                pending.identity.liveID == root.liveID
                    && (pending.identity.durableID == nil || pending.identity.durableID == root.durableID)
                    && (pending.workerID == nil || pending.workerID == root.workerID)
                    && frame.receivedAt >= pending.dispatchUptime
                    && witness.milliseconds >= Self.wireMilliseconds(pending.dispatchedAt)
                    && pending.wireText == text
            }
            if matches.count == 1, let token = matches.first?.key {
                matchedEcho = retireContinuePendingPrompt(token, witness: witness, durableID: root.durableID)
            }
        }
        // Paused root tracking in a read-only child; echo bookkeeping above
        // still listens to the attached root's verified stream.
        continueEpisode?.observe(frame, admittedEcho: matchedEcho)
        if isViewingSubagentChild || (continueEpisode?.failure != nil && continueHasSideQuestionWork(root)) {
            continueEpisode?.invalidate()
        }
        let failure = continueEpisode?.failure
        if continueFailure?.id != failure?.id {
            continueOfferID = UUID()
            continueFailure = failure
            continueOperation = nil
        }
    }

    private static func continuePromptEchoText(_ message: JSONValue) -> String? {
        guard message["role"] == .string("user") else { return slashCommandEcho(message) }
        let content = message["content"]
        if let text = content?.stringValue { return text }
        // The plain prompt has one text block, not a display projection of
        // any image-bearing, multipart, or otherwise lossy input.
        guard let blocks = content?.arrayValue, blocks.count == 1, let block = blocks.first,
              let text = block["text"]?.stringValue,
              block == .object(["type": .string("text"), "text": .string(text)]) else { return nil }
        return text
    }

    // MARK: - Input, sending, waking (requirements/system/sending.md)

    private func visibleRuntimeID(for key: String) -> SidebarEntryID {
        presentedEntry(forKey: key, in: visibleList)?.listID ?? SidebarEntryID(visibleList, key)
    }

    public func draft(for key: String) -> String {
        if key == selectedKey, isInlineSideQuestionComposerActive { return sideQuestions.panelDraft }
        return draftsByEntry[visibleRuntimeID(for: key)] ?? ""
    }

    public func setDraft(_ text: String, for key: String) {
        if key == selectedKey, isInlineSideQuestionComposerActive {
            setSideQuestionPanelDraft(text)
            return
        }
        let id = visibleRuntimeID(for: key)
        if text.isEmpty {
            draftsByEntry.removeValue(forKey: id)
        } else {
            draftsByEntry[id] = text
        }
    }

    public var currentDraft: String {
        get {
            guard let key = selectedKey else { return "" }
            return draft(for: key)
        }
        set {
            guard let key = selectedKey else { return }
            setDraft(newValue, for: key)
        }
    }

    /// Appends a transcript quote to the visible list's target draft and
    /// focuses the composer so the user can immediately type a reply.
    @discardableResult
    public func quoteSelection(_ rawText: String, for targetKey: String? = nil) -> Bool {
        guard let key = targetKey ?? selectedKey,
            let updated = QuoteFormatter.appendingQuote(rawText, to: draft(for: key))
        else { return false }
        setDraft(updated, for: key)
        requestInputFocus()
        return true
    }

    public func pendingMessages(for key: String) -> [PendingMessage] {
        pendingMessagesByEntry[visibleRuntimeID(for: key)] ?? []
    }

    public var currentPendingMessages: [PendingMessage] {
        guard let key = selectedKey else { return [] }
        return pendingMessages(for: key)
    }

    public func sendError(for key: String) -> String? {
        sendErrorByEntry[visibleRuntimeID(for: key)]
    }

    public var currentSendError: String? {
        guard let key = selectedKey else { return nil }
        return sendError(for: key)
    }

    public func clearSendError(for key: String) {
        sendErrorByEntry.removeValue(forKey: visibleRuntimeID(for: key))
    }

    /// Error of the visible-list row `key`'s last failed wake, shown in the
    /// conversation area with a Retry button (issues #48, #83).
    public func wakeError(for key: String) -> String? {
        wakeCoordinator.wakeError(for: visibleRuntimeID(for: key))
    }

    public func isWaking(_ key: String) -> Bool {
        wakeCoordinator.isWaking(visibleRuntimeID(for: key))
    }

    /// True while the user has been staying on this offline row and its wake
    /// is still counting down (the conversation area's note, #83).
    public func isDwellingWake(_ key: String) -> Bool {
        wakeCoordinator.isDwelling(visibleRuntimeID(for: key))
    }

    /// The seconds still to go in this row's dwell countdown (issue #97):
    /// the remaining dwell seconds while the user stays on the offline row,
    /// `nil` once the wake starts or the dwell is cancelled.
    public func dwellRemainingSeconds(for key: String) -> Int? {
        wakeCoordinator.dwellRemainingSeconds(for: visibleRuntimeID(for: key))
    }

    public func isSending(_ key: String) -> Bool {
        sendingEntries.contains(visibleRuntimeID(for: key))
    }

    public var isSelectedEntryWaking: Bool {
        guard let key = selectedKey else { return false }
        return isWaking(key)
    }

    public func isPreparingSavedSend(_ key: String) -> Bool {
        pendingMessagesByEntry[visibleRuntimeID(for: key)]?.contains(where: \.isPreparing) == true
    }

    public var isSelectedEntrySending: Bool {
        guard let key = selectedKey else { return false }
        return isSending(key)
    }

    /// Whether the visible-list row `key`'s draft is sendable right now: the
    /// row exists, no send or wake is in flight for it, and the draft is not
    /// blank. The single source of this condition for the input bar's Send
    /// button and `canSendCurrentDraft` (#62).
    public func canSendDraft(for key: String) -> Bool {
        guard presentedEntry(forKey: key, in: visibleList) != nil else { return false }
        let text = draft(for: key).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        if key == selectedKey {
            if text.lowercased() == "/btw" { return true }
            if SideQuestionInput.extractCommand(from: text) != nil || isInlineSideQuestionComposerActive {
                return !sideQuestions.isRunning
            }
        }
        return !isSending(key) && !isWaking(key)
    }

    public var canSendCurrentDraft: Bool {
        // The composer is read-only while a subagent child is viewed; the
        // user talks to the parent (issue #51).
        guard !isViewingSubagentChild else { return false }
        guard let key = selectedKey else { return false }
        return canSendDraft(for: key)
    }

    /// Single source of truth for the composer Send button, its tooltip, and
    /// Return / Option+Return submission. Falling back to unsent multi-clip
    /// voice drafts requires an empty (trimmed) text draft in main-composer
    /// mode — never inline BTW mode and never a non-empty draft whose own send
    /// is currently blocked (for example `/btw <question>` while a side
    /// question is already running).
    public func composerSubmitAction(for key: String) -> ComposerSubmitAction {
        guard !isViewingSubagentChild else { return .none }
        if canSendDraft(for: key) {
            return .sendDraft
        }
        guard !(key == selectedKey && isInlineSideQuestionComposerActive) else {
            return .none
        }
        let isDraftEmpty = draft(for: key)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
        guard isDraftEmpty, canSendUnsentVoiceClips(for: key) else {
            return .none
        }
        return .sendUnsentVoiceClips
    }

    /// Claim the composer action in the key/button handler, before its task can run.
    @discardableResult
    public func beginSendAction(for targetKey: String? = nil, mode: SendMode = .steer) -> Task<Void, Never>? {
        guard let key = targetKey ?? selectedKey else { return nil }
        switch composerSubmitAction(for: key) {
        case .none: return nil
        case .sendDraft: return beginDraftSend(for: key, mode: mode)
        case .sendUnsentVoiceClips: return beginUnsentVoiceClipsSend(for: key, mode: mode)
        }
    }

    public func submitComposer(for targetKey: String? = nil, mode: SendMode = .steer) async {
        await beginSendAction(for: targetKey, mode: mode)?.value
    }

    public func sendMessage(mode: SendMode = .steer) async {
        guard let key = selectedKey else { return }
        await sendMessage(for: key, mode: mode)
    }

    public func sendMessage(for key: String, mode: SendMode = .steer) async {
        await beginDraftSend(for: key, mode: mode)?.value
    }

    private func beginDraftSend(for key: String, mode: SendMode) -> Task<Void, Never>? {
        guard !isViewingSubagentChild, canSendDraft(for: key),
              let target = presentedEntry(forKey: key, in: visibleList) else { return nil }
        let original = draft(for: key)
        let text = original.trimmingCharacters(in: .whitespacesAndNewlines)
        if key == selectedKey {
            if text.lowercased() == "/btw" {
                setDraft("", for: key)
                toggleSideQuestionMode()
                return nil
            }
            let explicitQuestion = SideQuestionInput.extractCommand(from: text)
            if explicitQuestion != nil || isInlineSideQuestionComposerActive {
                setDraft("", for: key)
                isSideQuestionModeActive = true
                return Task { await submitSideQuestion(explicitQuestion ?? text, for: target) }
            }
        }
        let send = captureSend(target: target, text: text, mode: mode, draft: original)
        return Task { await runCapturedSend(send) }
    }

    public func canSendQuickReply(for key: String) -> Bool {
        presentedEntry(forKey: key, in: visibleList) != nil && !isSending(key) && !isWaking(key)
    }

    @discardableResult
    public func beginQuickReply(_ text: String, for targetKey: String? = nil,
                                mode: SendMode = .steer) -> Task<Void, Never>? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isViewingSubagentChild, !text.isEmpty, let key = targetKey ?? selectedKey,
              canSendQuickReply(for: key), let target = presentedEntry(forKey: key, in: visibleList) else { return nil }
        let send = captureSend(target: target, text: text, mode: mode)
        return Task { await runCapturedSend(send) }
    }

    public func sendQuickReply(_ text: String, for targetKey: String? = nil, mode: SendMode = .steer) async {
        await beginQuickReply(text, for: targetKey, mode: mode)?.value
    }

    private func captureSend(target: SidebarEntry, text: String, mode: SendMode,
                             draft: String? = nil, clips: [VoiceClipItem] = []) -> CapturedSend {
        if draft != nil { draftsByEntry.removeValue(forKey: target.listID) }
        let guarded = makeGuardedAction(for: target, draft: draft, publishError: true)
        if let guarded {
            guarded.expectedClips = clips
            prepareGuardedBubble(guarded, text: text, mode: mode)
        }
        return CapturedSend(target: target, text: text, mode: mode, originalDraft: draft, guarded: guarded)
    }

    @discardableResult
    private func runCapturedSend(_ send: CapturedSend) async -> DeliveryOutcome {
        let row = send.target.listID
        let outcome = await deliverMessage(send.text, mode: send.mode, list: row.list, key: row.key,
                                           draftToRestoreOnFailure: send.originalDraft, captured: send)
        if case .busy = outcome, let draft = send.originalDraft,
           entriesByList[row.list]?[row.key]?.sessionId == send.target.sessionId,
           draftsByEntry[row]?.isEmpty ?? true {
            draftsByEntry[row] = draft
        }
        return outcome
    }

    private struct CapturedSend {
        let target: SidebarEntry
        let text: String
        let mode: SendMode
        let originalDraft: String?
        let guarded: GuardedAction?
    }

    @MainActor
    private final class GuardedAction {
        let id = UUID()
        let token: SendAdmissionToken
        let target: SidebarEntry
        let originalDraft: String?
        let publishError: Bool
        var text: String?
        var mode: SendMode = .steer
        var expectedClips: [VoiceClipItem] = []
        var openedLiveID: String?
        var model: GuardedSendModel?
        var completion: CheckedContinuation<DeliveryOutcome, Never>?
        var progress: CheckedContinuation<Void, Never>?
        var deadline: Task<Void, Never>?
        var worker: Task<Void, Never>?
        var ownsWake = false
        let pressedAt: ContinuousClock.Instant = .now
        let clickedAt: Date
        var pendingShownAt: ContinuousClock.Instant?
        var trace: TurnLatencyTracer.Turn?
        var outcome: DeliveryOutcome?

        init(token: SendAdmissionToken, target: SidebarEntry, originalDraft: String?, publishError: Bool, clickedAt: Date) {
            self.token = token
            self.target = target
            self.originalDraft = originalDraft
            self.publishError = publishError
            self.clickedAt = clickedAt
            self.model = GuardedSendModel(provider: token.facts.modelProvider, id: token.facts.modelId)
        }

        func noteProgress() {
            let waiting = progress
            progress = nil
            waiting?.resume()
        }
    }

    private enum DeliveryOutcome {
        case sent
        case busy
        case targetMissing
        case failed(String)
    }

    private struct InFlightSend {
        var row: SidebarEntryID
        var sessionId: String
        var identity: LocalWorkIdentity
        let isRebirth: Bool
        /// Set once the prompt goes out on the wire: before it, a snapshot
        /// copy of the sent text is history, not this send's echo (#331).
        var dispatched: Bool = false
    }

    private struct RebirthDeliveryFailure: Error {
        let outcome: RebirthDeliveryOutcome
    }

    // Keep the identity separate from the bubble: an echo can reconcile the
    // bubble before the daemon returns the send result.
    private var inFlightSends: [UUID: InFlightSend] = [:]

    private struct PendingSendEvidence {
        let token: UUID
        let identity: LocalWorkIdentity
        var workerInstanceID: String?
        let wireText: String
        let dispatchedAt: Date
        let dispatchedUptime: ContinuousClock.Instant
        var acknowledgedAt: ContinuousClock.Instant?
        var queueRemovalObservedAt: ContinuousClock.Instant?
        var ambiguousEchoObservedAt: ContinuousClock.Instant?

        var isSlashPrompt: Bool { wireText.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/") }
    }
    // Rebirth needs stronger evidence than the detached-row bubble heuristic.
    // Preserve this across ACKs, row replacement and ordinary UI reconciliation.
    private var pendingSendEvidence: [PendingSendEvidence] = []

    private struct PendingEchoWitness: Hashable {
        let milliseconds: Double
        let text: String
        let isSlash: Bool
    }
    // Snapshot rows lack stable entry IDs. A durable store retains used
    // witnesses across worker replacements while any send can still match.
    private var consumedPendingEchoes: [String: Set<PendingEchoWitness>] = [:]

    private func currentSendTarget(_ send: InFlightSend) -> SidebarEntry? {
        guard let current = entriesByList[send.row.list]?[send.row.key],
            current.sessionId == send.sessionId else { return nil }
        return current
    }

    private func finishSend(_ token: UUID, didWake: Bool) -> SidebarEntry? {
        guard let send = inFlightSends.removeValue(forKey: token) else { return nil }
        if didWake {
            // A send-wake shares the row's Waking state with a tracked wake only while
            // that wake still targets the row's current session; a stale tracked wake
            // left on the row by a replacement must not hold Waking past this send.
            let current = entriesByList[send.row.list]?[send.row.key]
            let trackedTargetsCurrentSession = activeWakeTasks[send.row].map { wake in
                guard let identity = standaloneWakeTargets[wake.token] else { return false }
                guard let current else { return false }
                return identity.mayAffect(durableID: current.sessionId, liveID: current.activeSessionId ?? "")
            } ?? false
            if !trackedTargetsCurrentSession {
                wakeCoordinator.endWake(send.row)
            }
        }
        guard let current = currentSendTarget(send) else {
            removePendingMessage(id: token, for: send.row)
            return nil
        }
        return current
    }

    private func recordAcceptedMainSend(_ entry: SidebarEntry) {
        var listState = state.listState(entry.kind)
        listState.recordSent(entry.key, at: now())
        state.updateList(entry.kind, with: listState)
        markEntrySeen(entry.listID)
        persistState()
        recomputeSections(entry.kind)
        reconcilePendingMessages(for: entry.listID)
    }

    private enum SendPreparationError: Error, CustomStringConvertible {
        case targetChanged, settingsChanged

        var description: String {
            switch self {
            case .targetChanged: "The session changed before the message could be sent. Please retry."
            case .settingsChanged: "The model changed before the message could be sent. Please retry."
            }
        }
    }

    /// Shared send pipeline for typed drafts, voice transcripts and quick replies:
    /// wakes offline rows, attaches, and records `lastSentAt`.
    /// Only a typed send supplies `draftToRestoreOnFailure`; it consumes the
    /// draft and restores it on failure if the user hasn't entered a new one.
    private func deliverMessage(
        _ messageText: String,
        mode: SendMode,
        list: SidebarListKind,
        key: String,
        draftToRestoreOnFailure: String?,
        publishSendError: Bool = true,
        rebirth: RebirthConfirmation? = nil,
        captured: CapturedSend? = nil
    ) async -> DeliveryOutcome {
        if let guarded = captured?.guarded {
            return await deliverGuarded(guarded, text: messageText, mode: mode)
        }
        let id = SidebarEntryID(list, key)
        guard let entry = entriesByList[list]?[key],
              captured.map({ $0.target.sessionId == entry.sessionId }) != false else { return .targetMissing }
        guard !sendingEntries.contains(id), !wakeCoordinator.isWaking(id) else { return .busy }

        if let rebirth {
            guard mode == .followUp, draftToRestoreOnFailure == nil, !publishSendError,
                  rebirthMatches(rebirth, entry), rebirthIdleRoot(for: entry) != nil,
                  rebirthOperations[entry.sessionId]?.token == rebirth.token,
                  rebirthOperations[entry.sessionId]?.phase == .requesting else { return .targetMissing }
        }
        noteContinueWork(LocalWorkIdentity(entry))
        let rebirthModel = rebirth == nil ? nil : ModelIdentity(entry.status)
        let modelRevision = rebirth.flatMap { modelSwitchEvidence[$0.activeSessionId]?.revision }
        let settingsRevision = rebirth.flatMap { rebirthSettingsRevision[$0.activeSessionId] }
        let wireMessage = messageText
        let sendMetadata = TurnLatencyTracer.SendMetadata.from(entry: entry)
        let trace = turnLatencyTracer.map {
            TurnLatencyTracer.Turn(tracer: $0, wasOffline: !entry.isOnline || entry.activeSessionId == nil,
                                   wasBusy: isWorking(entry), mode: mode,
                                   sessionId: sendMetadata.sessionId, model: sendMetadata.model,
                                   thinkingLevel: sendMetadata.thinkingLevel)
        }
        if publishSendError {
            sendErrorByEntry.removeValue(forKey: id)
        }
        if draftToRestoreOnFailure != nil, captured == nil {
            draftsByEntry.removeValue(forKey: id)
        }
        let baseline = computePendingBaseline(for: id, text: messageText)
        let pending = PendingMessage(
            id: rebirth?.token ?? trace?.id ?? UUID(),
            text: messageText,
            mode: mode,
            sentAt: now(),
            baselineMatchingCount: baseline
        )
        inFlightSends[pending.id] = InFlightSend(row: id, sessionId: entry.sessionId,
                                                  identity: LocalWorkIdentity(entry), isRebirth: rebirth != nil)
        pendingMessagesByEntry[id, default: []].append(pending)
        trace?.pendingShown()

        var didWake = false
        do {
            let activeSessionId: String
            if entry.isOnline, let liveId = entry.activeSessionId {
                activeSessionId = liveId
            } else {
                guard rebirth == nil else { throw SendPreparationError.targetChanged }
                didWake = true
                wakeCoordinator.markWaking(id)
                // One wake implementation for all paths (#48): open the saved
                // session, mark the row online, and attach when it is selected
                // (so history loads first, giving an exact baseline for
                // pending-bubble reconciliation and capturing the immediate
                // live events of the reply).
                let wokenId = try await wake(entry: entry, onOpened: { liveID in
                    if let send = inFlightSends[pending.id] {
                        inFlightSends[pending.id]?.identity = LocalWorkIdentity(durableID: send.identity.durableID, liveID: liveID)
                    }
                    trace?.woke()
                })
                // The wake attached first and loaded the saved history, so
                // the exact baseline (this text's matches in the transcript
                // plus earlier pendings) can replace the pre-wake estimate —
                // required for exact pending-bubble reconciliation (#62).
                updatePendingBaseline(id: pending.id, for: inFlightSends[pending.id]?.row ?? id)
                activeSessionId = wokenId
            }

            let pendingID = pending.id
            let liveTarget: @MainActor @Sendable () throws -> SidebarEntry = {
                [self, pendingID, activeSessionId] in
                guard let send = inFlightSends[pendingID], let target = currentSendTarget(send),
                      target.activeSessionId == activeSessionId else { throw SendPreparationError.targetChanged }
                if let rebirth {
                    guard rebirthMatches(rebirth, target),
                          rebirthOperations[rebirth.sessionId]?.token == rebirth.token,
                          rebirthOperations[rebirth.sessionId]?.phase == .requesting,
                          rebirthIdleRoot(for: target, ignoring: pendingID) != nil else {
                        throw SendPreparationError.targetChanged
                    }
                    guard ModelIdentity(target.status) == rebirthModel,
                          modelSwitchEvidence[activeSessionId]?.revision == modelRevision,
                          rebirthSettingsRevision[activeSessionId] == settingsRevision else {
                        throw SendPreparationError.settingsChanged
                    }
                }
                return target
            }
            _ = try liveTarget()

            let willDispatch = { @MainActor in
                self.inFlightSends[pending.id]?.dispatched = true
                if let trace {
                    trace.dispatched()
                    if self.currentTarget?.activeSessionId == activeSessionId, self.connectionState == .attached {
                        self.waitingTurnTraces.append(WaitingTurnTrace(
                            turn: trace, sentText: wireMessage.trimmingCharacters(in: .whitespacesAndNewlines),
                            awaitingPreviousAgentEnd: trace.wasBusy
                        ))
                    } else {
                        trace.finish(.unobserved)
                    }
                }
            }
            if let rebirth {
                guard let rebirthSender = sender as? any RebirthSessionSender else {
                    throw SendPreparationError.targetChanged
                }
                let outcome = await rebirthSender.sendRebirth(
                    activeSessionId: activeSessionId, message: wireMessage, fleetFile: rosterService.fleetFile
                ) { [self] evidence, dispatch in
                    guard !Task.isCancelled, let current = try? liveTarget(),
                          let verified = evidence.idleRoot(name: rebirth.name, sessionId: rebirth.sessionId,
                                                          activeSessionId: rebirth.activeSessionId),
                          verified.workerInstanceId == rebirthAttachedInstanceID,
                          ModelIdentity(verified.status) == ModelIdentity(current.status),
                          rootFrameCoalescer?.handoffIfDrained(dispatch) == true else { return false }
                    // This actor turn includes the one-shot write handoff. Any
                    // change after it may race the wire, so this guard stays held.
                    rebirthOperations[rebirth.sessionId]?.phase = .dispatched
                    willDispatch()
                    return true
                }
                finishRebirth(rebirth, outcome: outcome)
                guard outcome == .accepted else { throw RebirthDeliveryFailure(outcome: outcome) }
            } else {
                if rebirthEnabled, let send = inFlightSends[pending.id] {
                    pendingSendEvidence.append(PendingSendEvidence(
                        token: pending.id, identity: send.identity,
                        workerInstanceID: currentTarget?.activeSessionId == activeSessionId ? rebirthAttachedInstanceID : nil,
                        wireText: wireMessage,
                        dispatchedAt: now(), dispatchedUptime: .now
                    ))
                }
                willDispatch()
                if let daemonSender = sender as? DaemonSessionSender {
                    try await daemonSender.sendObservingDispatch(activeSessionId: activeSessionId,
                        message: wireMessage, mode: mode) { [self] in
                        trackContinueDelivery(pendingID, liveID: activeSessionId, wireText: wireMessage)
                    }
                } else {
                    trackContinueDelivery(pendingID, liveID: activeSessionId, wireText: wireMessage)
                    try await sender.send(activeSessionId: activeSessionId, message: wireMessage, mode: mode)
                }
                if let index = pendingSendEvidence.firstIndex(where: { $0.token == pending.id }) {
                    pendingSendEvidence[index].acknowledgedAt = .now
                    if pendingSendEvidence[index].workerInstanceID != rebirthAttachedInstanceID {
                        pendingSendEvidence[index].workerInstanceID = nil
                    }
                }
            }
            trace?.accepted()

            guard let current = finishSend(pending.id, didWake: didWake) else { return .sent }

            recordAcceptedMainSend(current)

            if didWake {
                Task { [weak self] in
                    await self?.refreshNow()
                }
            }
        } catch {
            if error is MainPromptNotStarted {
                continuePendingPrompts.removeValue(forKey: pending.id)
                pruneConsumedContinueEchoes()
                pendingSendEvidence.removeAll { $0.token == pending.id }
                pruneConsumedPendingEchoes()
            } else if let index = pendingSendEvidence.firstIndex(where: { $0.token == pending.id }),
                      pendingSendEvidence[index].workerInstanceID != rebirthAttachedInstanceID {
                pendingSendEvidence[index].workerInstanceID = nil
            }
            trace?.sendFailed()
            waitingTurnTraces.removeAll { $0.turn.id == pending.id }
            if activeTurnTrace?.turn.id == pending.id { activeTurnTrace = nil }
            let message = String(describing: error)
            if let current = finishSend(pending.id, didWake: didWake) {
                let row = current.listID
                removePendingMessage(id: pending.id, for: row)
                if let originalDraft = draftToRestoreOnFailure, draftsByEntry[row]?.isEmpty ?? true {
                    draftsByEntry[row] = originalDraft
                }
                if publishSendError {
                    sendErrorByEntry[row] = message
                }
            }
            return .failed(message)
        }
        return .sent
    }

    // Saved-copy sends never enter the ordinary dispatch path.

    private static let savedSendRefusal = "Not sent: the conversation could not be refreshed."

    private func isShowingSavedTranscript(for entry: SidebarEntry) -> Bool {
        transcriptSource == .saved && entry.durableSessionId != nil
            && loadedDurableSessionId == entry.durableSessionId
    }

    private func makeGuardedAction(for target: SidebarEntry, force: Bool = false,
                                   draft: String? = nil, publishError: Bool) -> GuardedAction? {
        guard force || isShowingSavedTranscript(for: target), let durableID = target.durableSessionId else { return nil }
        let liveID = target.isOnline ? target.activeSessionId : nil
        let saved = presentedSavedTranscript
        let worker = liveID != nil && liveID == saved?.liveSessionId ? saved?.workerInstanceId : nil
        let facts = SendActionFacts(durableSessionId: durableID, liveSessionId: liveID,
                                    workerInstanceId: worker, modelProvider: liveID == nil ? nil : target.status?.modelProvider,
                                    modelId: liveID == nil ? nil : target.status?.modelId,
                                    settingsRevision: sendSettingsRevisions[durableID, default: 0])
        let action = GuardedAction(token: SendAdmissionToken(facts: facts, clock: sendAdmissionClock),
                                   target: target, originalDraft: draft, publishError: publishError, clickedAt: now())
        guardedActions[action.id] = action
        if selectedEntry?.durableSessionId != durableID {
            refuseGuarded(action, .otherRootSelected)
        } else if liveID.map({ switchingModels.contains($0) || modelSwitchClaims[$0] != nil }) == true {
            refuseGuarded(action, .settingsChanged)
        } else if retiringBotSessionIDs.contains(durableID) || archivingSessionIDs.contains(durableID) {
            refuseGuarded(action, .attachmentRevoked)
        } else if let commit = provenSendCommit {
            bindGuarded(action, to: commit.0, model: commit.1)
        }
        return action
    }

    private func prepareGuardedBubble(_ action: GuardedAction, text: String, mode: SendMode) {
        guard !action.token.isSettled, action.text == nil else { return }
        action.text = text
        action.mode = mode
        action.pendingShownAt = .now
        let id = action.target.listID
        var pending = PendingMessage(id: action.id, text: text, mode: mode, sentAt: now())
        pending.guardedDurableID = action.token.facts.durableSessionId
        inFlightSends[action.id] = InFlightSend(row: id, sessionId: action.target.sessionId,
                                                identity: LocalWorkIdentity(action.target), isRebirth: false)
        pendingMessagesByEntry[id, default: []].append(pending)
        if action.publishError { sendErrorByEntry.removeValue(forKey: id) }
    }

    private func deliverGuarded(_ action: GuardedAction, text: String, mode: SendMode) async -> DeliveryOutcome {
        if let outcome = action.outcome { return outcome }
        if Task.isCancelled { refuseGuarded(action, .cancelled) }
        if let outcome = action.outcome { return outcome }
        prepareGuardedBubble(action, text: text, mode: mode)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard action.completion == nil, action.worker == nil else {
                    continuation.resume(returning: .busy)
                    return
                }
                action.completion = continuation
                action.worker = Task { [weak self] in await self?.runGuarded(action) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.refuseGuarded(action, .cancelled) }
        }
    }

    private func beginGuardedDeadline(_ action: GuardedAction) {
        guard action.deadline == nil, action.token.beginDelivery(),
              let expires = action.token.limitExpiresAt else { return }
        let sleep = self.sleep
        let clock = sendAdmissionClock
        action.deadline = Task { [weak self] in
            do { try await sleep(max(0, expires - clock())) } catch { return }
            guard !Task.isCancelled, let self else { return }
            if action.token.settleLimitIfExpired() { self.finishGuardedRefusal(action) }
        }
    }

    private func runGuarded(_ action: GuardedAction) async {
        let facts = action.token.facts
        guard !action.token.isSettled, let text = action.text,
              let guardedSender = sender as? any GuardedSessionSender else {
            refuseGuarded(action, .attachFailed)
            return
        }
        if facts.liveSessionId == nil, action.openedLiveID == nil {
            if activeWakeTasks[action.target.listID] != nil {
                while !action.token.isSettled, action.openedLiveID == nil {
                    await withCheckedContinuation { action.progress = $0 }
                }
            } else {
                action.ownsWake = true
                wakeCoordinator.markWaking(action.target.listID)
                do {
                    _ = try await wake(entry: action.target, mayInstall: {
                        !action.token.isSettled && !Task.isCancelled
                    }, waitForAttach: false)
                } catch {
                    refuseGuarded(action, .attachFailed)
                    return
                }
            }
        } else {
            beginGuardedDeadline(action)
        }
        guard !action.token.isSettled else { return }
        if action.token.currentAttachment == nil, case .waiting = action.token.state {
            switch connectionState {
            case .error, .none:
                // A failed attempt from before delivery does not consume this action.
                syncAttachmentForSelection(forceReconnect: true, trigger: .userRetry)
            case .attached:
                noteGuardedAttachFailure(facts.durableSessionId, rejected: true)
            default: break
            }
        }
        while !action.token.isSettled {
            if let attachment = action.token.currentAttachment,
               explicitSettingsWrites[attachment.liveSessionId] == nil { break }
            await withCheckedContinuation { action.progress = $0 }
        }
        guard !action.token.isSettled, let attachment = action.token.currentAttachment else { return }
        if action.token.settleLimitIfExpired() { finishGuardedRefusal(action); return }
        let result = await guardedSender.sendGuarded(activeSessionId: attachment.liveSessionId, message: text,
                                                     mode: action.mode) { [weak self] list, submit in
            self?.handoffGuarded(action, attachment: attachment, text: text, list: list, submit: submit) == true
        }
        guard action.token.state == .handedOff else {
            refuseGuarded(action, .attachmentRevoked)
            return
        }
        switch result {
        case .accepted:
            action.trace?.accepted()
            if let index = pendingSendEvidence.firstIndex(where: { $0.token == action.id }) {
                pendingSendEvidence[index].acknowledgedAt = .now
                if pendingSendEvidence[index].workerInstanceID != rebirthAttachedInstanceID {
                    pendingSendEvidence[index].workerInstanceID = nil
                }
            }
            if text.hasPrefix("/"), let row = inFlightSends[action.id]?.row,
               let index = pendingMessagesByEntry[row]?.firstIndex(where: { $0.id == action.id }) {
                pendingMessagesByEntry[row]?[index].guardedDurableID = nil
                pendingMessagesByEntry[row]?[index].echoBoundary = nil
            }
            settleGuarded(action, .sent)
        case .daemonRefusal:
            continuePendingPrompts.removeValue(forKey: action.id)
            pendingSendEvidence.removeAll { $0.token == action.id }
            pruneConsumedPendingEchoes()
            settleGuarded(action, .failed("The daemon refused the message."))
        default:
            settleGuarded(action, .failed("Delivery could not be confirmed."))
        }
    }

    private func handoffGuarded(_ action: GuardedAction, attachment: ProvenAttachment, text: String,
                                list: GuardedSendList, submit: () -> Bool) -> Bool {
        let facts = action.token.facts
        guard !Task.isCancelled, action.token.canAttemptHandoff(), action.token.currentAttachment == attachment,
              attachGeneration == attachment.attachGeneration, connectionState == .attached,
              selectedEntry?.durableSessionId == attachment.durableSessionId,
              sendSettingsRevisions[facts.durableSessionId, default: 0] == facts.settingsRevision,
              explicitSettingsWrites[attachment.liveSessionId] == nil,
              !switchingModels.contains(attachment.liveSessionId), modelSwitchClaims[attachment.liveSessionId] == nil,
              !retiringBotSessionIDs.contains(facts.durableSessionId), !archivingSessionIDs.contains(facts.durableSessionId),
              let activeHandle, let model = action.model, list.matches(attachment, model: model),
              let entry = selectedEntry, let row = inFlightSends[action.id]?.row,
              let index = pendingMessagesByEntry[row]?.firstIndex(where: { $0.id == action.id }),
              action.expectedClips.allSatisfy({ expected in
                  unsentVoiceClips(for: entry).contains { $0.id == expected.id && $0.transcript == expected.transcript && $0.isReadyToSend }
              }) else { return false }
        let now = self.now
        var boundary: SendEchoBoundary?
        guard activeHandle.handoffIfNotRevoked({
            boundary = SendEchoBoundary(wall: now())
            return submit()
        }), let boundary else { return false }
        action.token.recordHandoff()
        action.deadline?.cancel()
        action.deadline = nil
        inFlightSends[action.id]?.dispatched = true
        let identity = LocalWorkIdentity(durableID: attachment.durableSessionId, liveID: attachment.liveSessionId)
        inFlightSends[action.id]?.identity = identity
        if action.ownsWake {
            wakeCoordinator.endWake(row)
            action.ownsWake = false
        }
        pendingMessagesByEntry[row]?[index].echoBoundary = boundary
        let baseline = computePendingBaseline(for: row, text: text)
        pendingMessagesByEntry[row]?[index].baselineMatchingCount = max(0, baseline - 1)
        noteContinueWork(identity)
        trackContinueDelivery(action.id, liveID: attachment.liveSessionId, wireText: text, boundary: boundary)
        if rebirthEnabled {
            pendingSendEvidence.append(PendingSendEvidence(
                token: action.id, identity: identity, workerInstanceID: attachment.workerInstanceId,
                wireText: text, dispatchedAt: Date(timeIntervalSince1970: Double(boundary.wallMilliseconds) / 1000),
                dispatchedUptime: boundary.receipt
            ))
        }
        if let tracer = turnLatencyTracer {
            let metadata = TurnLatencyTracer.SendMetadata.from(entry: entry)
            let trace = TurnLatencyTracer.Turn(tracer: tracer, wasOffline: facts.liveSessionId == nil,
                                               wasBusy: isWorking(entry), mode: action.mode,
                                               sessionId: metadata.sessionId, model: metadata.model,
                                               thinkingLevel: metadata.thinkingLevel, startedAt: action.pressedAt,
                                               clickedAt: action.clickedAt)
            trace.pendingShown(at: action.pendingShownAt ?? action.pressedAt)
            trace.dispatched(at: boundary.receipt)
            waitingTurnTraces.append(.init(turn: trace, sentText: text, awaitingPreviousAgentEnd: trace.wasBusy))
            action.trace = trace
        }
        return true
    }

    private func settleGuarded(_ action: GuardedAction, _ outcome: DeliveryOutcome) {
        guard action.outcome == nil else { return }
        action.outcome = outcome
        action.deadline?.cancel()
        action.deadline = nil
        action.worker = nil
        guardedActions.removeValue(forKey: action.id)
        action.noteProgress()
        let row = inFlightSends[action.id]?.row ?? action.target.listID
        let current = finishSend(action.id, didWake: false)
        if action.ownsWake { wakeCoordinator.endWake(row) }
        if case .sent = outcome {
            if let current { recordAcceptedMainSend(current) }
            if action.token.facts.liveSessionId == nil { Task { await refreshNow() } }
        } else if case let .failed(reason) = outcome {
            if let trace = action.trace {
                trace.sendFailed()
                waitingTurnTraces.removeAll { $0.turn.id == trace.id }
                if activeTurnTrace?.turn.id == trace.id { activeTurnTrace = nil }
            }
            removePendingMessage(id: action.id, for: row)
            if entriesByList[row.list]?[row.key]?.durableSessionId == action.token.facts.durableSessionId {
                if let draft = action.originalDraft, draftsByEntry[row]?.isEmpty ?? true { draftsByEntry[row] = draft }
                if action.publishError { sendErrorByEntry[row] = reason }
            }
        }
        let continuation = action.completion
        action.completion = nil
        continuation?.resume(returning: outcome)
    }

    private func refuseGuarded(_ action: GuardedAction, _ cause: SendRefusalCause) {
        if action.token.refuse(cause) { finishGuardedRefusal(action) }
    }

    private func finishGuardedRefusal(_ action: GuardedAction) {
        action.worker?.cancel()
        let message = action.token.state == .refused(.settingsChanged)
            ? SendPreparationError.settingsChanged.description : Self.savedSendRefusal
        settleGuarded(action, .failed(message))
    }

    private func refuseGuarded(_ cause: SendRefusalCause, matching test: (GuardedAction) -> Bool) {
        for action in Array(guardedActions.values) where test(action) { refuseGuarded(action, cause) }
    }

    private func noteGuardedAttachFailure(_ durableID: String?, rejected: Bool = false) {
        for action in Array(guardedActions.values) where action.token.facts.durableSessionId == durableID {
            let refused = rejected ? action.token.noteAttachRejected() : action.token.noteAttachFailed()
            if refused { finishGuardedRefusal(action) }
        }
    }

    private func noteGuardedOpen(_ liveID: String, durableID: String?) {
        for action in Array(guardedActions.values) where action.token.facts.durableSessionId == durableID
            && action.token.facts.liveSessionId == nil && !action.token.isSettled {
            if let opened = action.openedLiveID, opened != liveID {
                refuseGuarded(action, .attachmentRevoked)
                continue
            }
            action.openedLiveID = liveID
            action.noteProgress()
            if action.worker != nil { beginGuardedDeadline(action) }
            if let commit = provenSendCommit { bindGuarded(action, to: commit.0, model: commit.1) }
        }
    }

    private func bindGuarded(_ action: GuardedAction, to attachment: ProvenAttachment, model: GuardedSendModel?) {
        let facts = action.token.facts
        guard !action.token.isSettled, facts.durableSessionId == attachment.durableSessionId else { return }
        if facts.liveSessionId == nil {
            guard let opened = action.openedLiveID else { return }
            guard opened == attachment.liveSessionId else { refuseGuarded(action, .attachmentRevoked); return }
            guard let model else { refuseGuarded(action, .modelChanged); return }
            action.model = model
        } else {
            guard let expected = action.model, expected == model else { refuseGuarded(action, .modelChanged); return }
        }
        if case .refused = action.token.recordProvenCommit(attachment) { finishGuardedRefusal(action) }
        action.noteProgress()
    }

    private func recordGuardedCommit(_ snapshot: DaemonSnapshot, durableID: String?, generation: UInt64) {
        guard transcriptCache != nil else { return }
        guard snapshot.proof?.proven == true, let durableID else {
            noteGuardedAttachFailure(durableID, rejected: true)
            return
        }
        let summary = snapshot.snapshot["summary"]
        let fromSummary = GuardedSendModel(summary)
        let fromState = GuardedSendModel(snapshot.snapshot["state"])
        let model = fromState == fromSummary ? fromState : nil
        let attachment = ProvenAttachment(durableSessionId: durableID, liveSessionId: snapshot.activeSessionId,
                                          workerInstanceId: summary?["workerInstanceId"]?.stringValue,
                                          attachGeneration: generation)
        provenSendCommit = (attachment, model)
        for action in Array(guardedActions.values) { bindGuarded(action, to: attachment, model: model) }
    }

    // MARK: - Side question actions (issue #235)

    public func toggleSideQuestionMode() {
        if isSideQuestionModeActive {
            exitSideQuestionMode()
        } else {
            guard selectedEntry != nil, !isViewingSubagentChild || voiceInputState.targetKey != nil else { return }
            isSideQuestionModeActive = true
            revealSideQuestions()
        }
    }

    public func exitSideQuestionMode() {
        isSideQuestionModeActive = false
        if rightInspectorTab == .btw { rightInspectorTab = .subagents }
    }

    public func setSideQuestionLayoutMode(_ mode: SideQuestionLayoutMode) {
        if sideQuestionLayoutMode != mode {
            state.sideQuestionLayoutMode = mode
            persistState()
        }
        if mode == .inline, rightInspectorTab == .btw {
            rightInspectorTab = .subagents
        }
        revealSideQuestions()
    }

    private func revealSideQuestions() {
        if effectiveSideQuestionLayout == .panel {
            rightInspectorTab = .btw
            setSubagentPanelVisible(true)
        } else if let entry = selectedEntry {
            let key = SideQuestionSessionKey(entry)
            if sideQuestionsBySession[key]?.turns.isEmpty == false {
                sideQuestionsBySession[key]?.isInlineCardVisible = true
            }
        }
    }

    public func dismissSideQuestionInlineCard() {
        guard let entry = selectedEntry else { return }
        sideQuestionsBySession[SideQuestionSessionKey(entry)]?.isInlineCardVisible = false
        exitSideQuestionMode()
    }

    public func setSideQuestionPanelDraft(_ draft: String) {
        guard let entry = selectedEntry else { return }
        sideQuestionsBySession[SideQuestionSessionKey(entry), default: .init()].panelDraft = draft
    }

    public func submitSideQuestionPanelDraft() async {
        guard let entry = selectedEntry, !isViewingSubagentChild, !sideQuestions.isRunning else { return }
        let key = SideQuestionSessionKey(entry)
        let draft = sideQuestions.panelDraft
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        sideQuestionsBySession[key]?.panelDraft = ""
        await submitSideQuestion(draft, for: entry)
    }

    public func submitSideQuestion(_ question: String) async {
        guard let entry = selectedEntry, !isViewingSubagentChild else { return }
        await submitSideQuestion(question, for: entry)
    }

    private func submitSideQuestion(_ question: String, for entry: SidebarEntry) async {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = SideQuestionSessionKey(entry)
        guard !text.isEmpty, sideQuestionsBySession[key]?.isRunning != true,
              let current = entriesByList[entry.kind]?[entry.key], current.sessionId == entry.sessionId else { return }
        let previous = sideQuestionsBySession[key]?.turns.compactMap { turn in
            turn.status == .complete ? SideQuestionPreviousTurn(question: turn.question, answer: turn.answer) : nil
        } ?? []
        let runId = UUID().uuidString
        sideQuestionsBySession[key, default: .init()].stopRequestError = nil
        sideQuestionsBySession[key, default: .init()].turns.append(SideQuestionTurn(id: runId, question: text))
        sideQuestionsBySession[key]?.isInlineCardVisible = true
        if selectedEntry.map(SideQuestionSessionKey.init) == key {
            revealSideQuestions()
        }
        guard current.isOnline, let activeId = current.activeSessionId else {
            failSideQuestion(key: key, runId: runId, message: "Connect to the session before asking a side question.")
            return
        }
        sideQuestionRunTargets[runId] = activeId
        let identity = LocalWorkIdentity(current)
        let beforeStart = currentTarget?.activeSessionId == activeId ? rebirthAttachedInstanceID : nil
        noteContinueWork(identity)
        if tracksSideQuestionWork {
            sideQuestionStartsInFlight[runId] = identity
            localSideQuestionStreams[runId] = identity
            localSideQuestionWork[runId] = ObservedWorker(identity, instanceID: nil)
        }
        defer {
            sideQuestionStartsInFlight.removeValue(forKey: runId)
            pruneRetainedSideQuestionAttachments()
        }
        do {
            let events = try await sender.startSideQuestion(activeSessionId: activeId, sideQuestionId: runId,
                                                            question: text, previousTurns: previous)
            if let owner = localSideQuestionWork[runId] {
                let unchangedInstance = currentTarget?.activeSessionId == activeId && rebirthAttachedInstanceID == beforeStart
                    ? beforeStart : nil
                localSideQuestionWork[runId] = ObservedWorker(owner.identity, instanceID: owner.instanceID ?? unchangedInstance)
            }
            Task { [weak self] in
                defer { self?.finishLocalSideQuestionStream(runId) }
                do {
                    for try await event in events {
                        guard event.id == runId else { continue }
                        self?.applySideQuestionEvent(event, for: key, identity: identity)
                    }
                    self?.failSideQuestion(key: key, runId: runId, message: "Side question stream closed unexpectedly.")
                } catch {
                    self?.failSideQuestion(key: key, runId: runId, message: String(describing: error))
                }
            }
        } catch {
            finishLocalSideQuestionStream(runId)
            if error is SideQuestionNotStarted { localSideQuestionWork.removeValue(forKey: runId) }
            failSideQuestion(key: key, runId: runId, message: String(describing: error))
        }
    }

    public func clearSideQuestions() async {
        guard let entry = selectedEntry else { return }
        let key = SideQuestionSessionKey(entry)
        let runId = sideQuestionsBySession[key]?.activeRunId
        // Clearing local history drops the UI route, not daemon-work evidence.
        let activeId = runId.flatMap { sideQuestionRunTargets.removeValue(forKey: $0) }
        sideQuestionsBySession[key]?.turns.removeAll()
        sideQuestionsBySession[key]?.isInlineCardVisible = false
        sideQuestionsBySession[key]?.stopRequestError = nil
        if let activeId, let runId {
            try? await sender.abortSideQuestion(activeSessionId: activeId, sideQuestionId: runId)
        }
    }

    public func abortSideQuestion() async {
        guard let entry = selectedEntry else { return }
        let key = SideQuestionSessionKey(entry)
        guard let runId = sideQuestionsBySession[key]?.activeRunId,
              let activeId = sideQuestionRunTargets[runId] else { return }
        let stopRequestError: String?
        do {
            try await sender.abortSideQuestion(activeSessionId: activeId, sideQuestionId: runId)
            stopRequestError = nil
        } catch {
            // A failed stop request says nothing about the daemon run: keep the turn
            // running, keep the abort target so Stop is retryable, and show a notice.
            stopRequestError = String(describing: error)
        }
        let resolvedKey = sideQuestionSessionKey(forRunId: runId, fallback: key)
        guard sideQuestionsBySession[resolvedKey]?.activeRunId == runId else { return }
        sideQuestionsBySession[resolvedKey]?.stopRequestError = stopRequestError
    }

    private func sideQuestionSessionKey(forRunId runId: String, fallback: SideQuestionSessionKey) -> SideQuestionSessionKey {
        if sideQuestionsBySession[fallback]?.activeRunId == runId {
            return fallback
        }
        return sideQuestionsBySession.first { $0.value.activeRunId == runId }?.key ?? fallback
    }

    // Local errors, including a closed stream, are not proof of daemon termination.
    private func failSideQuestion(key: SideQuestionSessionKey, runId: String, message: String) {
        let resolvedKey = sideQuestionSessionKey(forRunId: runId, fallback: key)
        guard let index = sideQuestionsBySession[resolvedKey]?.turns.indices.last,
              let turn = sideQuestionsBySession[resolvedKey]?.turns[index],
              turn.id == runId, turn.status == .running else { return }
        sideQuestionsBySession[resolvedKey]?.stopRequestError = nil
        let displayError = turn.answer.isEmpty ? message : "\(message) The side question finished in this view."
        sideQuestionsBySession[resolvedKey]?.turns[index] = SideQuestionTurn(
            id: runId, question: turn.question, answer: turn.answer, status: .error, errorMessage: displayError
        )
        sideQuestionRunTargets.removeValue(forKey: runId)
    }

    private func finishLocalSideQuestionStream(_ runID: String) {
        localSideQuestionStreams.removeValue(forKey: runID)
        settledLocalSideQuestionStreams.remove(runID)
    }

    private func applySideQuestionEvent(_ event: SideQuestionTurn, for key: SideQuestionSessionKey,
                                        identity: LocalWorkIdentity) {
        // A terminal event can arrive after Clear hid the thread, or after
        // an abort error was displayed. Retire the daemon evidence either way.
        // A list may retire the stamped local owner while an unbound main
        // echo of the same run still waits for this dedicated terminal.
        if tracksSideQuestionWork {
            if event.status != .running {
                settleSideQuestionWork(runID: event.id, identity: identity)
            } else if !settledLocalSideQuestionStreams.contains(event.id) {
                let owner = localSideQuestionWork[event.id]
                if owner == nil { noteContinueWork(identity) }
                localSideQuestionWork[event.id] = ObservedWorker(owner?.identity ?? identity, instanceID: owner?.instanceID)
            }
        }
        let resolvedKey = sideQuestionSessionKey(forRunId: event.id, fallback: key)
        guard let index = sideQuestionsBySession[resolvedKey]?.turns.indices.last,
              sideQuestionsBySession[resolvedKey]?.activeRunId == event.id else { return }
        if event.status == .running, let stopRequestError = event.errorMessage {
            sideQuestionsBySession[resolvedKey]?.stopRequestError = stopRequestError
            return
        }
        sideQuestionsBySession[resolvedKey]?.turns[index] = event
        if event.status != .running {
            sideQuestionRunTargets.removeValue(forKey: event.id)
            sideQuestionsBySession[resolvedKey]?.stopRequestError = nil
        }
    }

    private var tracksSideQuestionWork: Bool { rebirthEnabled || sender is any ContinueSessionSender }

    private func observeAttachedSideQuestion(_ frame: DaemonEventFrame, generation: UInt64) {
        guard tracksSideQuestionWork, let event = frame.sideQuestionTurn, !event.id.isEmpty else { return }
        let settlementRoute = rootAttachment?.generation == generation ? rootAttachment?.sideQuestionRoute : nil
        if event.status == .running {
            guard let route = settlementRoute ?? rootSideQuestionObservationRoute,
                  let evidence = Self.sideQuestionEvidence(frame, route: route) else { return }
            observeRunningSideQuestion(event.id, identity: evidence, generation: generation,
                                       transfersOwnership: settlementRoute != nil)
        } else {
            guard let settlementRoute,
                  let evidence = Self.sideQuestionEvidence(frame, route: settlementRoute) else { return }
            settleSideQuestionWork(runID: event.id, identity: evidence)
        }
    }

    private func observeRunningSideQuestion(
        _ runID: String, identity: LocalWorkIdentity, generation: UInt64, transfersOwnership: Bool
    ) {
        let compatible = attachedSideQuestionRuns.keys.filter {
            $0.runID == runID && Self.sameSideQuestionRoute($0.identity, identity)
        }
        // A socket that cannot settle a run must not take it away from one that can.
        if !transfersOwnership, !compatible.isEmpty {
            let exact = AttachedSideQuestionKey(identity: identity, runID: runID)
            if let key = compatible.contains(exact) ? exact : (compatible.count == 1 ? compatible.first : nil) {
                refreshAttachedSideQuestion(key, durableID: identity.durableID)
            }
            return
        }
        let stores = Set(compatible.compactMap(\.identity.durableID))
        // Preserve a known store on an unidentified echo, but do not join
        // observations from two conflicting known stores via an unknown ID.
        let store = identity.durableID ?? (stores.count == 1 ? stores.first : nil)
        let route = LocalWorkIdentity(durableID: store, liveID: identity.liveID)
        let key = AttachedSideQuestionKey(identity: route, runID: runID)
        let predecessors = stores.count > 1 ? compatible.filter { $0 == key } : compatible
        if predecessors.isEmpty { noteContinueWork(route) }
        for predecessor in predecessors { attachedSideQuestionRuns.removeValue(forKey: predecessor) }
        // The broadcast remains instance-unbound even across a transparent
        // same-live-ID replacement. Only observation ownership transfers.
        attachedSideQuestionRuns[key] = AttachedSideQuestionObservation(
            worker: ObservedWorker(route, instanceID: nil), generation: generation
        )
        if transfersOwnership { pruneRetainedSideQuestionAttachments() }
    }

    private func refreshAttachedSideQuestion(_ key: AttachedSideQuestionKey, durableID: String?) {
        guard let owner = attachedSideQuestionRuns[key] else { return }
        let identity = LocalWorkIdentity(durableID: owner.identity.durableID ?? durableID, liveID: owner.identity.liveID)
        let refined = AttachedSideQuestionKey(identity: identity, runID: key.runID)
        if refined != key {
            // Carry the existing listener's coverage, not the echo's generation.
            attachedSideQuestionRuns.removeValue(forKey: key)
            if retainedSideQuestionAttachments[owner.generation]?.attachedKeys.remove(key) != nil {
                retainedSideQuestionAttachments[owner.generation]?.attachedKeys.insert(refined)
            }
        }
        attachedSideQuestionRuns[refined] = AttachedSideQuestionObservation(
            worker: ObservedWorker(identity, instanceID: owner.worker.instanceID), generation: owner.generation
        )
    }

    private static func sideQuestionEvidence(_ frame: DaemonEventFrame, route: LocalWorkIdentity) -> LocalWorkIdentity? {
        let frameRoute = LocalWorkIdentity(durableID: frame.value["sessionId"]?.stringValue,
                                           liveID: frame.activeSessionId)
        guard sameSideQuestionRoute(frameRoute, route) else { return nil }
        // Preserve explicit frame evidence when the listener did not know the
        // store. Settlement then checks this union against each recorded route.
        return LocalWorkIdentity(durableID: route.durableID ?? frameRoute.durableID, liveID: route.liveID)
    }

    private func handleRetainedSideQuestionEvent(
        _ frame: DaemonEventFrame, retained: RetainedSideQuestionAttachment
    ) {
        let generation = retained.attachment.generation
        if frame.type == "daemon_closing"
            || Self.rootAttachmentTopologyChanged(frame, liveID: retained.route.liveID)
            || (frame.type == "session_closed" && frame.activeSessionId == retained.route.liveID) {
            // This socket alone cannot bind a close to a worker instance.
            closeRetainedSideQuestionAttachment(generation)
            return
        }
        if frame.type == "session_event", frame.activeSessionId == retained.route.liveID,
           let eventGeneration = frame.eventGeneration, !retained.eventGenerations.isEmpty,
           !retained.eventGenerations.contains(eventGeneration) {
            closeRetainedSideQuestionAttachment(generation)
            return
        }
        guard let event = frame.sideQuestionTurn, !event.id.isEmpty, event.status != .running,
              let evidence = Self.sideQuestionEvidence(frame, route: retained.route) else { return }
        settleSideQuestionWork(runID: event.id, identity: evidence, retained: retained)
    }

    // A run's terminal settles all stamps of the same route; process stamps
    // distinguish positive worker-stop proof, not notifications for one run.
    private static func sameSideQuestionRoute(_ lhs: LocalWorkIdentity, _ rhs: LocalWorkIdentity) -> Bool {
        lhs.liveID != nil && lhs.liveID == rhs.liveID
            && (lhs.durableID == nil || rhs.durableID == nil || lhs.durableID == rhs.durableID)
    }

    private func noteLocalSideQuestionSettlement(runID: String, identity: LocalWorkIdentity) {
        guard let stream = localSideQuestionStreams[runID],
              Self.sameSideQuestionRoute(stream, identity) else { return }
        settledLocalSideQuestionStreams.insert(runID)
    }

    private func settleSideQuestionWork(
        runID: String, identity: LocalWorkIdentity, retained: RetainedSideQuestionAttachment? = nil
    ) {
        // The dedicated stream can still drain an earlier running frame.
        if retained == nil || retained?.localIDs.contains(runID) == true {
            noteLocalSideQuestionSettlement(runID: runID, identity: identity)
            if let local = localSideQuestionWork[runID], Self.sameSideQuestionRoute(local.identity, identity) {
                localSideQuestionWork.removeValue(forKey: runID)
            }
        }
        attachedSideQuestionRuns = attachedSideQuestionRuns.filter { key, owner in
            guard key.runID == runID, Self.sameSideQuestionRoute(key.identity, identity) else { return true }
            guard let retained else { return false }
            return owner.generation != retained.attachment.generation || !retained.attachedKeys.contains(key)
        }
        pruneRetainedSideQuestionAttachments()
    }

    private func retainSideQuestionAttachment() -> Bool {
        guard connectionState == .attached, let attachment = rootAttachment,
              attachment.generation == attachGeneration, let route = attachment.sideQuestionRoute else { return false }
        let attachedKeys = Set(attachedSideQuestionRuns.compactMap { key, owner in
            owner.generation == attachment.generation ? key : nil
        })
        let localIDs = Set(localSideQuestionWork.compactMap { id, owner in
            Self.sameSideQuestionRoute(owner.identity, route) ? id : nil
        }).union(sideQuestionStartsInFlight.compactMap { id, identity in
            Self.sameSideQuestionRoute(identity, route) ? id : nil
        }).subtracting(retainedSideQuestionAttachments.values.flatMap(\.localIDs))
        guard !attachedKeys.isEmpty || !localIDs.isEmpty else { return false }
        retainedSideQuestionAttachments[attachment.generation] = RetainedSideQuestionAttachment(
            attachment: attachment, route: route, attachedKeys: attachedKeys, localIDs: localIDs,
            eventGenerations: rootGenerationRing
        )
        return true
    }

    private func pruneRetainedSideQuestionAttachments() {
        let settled = retainedSideQuestionAttachments.compactMap { generation, retained -> UInt64? in
            guard !retained.attachedKeys.contains(where: { attachedSideQuestionRuns[$0]?.generation == generation }),
                  !retained.localIDs.contains(where: {
                      localSideQuestionWork[$0] != nil || sideQuestionStartsInFlight[$0] != nil
                  }) else { return nil }
            return generation
        }
        for generation in settled { closeRetainedSideQuestionAttachment(generation) }
    }

    private func closeRetainedSideQuestionAttachment(_ generation: UInt64, detachTimeout: TimeInterval? = nil) {
        // Revoke delivery before invoking detach, which can itself call back.
        guard let retained = retainedSideQuestionAttachments.removeValue(forKey: generation) else { return }
        let handle = retained.attachment.handle
        if let detachTimeout { handle.detachBlocking(timeout: detachTimeout) }
        else { Task { await handle.detach() } }
    }

    // MARK: - Voice input actions (issue #115)

    public func toggleMultiClipVoiceMode() {
        isMultiClipVoiceMode.toggle()
    }

    public func setMultiClipVoiceMode(_ enabled: Bool) {
        isMultiClipVoiceMode = enabled
    }

    /// Unsent multi-clip voice drafts belonging strictly to the row's current
    /// durable session, in recording order.
    public func unsentVoiceClips(for key: String) -> [VoiceClipItem] {
        guard let entry = presentedEntry(forKey: key, in: visibleList) else { return [] }
        return unsentVoiceClips(for: entry)
    }

    private func unsentVoiceClips(for entry: SidebarEntry) -> [VoiceClipItem] {
        let clips = voiceClipsByKey[entry.key] ?? storedVoiceClips(for: entry)
        return clips
            .filter { $0.deliveryState == .unsent && $0.sessionId == entry.sessionId }
            .sorted { $0.timestamp < $1.timestamp }
    }

    public func readyUnsentVoiceClips(for key: String) -> [VoiceClipItem] {
        unsentVoiceClips(for: key).filter(\.isReadyToSend)
    }

    public func hasTranscribingUnsentVoiceClips(for key: String) -> Bool {
        unsentVoiceClips(for: key).contains(where: \.isTranscribing)
    }

    public func isSendingUnsentVoiceClips(for key: String) -> Bool {
        guard let entry = presentedEntry(forKey: key, in: visibleList) else { return false }
        return inFlightVoiceBatchSends[entry.sessionId] != nil
    }

    public func canDiscardVoiceClip(_ clipID: String) -> Bool {
        discardableVoiceClip(clipID) != nil
    }

    public func discardVoiceClip(_ clipID: String) {
        guard let clip = discardableVoiceClip(clipID) else { return }
        setVoiceClipDiscarded(clip, discarded: true)
    }

    public func canRestoreDiscardedVoiceClip(_ clipID: String) -> Bool {
        selectedVoiceClip(clipID)?.deliveryState == .discarded
    }

    public func restoreDiscardedVoiceClip(_ clipID: String) {
        guard let clip = selectedVoiceClip(clipID), clip.deliveryState == .discarded else { return }
        setVoiceClipDiscarded(clip, discarded: false)
    }

    private func selectedVoiceClip(_ clipID: String) -> VoiceClipItem? {
        guard !isViewingSubagentChild, !isInlineSideQuestionComposerActive, let entry = selectedEntry else {
            return nil
        }
        return voiceClipsByKey[entry.key]?.first { $0.id == clipID && $0.sessionId == entry.sessionId }
    }

    private func discardableVoiceClip(_ clipID: String) -> VoiceClipItem? {
        guard let clip = selectedVoiceClip(clipID), clip.isUnsent, !clip.isTranscribing,
            transcribingVoiceClips[clipID] == nil, let sessionId = clip.sessionId,
            (inFlightVoiceBatchSends[sessionId]?.clipIDs.contains(clipID) != true
                || guardedActions.values.contains { $0.token.facts.durableSessionId == sessionId
                    && !$0.token.isSettled && $0.expectedClips.contains(where: { $0.id == clipID }) })
        else { return nil }
        return clip
    }

    private func setVoiceClipDiscarded(_ clip: VoiceClipItem, discarded: Bool) {
        guard voiceClipStore.setDiscarded(discarded, clipID: clip.id) else {
            setVoiceInputError(VoiceInputError.discardStatusNotSaved)
            return
        }
        updateVoiceClip(clipID: clip.id) { $0.deliveryState = discarded ? .discarded : .unsent }
        if discarded {
            for action in Array(guardedActions.values) where action.expectedClips.contains(where: { $0.id == clip.id }) {
                refuseGuarded(action, .cancelled)
            }
        }
        if voiceInputError == VoiceInputError.discardStatusNotSaved.errorDescription
            || (discarded && voiceInputError == clip.transcriptionError)
        {
            clearVoiceInputError()
        }
    }

    public func canSendUnsentVoiceClips(for key: String) -> Bool {
        guard !isViewingSubagentChild,
            let entry = presentedEntry(forKey: key, in: visibleList)
        else { return false }
        guard inFlightVoiceBatchSends[entry.sessionId] == nil,
            !isSending(key),
            !isWaking(key)
        else { return false }
        let unsent = unsentVoiceClips(for: entry)
        guard !unsent.contains(where: \.isTranscribing) else { return false }
        return unsent.contains(where: \.isReadyToSend)
    }

    /// Explicitly sends all ready unsent multi-clip voice transcripts for the
    /// target session in recording order joined by blank lines (`\n\n`), issuing
    /// exactly one daemon `prompt`. Clips are marked `.sent` only when the
    /// daemon accepts the prompt; errors preserve all unsent clips and drafts.
    public func sendUnsentVoiceClips(for targetKey: String? = nil, mode: SendMode = .steer) async {
        await beginUnsentVoiceClipsSend(for: targetKey, mode: mode)?.value
    }

    @discardableResult
    public func beginUnsentVoiceClipsSend(for targetKey: String? = nil, mode: SendMode = .steer) -> Task<Void, Never>? {
        guard let key = targetKey ?? selectedKey, canSendUnsentVoiceClips(for: key),
              let target = presentedEntry(forKey: key, in: visibleList) else { return nil }
        let initialSessionId = target.sessionId

        let readyClips = unsentVoiceClips(for: target).filter(\.isReadyToSend)

        let clipIDs = Set(readyClips.map(\.id))
        let joinedTranscript = readyClips
            .compactMap { $0.transcript?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        guard !joinedTranscript.isEmpty else { return nil }
        let send = captureSend(target: target, text: joinedTranscript, mode: mode, clips: readyClips)
        if send.guarded == nil { noteContinueWork(LocalWorkIdentity(target)) }
        inFlightVoiceBatchSends[initialSessionId] = VoiceBatchSend(clipIDs: clipIDs, identity: LocalWorkIdentity(target))
        if selectedEntry?.listID == target.listID, selectedEntry?.sessionId == initialSessionId {
            voiceInputError = nil
        }
        return Task { await finishVoiceBatch(send, clipIDs: clipIDs) }
    }

    private func finishVoiceBatch(_ send: CapturedSend, clipIDs: Set<String>) async {
        let initialSessionId = send.target.sessionId
        defer {
            for (sessionKey, batch) in inFlightVoiceBatchSends where batch.clipIDs == clipIDs {
                inFlightVoiceBatchSends.removeValue(forKey: sessionKey)
            }
        }

        switch await runCapturedSend(send) {
        case .sent:
            for clipID in clipIDs {
                updateVoiceClip(clipID: clipID) {
                    $0.deliveryState = .sent
                    $0.transcriptionError = nil
                }
            }
            unpersistedAcceptedVoiceClipIDs.formUnion(clipIDs)
            persistAcceptedVoiceClips()
            if let selectedEntry, inFlightVoiceBatchSends[selectedEntry.sessionId]?.clipIDs == clipIDs,
                !unpersistedAcceptedVoiceClipIDs.isDisjoint(with: clipIDs)
            {
                setVoiceInputError(VoiceInputError.acceptedBatchNotSaved)
            }
        case .busy:
            if selectedEntry?.sessionId == initialSessionId {
                voiceInputError = VoiceInputError.sendBusy.errorDescription
            }
        case .targetMissing:
            if selectedEntry?.sessionId == initialSessionId {
                voiceInputError = VoiceInputError.targetMissing.errorDescription
            }
        case .failed:
            break
        }
    }

    public var canToggleVoiceRecording: Bool {
        if case .recording = voiceInputState { return true }
        guard let entry = selectedEntry, !isViewingSubagentChild else { return false }
        return !isSending(entry.key) && !isWaking(entry.key)
    }

    public func toggleVoiceRecording() async { beginToggleVoiceRecording() }

    public func beginToggleVoiceRecording() {
        if case .recording = voiceInputState {
            beginStopVoiceRecording()
        } else if canToggleVoiceRecording, let entry = selectedEntry {
            startVoiceRecording(for: entry)
        }
    }

    /// Starts recording the mic for one sidebar row (issue #115). Requires
    /// `state.voiceInput`; a missing config surfaces an actionable error
    /// instead of a silent no-op, and a second start while a recording or
    /// transcription is in flight is refused.
    public func startVoiceRecording(for entry: SidebarEntry) {
        guard voiceInputState == .idle else {
            voiceInputError = VoiceInputError.alreadyActive.errorDescription
            return
        }
        guard state.voiceInput != nil else {
            voiceInputError = VoiceInputError.notConfigured.errorDescription
            return
        }
        do {
            voiceAudioURL = try voiceRecorder.startRecording()
        } catch {
            setVoiceInputError(error)
            return
        }
        noteContinueWork(LocalWorkIdentity(entry))
        voiceTarget = entry
        voiceStartedFromSavedCopy = isShowingSavedTranscript(for: entry)
        voiceInputError = nil
        voiceInputState = .recording(targetKey: entry.key, startedAt: now())
        if !(entriesByList[entry.kind]?[entry.key] ?? entry).isOnline {
            startWake(list: entry.kind, key: entry.key)
        }
    }

    /// Discards the current recording (issue #115): stops the mic, deletes
    /// the temporary WAV, returns to idle — no transcription, no send.
    public func cancelVoiceRecording() {
        guard case .recording = voiceInputState else { return }
        voiceRecorder.cancelRecording()
        if let url = voiceAudioURL {
            try? FileManager.default.removeItem(at: url)
        }
        voiceTarget = nil
        voiceAudioURL = nil
        voiceInputState = .idle
    }

    /// Stops the current recording and shows it as a playable voice clip
    /// (issues #115, #127): the WAV is saved into the voice clip store, the
    /// clip appears in the chat right away, and the input bar returns to
    /// idle immediately. The clip shows progress while the transcript is
    /// generated and delivered to the recorded row. If either step fails,
    /// the playable clip stays available for retry.
    public func stopAndSendVoiceRecording() async { beginStopVoiceRecording() }

    public func beginStopVoiceRecording() {
        guard case .recording = voiceInputState, let target = voiceTarget else {
            return
        }
        let audioURL: URL
        do {
            audioURL = try voiceRecorder.stopRecording()
        } catch {
            voiceInputState = .idle
            voiceTarget = nil
            voiceAudioURL = nil
            setVoiceInputError(error)
            return
        }
        voiceAudioURL = audioURL

        // Stop fixes the route from the active mode, but the thread belongs to
        // the recording's original row, not the current selection.
        if isSideQuestionModeActive {
            transcribingSideQuestions[LocalWorkIdentity(target), default: 0] += 1
            voiceTarget = nil
            voiceAudioURL = nil
            voiceInputState = .idle
            voiceTranscriptionTasks.append(Task { [weak self] in
                defer { try? FileManager.default.removeItem(at: audioURL) }
                await self?.transcribeSideQuestion(audioURL: audioURL, target: target)
            })
            return
        }

        // Persist the WAV before exposing the playable clip. Protections
        // keep unfinished recordings available while applying the history cap.
        let deliveryState: VoiceClipDeliveryState = isMultiClipVoiceMode ? .unsent : .autoSend
        let saved: (clip: VoiceClipItem, evictedClipIDs: Set<String>)
        do {
            saved = try voiceClipStore.saveRecording(
                wavData: try Data(contentsOf: audioURL),
                targetKey: target.key,
                sessionId: target.sessionId,
                timestamp: now(),
                deliveryState: deliveryState,
                protecting: Set(transcribingVoiceClips.keys)
            )
        } catch {
            // The recording is never deleted when the clip store refuses it
            // (issue #340): it is moved into the clips directory (never left
            // in the temporary directory, where the deploy recording check
            // flags leftover capture files and open recordings) and the inline error
            // names where it lives. If even that move fails, the file stays
            // where the recorder left it — still named in the error.
            let keptAt = keepFailedRecording(at: audioURL)
            voiceInputState = .idle
            voiceTarget = nil
            voiceAudioURL = nil
            setVoiceInputError(
                VoiceInputError.clipNotSaved(
                    reason: error.localizedDescription, keptAt: keptAt
                )
            )
            return
        }
        try? FileManager.default.removeItem(at: audioURL)

        // The clip is visible at once (issue #127) and the state machine is
        // idle again; the projection merges the clip into the selected
        // row's items through `conversationItems`.
        voiceTarget = nil
        voiceAudioURL = nil
        voiceInputState = .idle
        removeEvictedVoiceClips(saved.evictedClipIDs)
        var clip = saved.clip
        clip.isTranscribing = true
        let current = currentBotOrSessionEntry(for: target).flatMap { $0.sessionId == target.sessionId ? $0 : nil }
        let guarded = deliveryState == .autoSend
            ? makeGuardedAction(for: current ?? target, force: voiceStartedFromSavedCopy, publishError: false) : nil
        launchVoiceTranscription(clip: clip, target: target, guarded: guarded)
        if entriesByList[target.kind]?[target.key]?.sessionId == target.sessionId {
            if voiceClipsByKey[target.key] != nil {
                voiceClipsByKey[target.key]?.append(clip)
                voiceClipsRevision &+= 1
            } else {
                loadVoiceClips(for: target)
            }
        }
        // If the recorded session is now open under another sidebar key,
        // reload that projection so it gets the newly saved clip as well.
        if let entry = selectedEntry, entry.sessionId == target.sessionId, entry.listID != target.listID {
            loadedVoiceClipSelection = nil
            syncVoiceClipsForSelection()
        }
    }

    /// Moves a recording whose clip-store save failed into the clips
    /// directory as `unsaved-<uuid>.wav` (issue #340), so the audio survives
    /// without an `index.json` entry. Returns the destination on success, or
    /// the original temporary location when the move itself fails.
    private func keepFailedRecording(at audioURL: URL) -> URL {
        let clipsDirectory = voiceClipStore.clipsDirectory
        let destination = clipsDirectory.appendingPathComponent("unsaved-\(UUID().uuidString).wav")
        do {
            try FileManager.default.createDirectory(
                at: clipsDirectory, withIntermediateDirectories: true
            )
            try FileManager.default.moveItem(at: audioURL, to: destination)
            return destination
        } catch {
            return audioURL
        }
    }

    /// Awaits every pending voice transcription task (issue #127), oldest
    /// first. Tests call this to verify the post-transcription state —
    /// clip durations, delivered transcripts, surfaced errors — without
    /// flaky sleeping on the background tasks.
    public func awaitPendingVoiceTranscriptions() async {
        var next = 0
        while next < voiceTranscriptionTasks.count {
            let task = voiceTranscriptionTasks[next]
            next += 1
            _ = await task.value
        }
    }

    /// Retries a clip from the selected row or an explicitly supplied row.
    public func retryVoiceClip(_ clipID: String, for targetKey: String? = nil) {
        guard !isViewingSubagentChild,
            let key = targetKey ?? selectedKey,
            transcribingVoiceClips[clipID] == nil,
            let clip = voiceClipsByKey[key]?.first(where: { $0.id == clipID }),
            clip.canRetryTranscription
        else { return }

        let target = presentedEntry(forKey: key, in: visibleList)
            ?? SidebarListKind.allCases.lazy.compactMap { self.entriesByList[$0]?[key] }.first
        guard let target, clip.sessionId == nil || clip.sessionId == target.sessionId else { return }
        guard FileManager.default.fileExists(atPath: clip.audioURL.path) else {
            recordVoiceClipFailure("Audio file is no longer available", clipID: clipID, target: target)
            return
        }

        if selectedEntry?.listID == target.listID, selectedEntry?.sessionId == target.sessionId {
            voiceInputError = nil
        }
        unsavedVoiceTranscriptIDs.remove(clipID)
        var retry = clip
        retry.isTranscribing = true
        retry.transcriptionError = nil
        updateVoiceClip(clipID: clipID) { $0 = retry }
        let guarded = retry.deliveryState == .autoSend ? makeGuardedAction(for: target, publishError: false) : nil
        launchVoiceTranscription(clip: retry, target: target, guarded: guarded)
    }

    private func currentBotOrSessionEntry(for target: SidebarEntry) -> SidebarEntry? {
        if let exact = entriesByList[target.kind]?[target.key] {
            return exact
        }
        if target.kind.isBotList {
            for list in SidebarListKind.botLists where list != target.kind {
                if let moved = entriesByList[list]?[target.key] {
                    return moved
                }
            }
        }
        return nil
    }

    private func resolveLiveSideQuestionTarget(for target: SidebarEntry) -> SidebarEntry? {
        if let current = currentBotOrSessionEntry(for: target), current.sessionId == target.sessionId {
            return current
        }
        if target.kind == .sessions, let liveId = target.activeSessionId {
            return entriesByList[.sessions]?.values.first { $0.activeSessionId == liveId }
        }
        if target.kind.isBotList {
            let matches = activeBots.filter { $0.sessionId == target.sessionId }
            if matches.count == 1 { return matches.first }
        }
        return nil
    }

    private func transcribeSideQuestion(audioURL: URL, target: SidebarEntry) async {
        defer {
            let identity = LocalWorkIdentity(target)
            let remaining = transcribingSideQuestions[identity, default: 1] - 1
            transcribingSideQuestions[identity] = remaining > 0 ? remaining : nil
        }
        do {
            try Task.checkCancellation()
            guard let config = state.voiceInput else { throw VoiceInputError.notConfigured }
            let transcript = try await voiceTranscriber.transcribe(audioURL: audioURL, config: config)
            try Task.checkCancellation()
            let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw VoiceInputError.emptyTranscription }
            let wakeRow = resolveLiveSideQuestionTarget(for: target)?.listID ?? target.listID
            if let wake = activeWakeTasks[wakeRow] { await wake.task.value }
            try Task.checkCancellation()
            guard let resolvedTarget = resolveLiveSideQuestionTarget(for: target) else {
                throw VoiceInputError.targetMissing
            }
            guard sideQuestionsBySession[SideQuestionSessionKey(resolvedTarget)]?.isRunning != true else {
                throw VoiceInputError.sendBusy
            }
            await submitSideQuestion(text, for: resolvedTarget)
        } catch is CancellationError {
            return
        } catch {
            let resolvedKey = resolveLiveSideQuestionTarget(for: target).map(SideQuestionSessionKey.init)
                ?? SideQuestionSessionKey(target)
            if selectedEntry.map(SideQuestionSessionKey.init) == resolvedKey {
                setVoiceInputError(error)
            }
        }
    }

    private func launchVoiceTranscription(clip: VoiceClipItem, target: SidebarEntry, guarded: GuardedAction?) {
        noteContinueWork(LocalWorkIdentity(target))
        transcribingVoiceClips[clip.id] = VoiceTranscriptionAttempt(target: target, clip: clip, guarded: guarded)
        voiceTranscriptionTasks.append(
            Task { [weak self] in
                await self?.transcribeAndDeliver(clip: clip)
            }
        )
    }

    private func transcribeAndDeliver(clip: VoiceClipItem) async {
        let guarded = transcribingVoiceClips[clip.id]?.guarded
        defer {
            if let guarded, !guarded.token.isSettled { refuseGuarded(guarded, .cancelled) }
            updateVoiceClip(clipID: clip.id) { $0.isTranscribing = false }
            transcribingVoiceClips.removeValue(forKey: clip.id)
        }
        let startedAt = now()
        var elapsed: TimeInterval?
        do {
            guard let config = state.voiceInput else {
                throw VoiceInputError.notConfigured
            }
            let transcript = try await voiceTranscriber.transcribe(audioURL: clip.audioURL, config: config)
            let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                throw VoiceInputError.emptyTranscription
            }
            let duration = now().timeIntervalSince(startedAt)
            elapsed = duration
            if clip.deliveryState == .unsent {
                // Only offer a draft for Send once its transcript is durable.
                guard voiceClipStore.updateUnsentTranscript(
                    clipID: clip.id, transcript: text, duration: duration
                ) else {
                    unsavedVoiceTranscriptIDs.insert(clip.id)
                    throw VoiceInputError.transcriptNotSaved
                }
                updateVoiceClip(clipID: clip.id) {
                    $0.transcript = text
                    $0.transcriptionDuration = duration
                    $0.transcriptionError = nil
                }
                return
            }
            if guarded == nil, let row = transcribingVoiceClips[clip.id]?.target.listID, let wake = activeWakeTasks[row] {
                await wake.task.value
            }
            // A reborn bot can reuse the row key, but must not receive a
            // transcript recorded for the previous session.
            guard let target = transcribingVoiceClips[clip.id]?.target,
                  guarded != nil || entriesByList[target.kind]?[target.key]?.sessionId == target.sessionId else {
                throw VoiceInputError.targetMissing
            }
            let captured = CapturedSend(target: target, text: text, mode: .steer, originalDraft: nil, guarded: guarded)
            switch await deliverMessage(text, mode: .steer, list: target.kind, key: target.key,
                                        draftToRestoreOnFailure: nil, publishSendError: false, captured: captured) {
            case .sent:
                updateVoiceClip(clipID: clip.id) {
                    $0.transcriptionDuration = duration
                    $0.transcriptionError = nil
                    $0.deliveryState = .sent
                }
                if !voiceClipStore.updateTranscriptionDuration(clipID: clip.id, duration: duration) {
                    unpersistedAcceptedVoiceClipIDs.insert(clip.id)
                }
                persistAcceptedVoiceClips()
                if unpersistedAcceptedVoiceClipIDs.contains(clip.id),
                    let target = transcribingVoiceClips[clip.id]?.target,
                    selectedEntry?.sessionId == target.sessionId
                {
                    setVoiceInputError(VoiceInputError.acceptedBatchNotSaved)
                }
            case .busy:
                throw VoiceInputError.sendBusy
            case .targetMissing:
                throw VoiceInputError.targetMissing
            case .failed(let error):
                recordVoiceClipFailure(
                    "Could not deliver transcript: \(error)",
                    clipID: clip.id, target: transcribingVoiceClips[clip.id]?.target, duration: elapsed
                )
            }
        } catch {
            recordVoiceClipFailure(
                voiceInputErrorMessage(error), clipID: clip.id,
                target: transcribingVoiceClips[clip.id]?.target, duration: elapsed
            )
        }
    }

    private func recordVoiceClipFailure(
        _ error: String, clipID: String, target: SidebarEntry?, duration: TimeInterval? = nil
    ) {
        if let target, selectedEntry?.listID == target.listID, selectedEntry?.sessionId == target.sessionId {
            voiceInputError = error
        }
        updateVoiceClip(clipID: clipID) {
            $0.transcriptionError = error
            if let duration { $0.transcriptionDuration = duration }
        }
        voiceClipStore.updateTranscriptionError(clipID: clipID, error: error, duration: duration)
    }

    /// Updates one in-memory clip (issue #127) and bumps the revision so
    /// the merged transcript re-renders.
    private func updateVoiceClip(clipID: String, mutate: (inout VoiceClipItem) -> Void) {
        if var active = transcribingVoiceClips[clipID] {
            mutate(&active.clip)
            transcribingVoiceClips[clipID] = active
        }
        for key in Array(voiceClipsByKey.keys) {
            guard var clips = voiceClipsByKey[key],
                let position = clips.firstIndex(where: { $0.id == clipID })
            else { continue }
            mutate(&clips[position])
            voiceClipsByKey[key] = clips
            voiceClipsRevision &+= 1
        }
    }

    private func removeEvictedVoiceClips(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        for key in Array(voiceClipsByKey.keys) {
            voiceClipsByKey[key]?.removeAll { ids.contains($0.id) }
        }
        voiceClipsRevision &+= 1
    }

    /// Retry only the local index write. A clip that the daemon accepted
    /// must not become eligible for another prompt in this process.
    private func persistAcceptedVoiceClips() {
        guard !unpersistedAcceptedVoiceClipIDs.isEmpty,
            voiceClipStore.markClipsSent(clipIDs: unpersistedAcceptedVoiceClipIDs)
        else { return }
        unpersistedAcceptedVoiceClipIDs.removeAll()
    }

    private func storedVoiceClips(for entry: SidebarEntry) -> [VoiceClipItem] {
        voiceClipStore.clips(forKey: entry.key, sessionId: entry.sessionId).map { clip in
            var projected = clip
            if let active = transcribingVoiceClips[clip.id], active.target.sessionId == entry.sessionId {
                projected = active.clip
            }
            if unpersistedAcceptedVoiceClipIDs.contains(clip.id) {
                projected.deliveryState = .sent
                projected.transcriptionError = nil
            } else if unsavedVoiceTranscriptIDs.contains(clip.id) {
                projected.transcriptionError = VoiceInputError.transcriptNotSaved.errorDescription
            }
            return projected
        }
    }

    /// Loads the selected row's clips when its row or durable session changes.
    private func syncVoiceClipsForSelection() {
        let entry = selectedEntry
        let selection = entry.map { VoiceClipSelection(row: $0.listID, sessionId: $0.sessionId) }
        guard selection != loadedVoiceClipSelection else { return }
        voiceInputError = nil
        loadedVoiceClipSelection = selection
        guard let entry else { return }
        persistAcceptedVoiceClips()
        loadVoiceClips(for: entry)
        let clips = voiceClipsByKey[entry.key] ?? []
        if clips.contains(where: { unpersistedAcceptedVoiceClipIDs.contains($0.id) }) {
            setVoiceInputError(VoiceInputError.acceptedBatchNotSaved)
        } else if clips.contains(where: { $0.isUnsent && unsavedVoiceTranscriptIDs.contains($0.id) }) {
            setVoiceInputError(VoiceInputError.transcriptNotSaved)
        }
    }

    private func loadVoiceClips(for entry: SidebarEntry) {
        voiceClipsByKey[entry.key] = storedVoiceClips(for: entry)
        voiceClipsRevision &+= 1
    }

    private func rekeyProvisionalVoiceClips(from old: SidebarEntry, to confirmed: SidebarEntry) {
        if voiceTarget?.listID == old.listID, voiceTarget?.sessionId == old.sessionId {
            voiceTarget = confirmed
            if case let .recording(_, startedAt) = voiceInputState {
                voiceInputState = .recording(targetKey: confirmed.key, startedAt: startedAt)
            }
        }
        for (id, var attempt) in transcribingVoiceClips
            where attempt.target.listID == old.listID && attempt.target.sessionId == old.sessionId
        {
            attempt.target = confirmed
            attempt.clip.sessionId = confirmed.sessionId
            transcribingVoiceClips[id] = attempt
        }
        if var batch = inFlightVoiceBatchSends.removeValue(forKey: old.sessionId) {
            batch.identity = LocalWorkIdentity(confirmed)
            inFlightVoiceBatchSends[confirmed.sessionId] = batch
        }
        try? voiceClipStore.rekeyProvisionalSession(from: old.key, to: confirmed.sessionId)
        if voiceClipsByKey.removeValue(forKey: old.key) != nil,
            selectedKeys[.sessions] != old.key || visibleList != .sessions
        {
            loadVoiceClips(for: confirmed)
        }
    }

    /// Clears the inline voice input error (issue #115).
    public func clearVoiceInputError() {
        voiceInputError = nil
    }

    /// Surfaces a voice input error as user-facing text (issue #115): a
    /// `VoiceInputError` renders its `errorDescription`, anything else its
    /// plain description.
    private func setVoiceInputError(_ error: Error) {
        voiceInputError = voiceInputErrorMessage(error)
    }

    private func voiceInputErrorMessage(_ error: Error) -> String {
        (error as? VoiceInputError)?.errorDescription ?? String(describing: error)
    }

    /// The one wake implementation, shared by send-on-offline (requirements/system/waking.md), the
    /// selection dwell and its Retry (#83): open the entry's saved session
    /// through the daemon (`create` with the session file — the daemon list
    /// row's `sessionFile` for sessions, the transcript path for bots), record the
    /// live id in the roster overlay so the row turns online until the next
    /// refresh confirms it, and — when the row is selected — attach to the
    /// woken session so history loads and live events arrive (a send needs the
    /// history first for exact pending-bubble reconciliation; the dwell wake
    /// attaches like a send-wake). Returns the live `activeSessionId`.
    private func wake(entry: SidebarEntry, mayInstall: () -> Bool = { true }, waitForAttach: Bool = true,
                      onOpened: (String) -> Void = { _ in }) async throws -> String {
        // The coordinator opens the saved session and records the roster
        // overlay state; the view model applies it to its fresh row and
        // attaches when the row is selected.
        let wokenId = try await openTimedWake(entry, mayInstall: mayInstall)
        guard mayInstall() else { throw CancellationError() }
        onOpened(wokenId)
        noteGuardedOpen(wokenId, durableID: entry.durableSessionId)
        // A roster refresh may have updated, moved across bot tabs, or replaced
        // the row while the open was in flight. Apply the live ID only to the same session.
        guard let current = currentBotOrSessionEntry(for: entry), current.sessionId == entry.sessionId else {
            throw CancellationError()
        }
        if current.listID != entry.listID {
            wakeCoordinator.rekey(from: entry.listID, to: current.listID)
        }
        let currentList = current.kind
        let currentKey = current.key
        entriesByList[currentList]?[currentKey] = current.withLiveState(
            activeSessionId: wokenId,
            isOnline: true,
            isWorking: false,
            lastActivityAt: current.lastActivityAt ?? now()
        )
        recomputeSections(currentList)
        if selectedEntry?.listID == current.listID {
            guard waitForAttach else {
                syncAttachmentForSelection(forceReconnect: false, trigger: .wake)
                return wokenId
            }
            await attachForWake(
                list: currentList,
                key: currentKey,
                sessionId: entry.sessionId,
                activeSessionId: wokenId,
                durableSessionId: entry.durableSessionId
            )
            // Attaching also suspends; a send must not use an old live ID
            // if the row changed while its transcript was loading.
            guard currentBotOrSessionEntry(for: current)?.sessionId == entry.sessionId else {
                throw CancellationError()
            }
        }
        return wokenId
    }

    /// Wake the visible list's offline row `key` at once (issue #83): the
    /// dwell's single fire path and the conversation area's Retry button. It
    /// starts the session's worker through the daemon without sending
    /// anything and without changing the selection; while waking a second
    /// wake is ignored. On success the row turns online on the immediate
    /// roster refresh; a selected row attaches to the woken session as after
    /// a send-wake. A failure shows its error in the conversation area until
    /// the user retries or reselects the row.
    public func wake(_ key: String) async {
        guard let entry = presentedEntry(forKey: key, in: visibleList) else { return }
        await wake(list: entry.kind, key: entry.key)
    }

    private func wake(list: SidebarListKind, key: String) async {
        await startWake(list: list, key: key)?.value
    }

    /// Register the wake before returning to the mic action so even an
    /// immediate stop can find it, and cancel the selection dwell now.
    @discardableResult
    private func startWake(list: SidebarListKind, key: String) -> Task<Void, Never>? {
        let id = SidebarEntryID(list, key)
        guard let entry = entriesByList[list]?[key], !entry.isOnline,
            !sendingEntries.contains(id), wakeCoordinator.beginWake(id)
        else { return nil }

        let token = UUID()
        noteContinueWork(LocalWorkIdentity(entry))
        standaloneWakeTargets[token] = LocalWorkIdentity(entry)
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.standaloneWakeTargets.removeValue(forKey: token)
                let currentID = self.activeWakeTasks.first { $0.value.token == token }?.key ?? id
                if self.activeWakeTasks[currentID]?.token == token {
                    self.activeWakeTasks.removeValue(forKey: currentID)
                    self.wakeCoordinator.endWake(currentID)
                }
            }
            do {
                _ = try await self.wake(entry: entry, onOpened: { liveID in
                    self.standaloneWakeTargets[token] = LocalWorkIdentity(durableID: entry.durableSessionId, liveID: liveID)
                })
                Task { [weak self] in
                    await self?.refreshNow()
                }
            } catch {
                self.refuseGuarded(.attachFailed) {
                    $0.token.facts.durableSessionId == entry.durableSessionId && $0.openedLiveID == nil
                }
                if let current = self.currentBotOrSessionEntry(for: entry),
                    current.sessionId == entry.sessionId
                {
                    self.wakeCoordinator.recordFailure(current.listID, message: String(describing: error))
                }
                // Otherwise the row disappeared or was replaced; its wake no longer applies.
            }
        }
        activeWakeTasks[id] = (token, entry.sessionId, task)
        return task
    }


    /// Move a wake with its row's key. If both keys have a wake, the one for the row's current
    /// session keeps the row; the other still runs but no longer owns the row's waking state.
    private func moveActiveWake(from old: SidebarEntryID, to new: SidebarEntryID, rowSessionId: String?) {
        guard let moved = activeWakeTasks.removeValue(forKey: old) else { return }
        if let held = activeWakeTasks[new], held.sessionId == rowSessionId { return }
        activeWakeTasks[new] = moved
    }

    // MARK: - Retire / Archive (issue #99)

    /// The archive Undo banner (issue #99): the archived session whose Undo
    /// button is showing.
    public struct ArchivedUndoBanner: Equatable, Sendable {
        public let key: String
        public let name: String
    }

    /// Archived sessions in `archivedSessionKeys` order (most recent first,
    /// issue #99): the Archived footer's rows. A key without a known roster
    /// row (the daemon stopped listing it) falls back to a bare row named by
    /// its key, so Restore is always offered.
    public var archivedSessions: [SidebarEntry] {
        state.archivedSessionKeys.map { key in
            archivedEntries[key] ?? SidebarEntry(
                kind: .sessions,
                key: key,
                sessionId: key,
                isOnline: false
            )
        }
    }

    private func retireBotEntry(named name: String) -> SidebarEntry? {
        SidebarListKind.botLists.lazy.compactMap { self.entriesByList[$0]?[name] }.first
    }

    private func retireBlockedByRebirth(sessionId: String) -> Bool {
        switch rebirthOperations[sessionId]?.phase {
        case .dispatched, .requested, .deliveryUnknown: true
        default: false
        }
    }

    /// Open the Retire confirmation for the visible Bots row `key`
    /// (the archivebox button or "Retire Bot…" menu item, issue #99).
    public func requestRetireBot(_ key: String) {
        guard let entry = retireBotEntry(named: key), let sessionId = entry.durableSessionId,
              !retiringBotSessionIDs.contains(sessionId), !retireBlockedByRebirth(sessionId: sessionId)
        else { return }
        noteContinueWork(LocalWorkIdentity(entry))
        pendingRetireBot = entry
    }

    /// Dismiss the Retire confirmation without changing anything.
    public func cancelRetireBot() {
        pendingRetireBot = nil
    }

    /// Claim the confirmed bot's durable session before dismissing the dialog
    /// or yielding, so a competing request for that session cannot pass.
    @discardableResult
    public func beginRetireBot(_ bot: SidebarEntry?) -> Task<Void, Never>? {
        guard let bot, pendingRetireBot == bot else { return nil }
        defer { pendingRetireBot = nil }
        guard let sessionId = bot.durableSessionId,
              retireBotEntry(named: bot.key)?.durableSessionId == sessionId,
              !retiringBotSessionIDs.contains(sessionId), !retireBlockedByRebirth(sessionId: sessionId)
        else { return nil }
        guard let fleetStore else {
            lifecycleNotice = .error("Retire is unavailable (no fleet.json writer)")
            return nil
        }
        retiringBotSessionIDs.insert(sessionId)
        transcriptCache?.noteArchiveOrRetireStarted(durableSessionId: sessionId)
        refuseGuarded(.retire) { $0.token.facts.durableSessionId == sessionId }
        noteContinueRootStop(durableID: sessionId, liveID: bot.activeSessionId)
        if let rebirth = rebirthOperations[sessionId], rebirth.phase == .requesting {
            rebirthOperations[sessionId]?.phase = .notSent
            forgetRebirthPendingSend(rebirth.token)
        }
        return Task { [weak self] in
            guard let self else { return }
            defer {
                self.retiringBotSessionIDs.remove(sessionId)
                self.transcriptCache?.noteArchiveOrRetireFinished(durableSessionId: sessionId)
            }
            let target = await self.rosterService.retireWorkerTarget(sessionId: sessionId)
            do {
                try fleetStore.verifyRetireTarget(named: bot.key, sessionId: sessionId)
                let stopVerified = await self.stopRetiringBot(target)
                try fleetStore.retireBot(named: bot.key, sessionId: sessionId, at: self.now())
                self.removeSavedTranscript(durableID: sessionId)
                if !stopVerified {
                    self.lifecycleNotice = .unverifiedRetireStop(sessionId: sessionId, botName: bot.displayName)
                } else if case .unverifiedRetireStop(sessionId: sessionId, botName: _) = self.lifecycleNotice {
                    self.lifecycleNotice = nil
                }
            } catch {
                self.lifecycleNotice = .error(String(describing: error))
                return
            }
            await self.refreshNow()
        }
    }

    /// Async convenience for callers that need to wait for the roster refresh.
    public func confirmRetireBot(_ bot: SidebarEntry?) async {
        await beginRetireBot(bot)?.value
    }

    /// Reinstate the original bot selected in the Retired footer by durable
    /// session ID (issues #99, #480).
    public func reinstateBot(_ bot: FleetEntry) async {
        guard let fleetStore else {
            lifecycleNotice = .error("Reinstate is unavailable (no fleet.json writer)")
            return
        }
        do {
            try fleetStore.reinstateBot(named: bot.name, sessionId: bot.sessionId)
        } catch FleetStoreError.botNotFound(_), FleetStoreError.botChanged(_) {
            lifecycleNotice = .error("The retired roster identity for \(bot.name) changed; reinstatement cancelled")
            return
        } catch {
            lifecycleNotice = .error(String(describing: error))
            return
        }
        await refreshNow()
    }

    /// Archive the ordinary session row `key` at once — no confirmation
    /// (issue #99): stop the live worker (best-effort `kill`), hide the row
    /// from the active list by recording its key in `state.json`, and show
    /// the 5-second Undo banner.
    public func archiveSession(_ key: String) async {
        let id = SidebarEntryID(.sessions, key)
        guard let entry = entriesByList[.sessions]?[key] else { return }
        let durableID = entry.durableSessionId
        let liveID = entry.isOnline ? entry.activeSessionId : nil
        if let durableID, archivingSessionIDs.contains(durableID) { return }
        if let liveID, archivingLiveIDs.contains(liveID) { return }
        if let durableID {
            archivingSessionIDs.insert(durableID)
            transcriptCache?.noteArchiveOrRetireStarted(durableSessionId: durableID)
            refuseGuarded(.archive) { $0.token.facts.durableSessionId == durableID }
        }
        if let liveID { archivingLiveIDs.insert(liveID) }
        noteContinueRootStop(durableID: durableID, liveID: liveID)
        defer {
            if let durableID {
                archivingSessionIDs.remove(durableID)
                transcriptCache?.noteArchiveOrRetireFinished(durableSessionId: durableID)
            }
            if let liveID { archivingLiveIDs.remove(liveID) }
        }
        await stopWorkerIfOnline(entry)
        if !state.archivedSessionKeys.contains(key) {
            state.archivedSessionKeys.insert(key, at: 0)
        }
        // The row leaves the active list now; its draft and pending bubbles
        // die with it (a Restore starts fresh).
        if let durableID { removeSavedTranscript(durableID: durableID) }
        let previousSelection = selectedEntry?.listID
        archivedEntries[key] = entry
        entriesByList[.sessions]?.removeValue(forKey: key)
        provisionalSessions.removeValue(forKey: key)
        draftsByEntry.removeValue(forKey: id)
        pendingMessagesByEntry.removeValue(forKey: id)
        sendErrorByEntry.removeValue(forKey: id)
        recomputeSections(.sessions)
        _ = resolveSelection(.sessions)
        _ = resolveSelection(.bots)
        persistState()
        syncRepairedSelection(previous: previousSelection)
        await refreshNow()
        showUndoBanner(for: entry)
    }

    /// Undo the banner's archive within its 5 s window (issue #99): the key
    /// leaves `archivedSessionKeys` and the row returns with the next refresh.
    public func undoArchiveSession() {
        guard let banner = undoBanner else { return }
        restoreArchivedSession(banner.key)
    }

    /// Restore an archived session from the Archived footer (issue #99).
    public func restoreArchivedSession(_ key: String) {
        undoBannerTask?.cancel()
        undoBannerTask = nil
        undoBanner = nil
        guard state.archivedSessionKeys.contains(key) else { return }
        state.archivedSessionKeys.removeAll { $0 == key }
        archivedEntries.removeValue(forKey: key)
        persistState()
        Task { [weak self] in
            await self?.refreshNow()
        }
    }

    /// Dismiss the lifecycle error line (issue #99).
    public func dismissLifecycleError() {
        lifecycleNotice = nil
    }

    private func stopRetiringBot(_ target: RetireWorkerTarget) async -> Bool {
        switch target {
        case .offline:
            return true
        case .unverified:
            return false
        case let .live(id):
            guard let killer else { return false }
            noteContinueRootStop(durableID: nil, liveID: id)
            do {
                try await killer.kill(activeSessionId: id)
                return true
            } catch let DaemonClient.ClientError.daemonRefusal(command, reason) {
                return command == "kill" && (reason == "Unknown active session: \(id)"
                    || reason == "no such session: \(id)" || reason == "no such session")
            } catch {
                return false
            }
        }
    }

    /// Stop `entry`'s live worker with the daemon `kill` (issue #99). The
    /// kill is best-effort: the row may have gone offline since the roster
    /// refresh, and an already-stopped worker is exactly the goal — so any
    /// error is ignored and the flow continues.
    private func stopWorkerIfOnline(_ entry: SidebarEntry) async {
        guard entry.isOnline, let activeId = entry.activeSessionId, let killer else { return }
        noteContinueRootStop(durableID: entry.durableSessionId, liveID: activeId)
        try? await killer.kill(activeSessionId: activeId)
    }

    private func showUndoBanner(for entry: SidebarEntry) {
        undoBanner = ArchivedUndoBanner(key: entry.key, name: entry.displayName)
        let duration = undoBannerDuration
        undoBannerTask?.cancel()
        undoBannerTask = Task { [weak self] in
            let nanoseconds = UInt64(max(0, duration) * 1_000_000_000)
            if nanoseconds > 0 {
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
            guard !Task.isCancelled else { return }
            self?.undoBanner = nil
        }
    }

    // MARK: - Status-line actions (issue #38)

    /// A model switch awaiting confirmation (issue #89). Only staged when the
    /// target model's context window is smaller than the session's current
    /// context: the warning dialog shows both sizes, and no `set_model` is
    /// sent until the user confirms. Every other switch sends immediately.
    public struct PendingModelSwitch: Equatable, Sendable {
        /// The entry's display name (bot or session).
        public let entryName: String
        /// The model the entry runs now, if known.
        public let fromModelName: String?
        /// The model the user picked.
        public let toModel: AvailableModel
        /// The session's current context size in tokens, when known.
        public let contextTokens: Int?
        /// The target model's context window in tokens, when known.
        public let targetContextWindow: Int?

        public init(
            entryName: String,
            fromModelName: String?,
            toModel: AvailableModel,
            contextTokens: Int? = nil,
            targetContextWindow: Int? = nil
        ) {
            self.entryName = entryName
            self.fromModelName = fromModelName
            self.toModel = toModel
            self.contextTokens = contextTokens
            self.targetContextWindow = targetContextWindow
        }
    }

    /// The thinking levels the model menu may offer for the selected entry:
    /// use the switch response or attach snapshot when available, then fall
    /// back to `off` for `reasoning: false` models or every level.
    public var supportedThinkingLevels: [ThinkingLevel] {
        ThinkingLevelMenu.supportedLevels(
            availableThinkingLevels: reportedThinkingLevels,
            modelReasoning: selectedEntry?.status?.modelReasoning
        )
    }

    private struct ModelIdentity: Equatable {
        let id: String
        let provider: String?

        init(id: String, provider: String?) {
            self.id = id
            self.provider = provider
        }

        init?(_ status: SessionStatus?) {
            guard let id = status?.modelId else { return nil }
            self.init(id: id, provider: status?.modelProvider)
        }
    }

    private func beginExplicitSettingsWrite(_ activeID: String) {
        noteContinueWork(LocalWorkIdentity(durableID: nil, liveID: activeID))
        explicitSettingsWrites[activeID, default: 0] += 1
        if rebirthEnabled { rebirthSettingsRevision[activeID, default: 0] &+= 1 }
    }

    private func endExplicitSettingsWrite(_ activeID: String) {
        guard let count = explicitSettingsWrites[activeID] else { return }
        explicitSettingsWrites[activeID] = count == 1 ? nil : count - 1
        for action in guardedActions.values where action.token.currentAttachment?.liveSessionId == activeID {
            action.noteProgress()
        }
    }

    private func noteSendSettingsPick(_ entry: SidebarEntry) {
        guard let durableID = entry.durableSessionId else { return }
        sendSettingsRevisions[durableID, default: 0] &+= 1
        refuseGuarded(.settingsChanged) { $0.token.facts.durableSessionId == durableID }
    }

    private func writeThinkingLevel(_ level: ThinkingLevel, activeId: String,
                                    using statusController: any SessionStatusController) async {
        do {
            try await statusController.setThinkingLevel(activeSessionId: activeId, level: level.rawValue)
            await refreshNow()
        } catch {
            statusActionError = String(describing: error)
        }
    }

    public var thinkingDisplay: ThinkingLevelDisplay {
        ThinkingLevelDisplay.resolve(
            supportedLevels: supportedThinkingLevels,
            currentLevel: selectedEntry?.status?.thinkingLevel,
            modelId: selectedEntry?.status?.modelId
        )
    }

    /// Fetch the models the selected entry can switch to (`get_available_models`).
    /// A no-op for offline or unselected entries (menus are disabled offline).
    public func loadAvailableModels() async {
        guard let statusController,
            let entry = selectedEntry, entry.isOnline, let activeId = entry.activeSessionId
        else {
            availableModels = []
            return
        }
        isFetchingModels = true
        defer { isFetchingModels = false }
        do {
            let models = try await statusController.availableModels(activeSessionId: activeId)
            if selectedEntry?.listID == entry.listID, selectedEntry?.activeSessionId == activeId {
                availableModels = models
                modelsError = nil
            }
        } catch {
            if selectedEntry?.listID == entry.listID, selectedEntry?.activeSessionId == activeId {
                modelsError = String(describing: error)
            }
        }
    }

    /// The user picked a model from the menu (issue #89). The `set_model`
    /// command is sent immediately — unless the target model's context window
    /// is known and smaller than the session's current context size
    /// (`contextStats`), in which case the warning dialog is staged as
    /// `pendingModelSwitch` and nothing is sent until confirmed. Unknown
    /// window or unknown context size never blocks the switch.
    public func switchModel(to model: AvailableModel) async { await beginModelSwitch(to: model)?.value }

    @discardableResult
    public func beginModelSwitch(to model: AvailableModel) -> Task<Void, Never>? {
        guard let entry = selectedEntry, entry.isOnline, entry.activeSessionId != nil else { return nil }
        noteSendSettingsPick(entry)
        if let window = model.contextWindow,
            let tokens = contextStats?.contextTokens,
            window > 0,
            tokens > window
        {
            noteContinueWork(LocalWorkIdentity(entry))
            pendingModelSwitch = PendingModelSwitch(
                entryName: entry.displayName,
                fromModelName: entry.status?.modelName,
                toModel: model,
                contextTokens: tokens,
                targetContextWindow: window
            )
            return nil
        }
        return startModelSwitch(model, entry: entry)
    }

    /// Send the confirmed `set_model` and refresh the roster (the daemon sends
    /// no session event afterwards). A refusal shows in `statusActionError`.
    ///
    /// The caller passes the pending switch it captured synchronously when
    /// the confirmation dialog's button was tapped. Dismissing the dialog
    /// runs the `isPresented` binding's `set(false)`, which cancels
    /// `pendingModelSwitch` — so a deferred `Task` reading the property
    /// afterwards would find it already cancelled and silently send nothing
    /// (that race is why the switch "did nothing"). `nil` sends nothing.
    public func confirmModelSwitch(_ pending: PendingModelSwitch?) async {
        await beginConfirmedModelSwitch(pending)?.value
    }

    @discardableResult
    public func beginConfirmedModelSwitch(_ pending: PendingModelSwitch?) -> Task<Void, Never>? {
        guard let pending,
            let entry = selectedEntry,
            entry.isOnline,
            entry.activeSessionId != nil
        else {
            pendingModelSwitch = nil
            return nil
        }
        pendingModelSwitch = nil
        noteSendSettingsPick(entry)
        return startModelSwitch(pending.toModel, entry: entry)
    }

    /// Dismiss the context-window warning without sending anything.
    public func cancelModelSwitch() {
        pendingModelSwitch = nil
    }

    /// Send `set_model` for the selected entry, then refresh the roster and
    /// the context stats (the window may have changed).
    private func startModelSwitch(_ model: AvailableModel, entry: SidebarEntry) -> Task<Void, Never>? {
        guard let activeID = entry.activeSessionId else { return nil }
        modelSwitchClaims[activeID, default: 0] += 1
        return Task {
            defer {
                let remaining = modelSwitchClaims[activeID, default: 1] - 1
                modelSwitchClaims[activeID] = remaining == 0 ? nil : remaining
            }
            await performModelSwitch(model, entry: entry, activeId: activeID)
        }
    }

    private func performModelSwitch(_ model: AvailableModel, entry: SidebarEntry, activeId: String) async {
        guard let statusController else { return }
        guard switchingModels.insert(activeId).inserted else { return }
        beginExplicitSettingsWrite(activeId)
        defer {
            switchingModels.remove(activeId)
            endExplicitSettingsWrite(activeId)
        }
        statusActionError = nil
        guard selectedEntry?.listID == entry.listID, selectedEntry?.activeSessionId == activeId else { return }
        do {
            let switched = try await statusController.setModel(
                activeSessionId: activeId,
                provider: model.provider,
                modelId: model.id
            )
            modelSwitchEvidence[activeId] = ModelSwitchEvidence(
                awaitingRosterConfirmation: ModelIdentity(id: switched.id, provider: switched.provider)
            )
            if selectedEntry?.listID == entry.listID, selectedEntry?.activeSessionId == activeId {
                if let levels = ThinkingLevelMenu.levels(for: switched) ?? ThinkingLevelMenu.levels(for: model) {
                    reportedThinkingLevels = levels
                } else {
                    reportedThinkingLevels = []
                    syncAttachmentForSelection(forceReconnect: true, refreshContextOnAttach: false)
                }
            }
            await refreshNow()
            await loadContextStats()
        } catch {
            statusActionError = String(describing: error)
        }
    }

    /// Marks the model menu's current-model checkmark: the roster row's
    /// provider/id pair (the roster refresh after a switch already carries
    /// it), falling back to the bare model id for older rows without a
    /// provider — then two providers serving the same id both match.
    public func isCurrentModel(_ model: AvailableModel) -> Bool {
        guard let status = selectedEntry?.status, let id = status.modelId else { return false }
        if let provider = status.modelProvider {
            return model.provider == provider && model.id == id
        }
        return model.id == id
    }

    /// The user picked a thinking level from the menu (issue #89): the
    /// `set_thinking_level` command is sent immediately — the change is
    /// non-destructive, so there is no confirmation dialog — and the roster
    /// refreshes after success (the daemon sends no session event).
    public func setThinkingLevel(to level: ThinkingLevel) async { await beginThinkingChange(to: level)?.value }

    @discardableResult
    public func beginThinkingChange(to level: ThinkingLevel) -> Task<Void, Never>? {
        guard let entry = selectedEntry, entry.isOnline, let activeId = entry.activeSessionId else { return nil }
        noteSendSettingsPick(entry)
        guard let statusController else { return nil }
        beginExplicitSettingsWrite(activeId)
        statusActionError = nil
        return Task {
            defer { endExplicitSettingsWrite(activeId) }
            guard entriesByList[entry.kind]?[entry.key]?.activeSessionId == activeId else { return }
            await writeThinkingLevel(level, activeId: activeId, using: statusController)
        }
    }

    public func clearStatusActionError() {
        statusActionError = nil
    }

    /// Fetch the selected entry's skill slash commands (`get_commands`,
    /// issue #94) — called when the slash popover opens. Cached per live
    /// session id, so re-opening or typing does not refetch. Any failure
    /// (daemon unreachable, an older daemon refusing the command) degrades
    /// to an empty list: the popover simply shows the builtin commands only.
    public func loadSkillCommands() async {
        guard let statusController,
            let entry = selectedEntry, entry.isOnline, let activeId = entry.activeSessionId
        else {
            skillCommands = []
            skillCommandsSessionId = nil
            return
        }
        guard skillCommandsSessionId != activeId else { return }
        let skills: [SkillCommand]
        do {
            skills = try await statusController.slashCommands(activeSessionId: activeId)
        } catch {
            skills = []
        }
        if selectedEntry?.activeSessionId == activeId {
            skillCommands = skills
            skillCommandsSessionId = activeId
        }
    }

    /// Ask the input bar to take keyboard focus (the New Session flow,
    /// issue #27; `Cmd+K`, issue #94) by bumping the focus request the
    /// composer's editor follows.
    public func requestInputFocus() {
        inputFocusRequestID &+= 1
    }

    /// Claim the current request once, even across composer editor remounts.
    public func consumeInputFocusRequest(_ id: UInt64) -> Bool {
        guard id == pendingInputFocusRequestID else { return false }
        lastConsumedInputFocusRequestID = id
        return true
    }

    /// Re-issue a still-pending composer focus request (issue #448): the
    /// quick-search overlay suppressed its consumption; once the overlay has
    /// closed, bump the token so the composer claims focus exactly once.
    public func reissuePendingInputFocus() {
        guard pendingInputFocusRequestID != nil else { return }
        inputFocusRequestID &+= 1
    }

    /// The ⏱ popover opened/closed. Opening fetches the session's heartbeats
    /// (refreshing `runCount`/`nextRunAt`/`lastRunAt`); while open, a
    /// `heartbeats_changed` broadcast refetches them (#38).
    public func setHeartbeatPopoverOpen(_ isOpen: Bool) {
        isHeartbeatPopoverOpen = isOpen
        if isOpen {
            Task { await loadHeartbeats() }
        }
    }

    /// Fetch the selected entry's heartbeats (`cron_list`, active jobs only).
    /// Called proactively — on select/attach, like `loadContextStats()`
    /// (issue #111) — and when the ⏱ popover opens. The result lands only on
    /// the entry (and live session id) the fetch was started for, so a slow
    /// response never leaks across a row switch or a rebirth. An older daemon
    /// without `cron_list` leaves `heartbeatJobs` empty: the ⏱ item simply
    /// stays hidden.
    public func loadHeartbeats() async {
        guard let statusController,
            let entry = selectedEntry, entry.isOnline, let activeId = entry.activeSessionId
        else {
            heartbeatJobs = []
            heartbeatError = nil
            return
        }
        isFetchingHeartbeats = true
        defer { isFetchingHeartbeats = false }
        do {
            let jobs = try await statusController.heartbeats(activeSessionId: activeId)
            guard selectedEntry?.listID == entry.listID, selectedEntry?.activeSessionId == activeId else {
                return
            }
            heartbeatJobs = jobs
            heartbeatError = nil
        } catch {
            guard selectedEntry?.listID == entry.listID, selectedEntry?.activeSessionId == activeId else {
                return
            }
            heartbeatError = String(describing: error)
        }
    }

    /// Fetch the viewed child's heartbeats (`cron_list` for its session id,
    /// issue #421): the child status row shows the ⏱ item with the same
    /// label convention as the root status bar. Called whenever the child
    /// view opens or switches (also back to the root, which clears the
    /// item); the result lands only on the child the fetch was started
    /// for, so a slow response never leaks across a child switch. An older
    /// daemon without `cron_list`, or a failed query, leaves the item
    /// hidden.
    public func loadChildHeartbeats() async {
        childHeartbeatsGeneration &+= 1
        guard let statusController, let child = viewedSubagentChild else {
            childHeartbeatJobs = []
            return
        }
        let generation = childHeartbeatsGeneration
        do {
            let jobs = try await statusController.heartbeats(activeSessionId: child.id)
            guard childHeartbeatsGeneration == generation, viewedSubagentChild?.id == child.id else {
                return
            }
            childHeartbeatJobs = jobs
        } catch {
            guard childHeartbeatsGeneration == generation, viewedSubagentChild?.id == child.id else {
                return
            }
            childHeartbeatJobs = []
        }
    }

    // MARK: - Subagent tree panel (issue #50)

    /// The selected sidebar row's subagent tree, built from the last roster
    /// snapshot's raw rows; `nil` when the roster has no root row for it.
    /// Works while the root and its children are offline (roster rows only;
    /// no session files are read).
    public var selectedSubagentTree: SubagentNode? {
        guard let entry = selectedEntry else { return nil }
        return subagentForest.tree(matching: SubagentForest.RootIdentity(entry: entry))
    }

    /// The status line's ⑂ readout for the selected row (issue #50): `nil`
    /// when the root never had children (the item then falls back to
    /// `hasRunningSubagents`).
    public var selectedSubagentLineInfo: SubagentLineInfo? {
        guard let entry = selectedEntry else { return nil }
        return subagentLineInfo(for: entry)
    }

    /// The ⑂ readout of one sidebar row (issue #50).
    public func subagentLineInfo(for entry: SidebarEntry) -> SubagentLineInfo? {
        guard let tree = subagentForest.tree(matching: SubagentForest.RootIdentity(entry: entry)),
            tree.hasDescendants
        else { return nil }
        return SubagentLineInfo(tree: tree, seenFailedChildIDs: subagentSeenFailedChildIDs(tree: tree, rootKey: entry.key))
    }

    /// Whether `key`'s row carries the red dot: a failed descendant the user
    /// has not seen yet (issue #50).
    public func hasUnopenedSubagentFailure(_ key: String) -> Bool {
        subagentFailureKeys.contains(key)
    }

    /// Show or hide the inspector. Only the flag changes here; the inspector
    /// may be showing the BTW tab instead of the subagent tree.
    public func setSubagentPanelVisible(_ visible: Bool) {
        isSubagentPanelVisible = visible
    }

    /// Clear the red dot by recording the selected root's failed descendants
    /// as seen when the visible Subagents panel starts showing that root.
    public func markSubagentPanelOpened() {
        markSubagentFailuresSeen()
    }

    /// Set the subagent panel's width (issue #64): clamped into
    /// `SubagentPanelWidth`'s range, rounded to whole points, persisted in
    /// `state.json`. The resize handle calls this once, when a drag ends —
    /// a drag shows its live width in the window without writing state.
    /// No-op when the normalized value does not change.
    public func setSubagentPanelWidth(_ width: Double) {
        let normalized = SubagentPanelWidth.normalized(width)
        guard normalized != subagentPanelWidth else { return }
        subagentPanelWidth = normalized
        state.subagentPanelWidth = normalized
        persistState()
    }

    /// Toggle the panel (the status line's ⑂, `Cmd+Option+I`, View › Show
    /// Subagents; issue #50). Opening never moves focus — the caller only
    /// flips this flag.
    public func toggleSubagentPanel() {
        if isShowingBTWInspectorTab {
            exitSideQuestionMode()
            return
        }
        if !isSubagentPanelVisible {
            rightInspectorTab = .subagents
        }
        setSubagentPanelVisible(!isSubagentPanelVisible)
    }

    /// Select a tree node in the panel (issue #50). The root is stored as `nil`.
    /// Issue #51: the main pane follows — selecting a child shows it there
    /// (live read-only conversation when its worker is loaded, the summary
    /// page otherwise); selecting the root returns to the root conversation.
    /// Opening a failed child (or a subtree with a failure) clears the
    /// root's red dot, like opening the panel.
    public func selectSubagentNode(_ id: String?) {
        let wasViewingChild = isViewingSubagentChild
        let childID = id == selectedSubagentTree?.id ? nil : id
        if childID != selectedSubagentNodeID {
            // Clear on user navigation, not on every ID change: roster
            // reconciliation can keep the same child or set a new fallback notice.
            clearChildViewNotice()
            invalidateUndispatchedRebirths()
        }
        selectedSubagentNodeID = childID
        if wasViewingChild != isViewingSubagentChild { invalidateContinueEpisode() }
        markSubagentFailuresSeenIfViewingFailedChild()
        syncChildAttachment(trigger: .selection)
        // Opening or leaving the child view refreshes its ⏱ item (issue
        // #421); with no child viewed the fetch just clears it.
        Task { await loadChildHeartbeats() }
    }

    /// Cmd+[ (issue #51): select the parent of the tree selection; a no-op
    /// at the root. Selecting the root re-attaches the root conversation.
    public func goToParentSubagentNode() {
        let path = viewedSubagentPath
        guard path.count >= 2 else { return }
        selectSubagentNode(path.count == 2 ? nil : path[path.count - 2].id)
    }

    /// Whether `goToParentSubagentNode()` would do anything (issue #51).
    public var canGoToParentSubagentNode: Bool {
        viewedSubagentPath.count >= 2
    }

    /// Dismiss the deleted-child notice (issue #51).
    public func clearChildViewNotice() {
        childViewNotice = nil
    }

    /// The tree node the panel shows as selected: the chosen node, or the
    /// root when none was chosen (issue #50).
    public var selectedSubagentNode: SubagentNode? {
        guard let tree = selectedSubagentTree else { return nil }
        guard let id = selectedSubagentNodeID, id != tree.id else { return tree }
        return findNode(id: id, in: tree) ?? tree
    }

    /// The subagent node the main pane shows (issue #51); `nil` when the
    /// root conversation is shown (or the selected id matches no node).
    public var viewedSubagentChild: SubagentNode? {
        guard let tree = selectedSubagentTree,
            let id = selectedSubagentNodeID,
            id != tree.id
        else { return nil }
        return findNode(id: id, in: tree)
    }

    /// Whether the main pane currently shows a subagent child instead of the
    /// selected root (issue #51). While this is true the composer is
    /// read-only.
    public var isViewingSubagentChild: Bool {
        viewedSubagentChild != nil
    }

    /// The breadcrumb path to the viewed node, root first (issue #51):
    /// `[root]` when the root itself is shown, `[root, child, grandchild]`
    /// when a grandchild is viewed.
    public var viewedSubagentPath: [SubagentNode] {
        guard let tree = selectedSubagentTree else { return [] }
        guard let id = selectedSubagentNodeID, let path = tree.path(to: id) else { return [tree] }
        return path
    }

    /// The final-answer preview of a child (issue #51): the parent's
    /// child-terminal notice when one was captured for this exact parent
    /// (by its durable session id) and child identity (issue #323), else
    /// the roster row's own preview field when a daemon reports one.
    /// `nil` hides the section.
    public func subagentAnswerPreview(for node: SubagentNode) -> String? {
        if let childId = node.rlmChildId, !childId.isEmpty,
            let parentID = parentIDInSelectedTree(of: node.id),
            let preview = childAnswerPreviews[
                ChildAnswerPreviewKey(parentID: durableParentID(forRowID: parentID), rlmChildId: childId)
            ]
        {
            return preview
        }
        return node.answerPreview
    }

    /// Resolves a row key (live or durable) to the stable durable session
    /// id, identity when unknown (issue #323).
    private func durableParentID(forRowID rowID: String) -> String {
        durableSubagentID(forRowID: rowID)
    }

    /// Resolves a subagent tree node's id (the row's live or durable key)
    /// to the stable durable session id, identity when unknown (issue
    /// #452): the tree panel's quiet-fold state keys parents by this, so
    /// the live→durable row-key flip on unload cannot collapse an open
    /// fold.
    public func durableSubagentID(forRowID rowID: String) -> String {
        durableSessionIDByRowID[rowID] ?? rowID
    }

    /// The parent's tree-node id of `nodeID` inside `node`: `node.id` when a
    /// direct child matches, otherwise the first deeper match; `nil` when
    /// the subtree holds no such node (issue #323).
    private func findParentID(of nodeID: String, in node: SubagentNode) -> String? {
        for child in node.childNodes {
            if child.id == nodeID { return node.id }
            if let match = findParentID(of: nodeID, in: child) { return match }
        }
        return nil
    }

    /// The parent id of `nodeID` in the selected tree (issue #323): the
    /// lookup-side half of the preview key. `nil` when no tree is selected
    /// or the node is not listed in it.
    private func parentIDInSelectedTree(of nodeID: String) -> String? {
        guard let tree = selectedSubagentTree else { return nil }
        return findParentID(of: nodeID, in: tree)
    }

    private func findNode(id: String, in node: SubagentNode) -> SubagentNode? {
        if node.id == id { return node }
        for child in node.childNodes {
            if let match = findNode(id: id, in: child) { return match }
        }
        return nil
    }

    // MARK: - Spawn lines in the conversation (issues #52, #375)

    /// The tree node of the child carrying `rlmChildId` among `parent`'s
    /// direct children (issues #52, #375): a spawn line belongs to one
    /// parent conversation, and `rlmChildId` is unique per parent only, so
    /// the search never leaves that parent's own children — a same id used
    /// by another parent's child elsewhere in the tree never matches.
    /// `nil` while the roster does not list such a child (the spawn line
    /// then shows no status and a no-op Open).
    public func subagentNode(forRLMChildId childId: String, under parent: SubagentNode?) -> SubagentNode? {
        parent?.childNodes.first { $0.rlmChildId == childId }
    }

    /// A spawn line's status (issue #52): the tree model is the one source —
    /// looked up by `rlmChildId` among the line's own parent conversation's
    /// children, from the latest roster snapshot, never from the event
    /// payload.
    public func subagentOutcome(
        forSpawnLine item: SpawnLineItem, under parent: SubagentNode?
    ) -> SubagentOutcome? {
        subagentNode(forRLMChildId: item.rlmChildId, under: parent)?.outcome
    }

    /// `Open ›` on a spawn line (issue #52): select the child in the tree —
    /// the same action as clicking its tree row, opening the child view —
    /// without touching the panel's visibility. The child is resolved among
    /// the line's own parent conversation's children (issue #375). A child
    /// the roster does not list is a no-op, and so is a click that lands
    /// after a roster update dropped the resolved node from the selected
    /// tree.
    public func openSpawnLine(_ item: SpawnLineItem, under parent: SubagentNode?) {
        guard let node = subagentNode(forRLMChildId: item.rlmChildId, under: parent) else { return }
        guard let tree = selectedSubagentTree, findNode(id: node.id, in: tree) != nil else { return }
        selectSubagentNode(node.id)
    }

    /// Refresh the red-dot set from the last forest and the persisted seen
    /// sets (issues #50, #473); called after each roster snapshot and
    /// whenever a panel open marks a root's failures seen. This is the write
    /// context that absorbs reloaded failed-row ids into the persisted sets.
    private func recomputeSubagentFailureFlags() {
        absorbReloadedFailedChildIDs()
        var keys: Set<String> = []
        for list in SidebarListKind.allCases {
            for entry in (entriesByList[list] ?? [:]).values {
                let tree = subagentForest.tree(matching: SubagentForest.RootIdentity(entry: entry))
                if SubagentAttention.needsAttention(
                    tree: tree,
                    seenFailedChildIDs: subagentSeenFailedChildIDs(tree: tree, rootKey: entry.key)
                ) {
                    keys.insert(entry.key)
                }
            }
        }
        subagentFailureKeys = keys
    }

    /// Reconcile the persisted seen sets with the fresh roster (issues #473,
    /// #443): a row's live id can change when its worker unloads and
    /// reloads, so a failure seen under one id stays seen under the other —
    /// durable to live and back. A descendant currently observed running is
    /// not a settled failure (a live worker can be flagged failed and run
    /// again), so its ids leave the seen set and a re-failure re-arms the
    /// dot; the conservative direction is an extra re-arm, never a hidden
    /// failure. Runs only in write contexts (after each roster snapshot and
    /// each seen-mark), so reads never write state.
    private func absorbReloadedFailedChildIDs() {
        var stateChanged = false
        for list in SidebarListKind.allCases {
            for entry in (entriesByList[list] ?? [:]).values {
                guard let tree = subagentForest.tree(matching: SubagentForest.RootIdentity(entry: entry)),
                    !tree.descendants.isEmpty
                else { continue }
                var seen = state.subagentSeenFailedChildren[entry.key] ?? []
                var entryChanged = false
                for node in tree.errorDescendants {
                    let durableID = durableSessionIDByRowID[node.id] ?? node.id
                    // Durable to live: a failure seen under the durable id
                    // stays seen under the current live id.
                    if seen.contains(durableID), !seen.contains(node.id) {
                        seen.insert(node.id)
                        entryChanged = true
                    }
                    // Live to durable: backfill the durable id when only the
                    // live id is seen, so a later live-id change stays seen
                    // even when the durable id was missing at mark time.
                    if seen.contains(node.id), !seen.contains(durableID) {
                        seen.insert(durableID)
                        entryChanged = true
                    }
                }
                // A seen descendant currently running is not a settled
                // failure: drop its ids so a re-failure re-arms the dot.
                for node in tree.descendants where node.outcome == .running {
                    let durableID = durableSessionIDByRowID[node.id] ?? node.id
                    if seen.contains(node.id) || seen.contains(durableID) {
                        seen.remove(node.id)
                        seen.remove(durableID)
                        entryChanged = true
                    }
                }
                if entryChanged {
                    state.subagentSeenFailedChildren[entry.key] = seen
                    stateChanged = true
                }
            }
        }
        if stateChanged {
            persistState()
        }
    }

    /// The seen-id set that decides `tree`'s red dot under `rootKey`
    /// (issues #50, #473): the persisted set, plus any current failed-row id
    /// whose durable id was already seen (a seen failure stays seen when its
    /// row reloads under a new live id, the same session identity #443 keeps
    /// the selection on). Pure: the reload transition itself is absorbed
    /// into the persisted set by the recompute path, so a read from a view
    /// body never writes state.
    private func subagentSeenFailedChildIDs(tree: SubagentNode?, rootKey: String) -> Set<String> {
        guard let tree else { return [] }
        var seen = state.subagentSeenFailedChildren[rootKey] ?? []
        for node in tree.errorDescendants {
            let durableID = durableSessionIDByRowID[node.id] ?? node.id
            if seen.contains(durableID) {
                seen.insert(node.id)
            }
        }
        return seen
    }

    /// Monotonic counter invalidating stale in-flight `get_session_stats`
    /// responses across row switches, rebirths, offline transitions and
    /// back-to-back events (issue #42).
    private var contextStatsGeneration: UInt64 = 0
    /// Debounced context-stats fetch (issue #61): a turn boundary sends
    /// `turn_end` and `agent_end` back to back; one request serves both.
    private var contextStatsRefreshTask: Task<Void, Never>?
    /// The debounce window, in milliseconds.
    private static let contextStatsRefreshDelayMs = 200

    /// Fetch the selected entry's context size against its model's context
    /// window (`get_session_stats`, issue #42). Called when an entry is
    /// selected/attached and after each `turn_end` / `agent_end` /
    /// compaction event of the attached session — never on a timer. A missing
    /// `contextUsage` (older daemon), a refusal or a transport error simply
    /// hides the context item: no error line, the rest of the status line
    /// stays as it is.
    public func loadContextStats() async {
        guard let entry = selectedEntry, entry.isOnline, let activeId = entry.activeSessionId else {
            contextStatsGeneration &+= 1
            contextStats = nil
            return
        }
        await loadContextStats(for: entry.listID, activeSessionId: activeId, sessionId: entry.sessionId)
    }

    /// Internal so tests can drive the delayed stale-start path directly
    /// (issue #322).
    func loadContextStats(for listID: SidebarEntryID, activeSessionId: String, sessionId: String) async {
        // A delayed or stale caller (issue #322) must not start a request or
        // invalidate the selected row's in-flight context response: the
        // request is scoped to the row, live id and session routing id it was
        // issued for, and that row must still be selected and online. The
        // check runs in both modes — with Rebirth off nothing else guards the
        // generation bump against a superseded row's late refresh.
        guard let entry = selectedEntry,
              entry.isOnline,
              entry.listID == listID,
              entry.activeSessionId == activeSessionId,
              entry.sessionId == sessionId
        else { return }
        contextStatsGeneration &+= 1
        guard let statusController else {
            contextStats = nil
            return
        }
        let generation = contextStatsGeneration
        do {
            let stats = try await statusController.contextStats(activeSessionId: activeSessionId)
            guard contextStatsGeneration == generation, selectedEntry?.listID == listID,
                  selectedEntry?.sessionId == sessionId
                      && selectedEntry?.activeSessionId == activeSessionId else { return }
            contextStats = stats
        } catch {
            guard contextStatsGeneration == generation, selectedEntry?.listID == listID,
                  selectedEntry?.sessionId == sessionId
                      && selectedEntry?.activeSessionId == activeSessionId else { return }
            contextStats = nil
        }
    }

    /// Reset per-entry status-line and child-view state when the selected
    /// row changes, so it never leaks into another conversation.
    private func resetStatusActionState() {
        isHeartbeatPopoverOpen = false
        availableModels = []
        modelsError = nil
        statusActionError = nil
        pendingModelSwitch = nil
        reportedThinkingLevels = nil
        heartbeatJobs = []
        heartbeatError = nil
        skillCommands = []
        skillCommandsSessionId = nil
        // The tree selection follows the root: switching roots resets it
        // (issue #50).
        selectedSubagentNodeID = nil
        childViewNotice = nil
        // The child view left with it, dropping its ⏱ item (issue #421).
        childHeartbeatsGeneration &+= 1
        childHeartbeatJobs = []
        contextStatsGeneration &+= 1
        contextStats = nil
    }

    /// Key of the row the current status-line state belongs to.
    private var statusActionStateKey: SidebarEntryID?

    /// The live session id the current `skillCommands` were fetched for
    /// (issue #94), so the popover's open does not refetch per keystroke.
    private var skillCommandsSessionId: String?

    private func syncStatusActionState() {
        let key = selectedEntry?.listID
        guard key != statusActionStateKey else { return }
        statusActionStateKey = key
        resetStatusActionState()
        // The tree selection reset above leaves any child view, so the
        // child attachment detaches (issue #51).
        syncChildAttachment(trigger: .selection)
        // Selecting an online entry fetches its context size right away
        // (issue #42); the attach that follows refetches after the snapshot.
        // Its heartbeats follow the same proactive fetch (issue #111).
        if let entry = selectedEntry, entry.isOnline, entry.activeSessionId != nil {
            Task { await loadContextStats() }
            Task { await loadHeartbeats() }
        }
    }

    // MARK: - Subagent child view attachment (issue #51)

    /// Length of a captured final-answer preview (issue #51).
    private static let childAnswerPreviewLength = 280

    /// The child the current attachment serves: its tree-node id (which is
    /// the daemon row's live `activeSessionId` while the worker is loaded).
    private struct ChildAttachTarget: Equatable {
        let nodeID: String
        let activeSessionId: String
        /// The child id within its parent, captured at attach time: the
        /// answer preview stays capturable even after a roster refresh
        /// deletes the node (issue #61).
        let rlmChildId: String?
        /// The viewed child's parent DURABLE session id, resolved at attach
        /// time, so the key survives the node disappearing or its row key
        /// changing from live to durable on unload (issues #61, #323).
        let parentID: String?
    }

    private enum ChildAttachMode {
        case initial
        case resumeReconnect
        case workerReplacement
    }

    private var childTarget: ChildAttachTarget?
    private var childAttachGeneration: UInt64 = 0
    private var childAttachTask: Task<Void, Never>?
    private var childActiveHandle: (any AttachedSessionHandle)?
    private let childReplacementDetaches = DispatchGroup()
    @ObservationIgnored private var childGenerationRing: [String] = []
    @ObservationIgnored private var childGenerationRingLiveID: String?
    private var childContextStatsGeneration: UInt64 = 0
    /// Debounced child context-stats fetch (issue #61), like the root's.
    private var childContextStatsRefreshTask: Task<Void, Never>?
    /// Landing guard for the viewed child's heartbeat fetch (issue #421):
    /// a response older than the latest selection change is dropped.
    private var childHeartbeatsGeneration: UInt64 = 0

    /// Retry attaching to the viewed child after a failed first attach
    /// (#344): immediate, at once — no wake, no load; a child without a
    /// live worker never attaches (fm-031).
    public func retryChildAttach() {
        guard let child = viewedSubagentChild, child.workerLoaded else { return }
        guard case .error = childConnectionState else { return }
        syncChildAttachment(trigger: .userRetry)
    }

    /// Issue #51: attach to the viewed child while — and only while — it is
    /// viewed and its worker is loaded (same protocol as a root; the root's
    /// own attachment stays as it is). An unloaded or finished child never
    /// attaches: it shows the summary page (fm-031 — no wake, no load
    /// button). Leaving the child view detaches. `trigger` feeds the
    /// error-state backoff: a roster tick retries a failed attach only once
    /// the backoff allows, everything else (selection change, manual Retry,
    /// fallback) attaches at once (#344, mirroring the root's #331 rule).
    private func syncChildAttachment(trigger: AttachTrigger) {
        guard let child = viewedSubagentChild, child.workerLoaded else {
            teardownChildAttachment()
            return
        }
        let path = viewedSubagentPath
        let parentRowID = path.count >= 2 ? path[path.count - 2].id : nil
        let parentID = parentRowID.map { durableParentID(forRowID: $0) }
        let target = ChildAttachTarget(
            nodeID: child.id,
            activeSessionId: child.id,
            rlmChildId: child.rlmChildId,
            parentID: parentID
        )
        if childTarget == target {
            switch childConnectionState {
            case .attaching, .attached, .reconnecting:
                return
            case .none, .offline, .error:
                // A roster tick retries a failed child attach only once the
                // error-state backoff allows it; a manual Retry, another
                // node, or a new live id attaches at once (#331, #344).
                if case .error = childConnectionState, trigger == .roster,
                   let failedAt = childAttachRetryFailedAt,
                   now().timeIntervalSince(failedAt)
                       < ReconnectBackoff.delay(base: reconnectDelay, attempt: childAttachRetryAttempts) {
                    return
                }
            }
        }
        if childTarget != target {
            childAttachRetryAttempts = 0
            childAttachRetryFailedAt = nil
        }
        teardownChildAttachment(resetConversation: childTarget?.nodeID != target.nodeID)
        childTarget = target
        beginChildAttach(target: target, mode: .initial)
    }

    private func beginChildAttach(target: ChildAttachTarget, mode: ChildAttachMode) {
        childAttachGeneration += 1
        let generation = childAttachGeneration
        childAttachTask?.cancel()

        if mode == .initial {
            childConnectionState = .attaching
        }

        let cursor = mode == .resumeReconnect ? childConversation.resumeCursor : nil
        let attacher = self.attacher

        // Issue #71: frames hop to the main actor through the coalescer, not
        // one Task per frame (streaming bursts otherwise peg the main thread).
        let childEventCoalescer = DaemonFrameCoalescer(
            deliver: { [weak self] frame in
                self?.handleChildLiveEvent(frame, generation: generation, target: target)
            },
            collapsible: Self.isCollapsibleStreamingUpdate
        )

        childAttachTask = Task { @MainActor [weak self] in
            do {
                let result = try await attacher.attach(
                    activeSessionId: target.activeSessionId,
                    resumeCursor: cursor,
                    onEvent: { frame in
                        childEventCoalescer.enqueue(frame)
                    },
                    onDisconnect: { [weak self] in
                        Task { @MainActor [weak self] in
                            self?.handleChildDisconnect(generation: generation, target: target)
                        }
                    }
                )

                guard let self, self.childAttachGeneration == generation,
                      self.childTarget == target, !Task.isCancelled else {
                    await result.handle.detach()
                    return
                }

                self.childActiveHandle = result.handle
                // A compatible empty replay keeps the transcript and the last
                // applied cursor; queued replay frames may still advance it.
                let snapshotGeneration = result.snapshot.lastEventGeneration
                let keepExistingOnReplay = cursor != nil
                    && result.snapshot.activeSessionId == target.activeSessionId
                    && self.childConversation.activeSessionId == target.activeSessionId
                    && result.snapshot.messages.isEmpty
                    && !self.childConversation.items.isEmpty
                    && (snapshotGeneration == nil || snapshotGeneration == ""
                        || snapshotGeneration == cursor?.generation)
                if !keepExistingOnReplay {
                    self.childConversation.load(snapshot: result.snapshot)
                }
                Self.commitGenerationRing(&self.childGenerationRing, owner: &self.childGenerationRingLiveID,
                                          liveID: target.activeSessionId, snapshot: result.snapshot)
                self.childConnectionState = .attached
                self.childReconnectAttempts = 0
                self.childAttachRetryAttempts = 0
                self.childAttachRetryFailedAt = nil
                result.handle.startDeliveringEvents()
                await self.loadChildContextStats(for: target)
            } catch {
                guard let self, self.childAttachGeneration == generation,
                      self.childTarget == target, !Task.isCancelled else { return }
                if mode == .initial {
                    self.childConnectionState = .error(String(describing: error))
                    self.childAttachRetryFailedAt = self.now()
                    self.childAttachRetryAttempts += 1
                } else {
                    self.scheduleChildReconnect(
                        generation: generation,
                        target: target,
                        mode: mode,
                        reason: String(describing: error)
                    )
                }
            }
        }
    }

    private func handleChildLiveEvent(
        _ frame: DaemonEventFrame,
        generation: UInt64,
        target: ChildAttachTarget
    ) {
        guard childAttachGeneration == generation, childTarget == target else { return }

        // A bare `heartbeats_changed` broadcast on the child's own
        // attachment: refresh the viewed child's ⏱ readout (issue #464).
        // This is the only path when the root is offline (its attachment is
        // torn down, so the root-side handler never sees the frame); with
        // both attachments up it can refetch after the root-side handler —
        // both fetches land through the same generation guard in
        // `loadChildHeartbeats`, so the readout stays correct.
        if frame.type == "heartbeats_changed" {
            Task { await loadChildHeartbeats() }
            return
        }

        if frame.type == "daemon_closing" {
            handleChildDisconnect(generation: generation, target: target)
            return
        }

        if frame.type == "session_closed" {
            guard frame.activeSessionId == target.activeSessionId else { return }
            // The child's worker stopped (finished or was killed): keep its
            // final answer as the summary preview, detach, and let the roster
            // refresh switch the view to the summary page (issue #51), keyed
            // by the child's own parent (issue #323).
            captureChildAnswerPreview(
                conversation: childConversation,
                parentIDs: childPreviewParentIDs(for: target),
                rlmChildId: target.rlmChildId
            )
            teardownChildAttachment()
            Task { [weak self] in
                await self?.refreshNow()
            }
            return
        }

        if frame.type == "session_event" {
            switch Self.admitSessionEvent(
                frame: frame,
                activeSessionId: target.activeSessionId,
                generationRing: childGenerationRing,
                watermarkGeneration: childConversation.lastEventGeneration,
                watermarkSequence: childConversation.lastEventSequence
            ) {
            case .use: break
            case .ignore: return
            case .unknownGeneration:
                scheduleChildWorkerReplacementReconnect(generation: generation, target: target)
                return
            }
        }

        _ = childConversation.apply(frame)
        if childConversation.isStreamingRebuildPending {
            scheduleStreamingRenderFlush()
        }
        // The child's ctx readout moves at turn boundaries and compactions,
        // like the root's (issue #51), with the same debounced, exact
        // matching (issue #61).
        if let eventType = frame.sessionEventType, Self.refetchesContextStats(eventType) {
            scheduleChildContextStatsRefresh(for: target)
        }
    }

    /// Debounced child context-stats fetch (issue #61), like the root's.
    private func scheduleChildContextStatsRefresh(for target: ChildAttachTarget) {
        childContextStatsRefreshTask?.cancel()
        childContextStatsRefreshTask = Task { [weak self] in
            let delayMs = UInt64(Self.contextStatsRefreshDelayMs) * 1_000_000
            if delayMs > 0 {
                try? await Task.sleep(nanoseconds: delayMs)
            }
            guard !Task.isCancelled else { return }
            await self?.loadChildContextStats(for: target)
        }
    }

    private func handleChildDisconnect(generation: UInt64, target: ChildAttachTarget) {
        guard childAttachGeneration == generation, childTarget == target else { return }
        childActiveHandle = nil
        scheduleChildReconnect(
            generation: generation, target: target, mode: .resumeReconnect, reason: "Reconnecting to daemon…"
        )
    }

    private func scheduleChildReconnect(
        generation: UInt64, target: ChildAttachTarget, mode: ChildAttachMode, reason: String
    ) {
        guard childAttachGeneration == generation, childTarget == target else { return }
        guard childReconnectScheduledGeneration != generation else { return }
        childReconnectScheduledGeneration = generation
        childConnectionState = .reconnecting(reason)
        // Same exponential backoff as the root attachment (issue #61).
        let delay = ReconnectBackoff.delay(base: reconnectDelay, attempt: childReconnectAttempts)
        childReconnectAttempts += 1
        childAttachTask?.cancel()
        childAttachTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard let self, self.childAttachGeneration == generation, !Task.isCancelled else { return }
            guard self.childTarget == target else { return }
            self.beginChildAttach(target: target, mode: mode)
        }
    }

    private func scheduleChildWorkerReplacementReconnect(generation: UInt64, target: ChildAttachTarget) {
        guard childAttachGeneration == generation, childTarget == target else { return }
        let delay = childReplacementPacing.nextDelay(liveID: target.activeSessionId, now: now(), base: reconnectDelay)
        // Invalidate callbacks from the old socket, even during detach.
        childAttachGeneration += 1
        let replacementGeneration = childAttachGeneration
        let handle = childActiveHandle
        childActiveHandle = nil
        childConnectionState = .reconnecting("Reconnecting to daemon…")
        childReconnectAttempts = 0
        childAttachTask?.cancel()
        childContextStatsRefreshTask?.cancel()
        childContextStatsGeneration &+= 1

        // Register before dispatch so quit can wait even before detach starts.
        // The detach must finish independently of the cancelled attach task
        // and of the main actor, which may be blocked in stopBlocking().
        let detachTask = handle.map { handle in
            let pending = childReplacementDetaches
            pending.enter()
            return Task.detached {
                defer { pending.leave() }
                await handle.detach()
            }
        }
        let sleep = self.sleep
        childAttachTask = Task { @MainActor [weak self] in
            await detachTask?.value
            if delay > 0 { try? await sleep(delay) }
            guard let self, self.childAttachGeneration == replacementGeneration,
                  self.childTarget == target, !Task.isCancelled else { return }
            self.beginChildAttach(target: target, mode: .workerReplacement)
        }
    }

    /// Detach from the viewed child (issue #51). Before dropping the
    /// conversation, its last finalized assistant text is kept as the
    /// child's answer preview, so the summary page of a child that finished
    /// while viewed shows what it last said.
    /// On quit (#170), use one bounded wait budget for the active handle and
    /// any pending worker-replacement detaches.
    private func teardownChildAttachment(
        resetConversation: Bool = true,
        detachTimeout: TimeInterval? = nil
    ) {
        childAttachGeneration += 1
        childAttachTask?.cancel()
        childAttachTask = nil
        childContextStatsRefreshTask?.cancel()
        // The shared flush task is deliberately NOT cancelled here (#460):
        // it also re-projects the ROOT's pending streaming partial, and its
        // body self-clears on schedule — a reset child conversation has no
        // pending rebuild left to flush, and a kept one is flushed as usual.
        childReconnectAttempts = 0
        let handle = childActiveHandle
        childActiveHandle = nil
        if let target = childTarget {
            captureChildAnswerPreview(
                conversation: childConversation,
                parentIDs: childPreviewParentIDs(for: target),
                rlmChildId: target.rlmChildId
            )
        }
        childTarget = nil
        childGenerationRing = []
        childGenerationRingLiveID = nil
        if let detachTimeout {
            let deadline = DispatchTime.now() + detachTimeout
            handle?.detachBlocking(timeout: detachTimeout)
            _ = childReplacementDetaches.wait(timeout: deadline)
        } else if let handle {
            Task { await handle.detach() }
        }
        if resetConversation {
            childConversation = ConversationModel()
            childContextStatsGeneration &+= 1
            childContextStats = nil
        }
        childConnectionState = .none
    }

    /// Fetch the viewed child's context size against its model's window
    /// (`get_session_stats`, issue #51) — on attach and after the child's
    /// turn boundaries; never on a timer. Failures just hide the readout.
    private func loadChildContextStats(for target: ChildAttachTarget) async {
        childContextStatsGeneration &+= 1
        guard let statusController else {
            childContextStats = nil
            return
        }
        let generation = childContextStatsGeneration
        do {
            let stats = try await statusController.contextStats(activeSessionId: target.activeSessionId)
            guard childContextStatsGeneration == generation, childTarget == target else { return }
            childContextStats = stats
        } catch {
            guard childContextStatsGeneration == generation, childTarget == target else { return }
            childContextStats = nil
        }
    }

    /// The parent ids a viewed child's preview is keyed under (issue #323):
    /// the attach-time durable parent from the target, plus the current-tree
    /// parent of the viewed node when it still resolves (resolved to its
    /// durable id) — covering both the normal case and the deleted-node case
    /// (issue #61).
    private func childPreviewParentIDs(for target: ChildAttachTarget) -> [String] {
        var parents: [String] = []
        if let attachParentID = target.parentID, !attachParentID.isEmpty {
            parents.append(attachParentID)
        }
        if let currentParentID = parentIDInSelectedTree(of: target.nodeID) {
            let durableID = durableParentID(forRowID: currentParentID)
            if !durableID.isEmpty, !parents.contains(durableID) {
                parents.append(durableID)
            }
        }
        return parents
    }

    /// Keep the child's last finalized assistant text as its answer preview
    /// (issue #51), truncated to a sane length. Keyed by the verified
    /// parent's durable session id and the `rlmChildId` captured at attach
    /// time, so the preview survives a roster refresh that deletes the node
    /// or flips the parent's row key from live to durable on unload
    /// (issues #61, #323) without leaking to another parent's child
    /// (issue #323).
    private func captureChildAnswerPreview(
        conversation: ConversationModel,
        parentIDs: [String],
        rlmChildId: String?
    ) {
        guard let childId = rlmChildId, !childId.isEmpty else { return }
        let keyParents = Set(parentIDs.filter { !$0.isEmpty })
        guard !keyParents.isEmpty else { return }
        for item in conversation.items.reversed() {
            if case let .assistant(assistant) = item, !assistant.isStreaming, !assistant.text.isEmpty {
                let preview = String(assistant.text.prefix(Self.childAnswerPreviewLength))
                for parentID in keyParents {
                    childAnswerPreviews[
                        ChildAnswerPreviewKey(parentID: parentID, rlmChildId: childId)
                    ] = preview
                }
                return
            }
        }
    }

    /// The durable id of the verified attached root's row (issue #323),
    /// with the attach target's durable id then live id as fallbacks.
    private func rootNoticeParentID(for target: AttachTarget) -> String {
        if let durableID = durableSessionIDByRowID[target.activeSessionId], !durableID.isEmpty {
            return durableID
        }
        if !target.sessionId.isEmpty {
            return target.sessionId
        }
        return target.activeSessionId
    }

    /// Issue #51: the daemon tells the parent when a child terminates with a
    /// `rlm_child_terminal_notice` custom message carrying
    /// `details.childId` and `details.lastAssistantTextPreview`. Captured
    /// from the root's live events and attach snapshots, it is the summary
    /// page's answer preview for children that finished unwatched. The
    /// parent is the verified attached root (issue #323): the capture is
    /// keyed by the root's durable session id, which matches the row key
    /// both while the root is loaded and after its worker unloads.
    private func captureChildTerminalNotice(_ frame: DaemonEventFrame, parentIDs: [String]) {
        guard frame.type == "session_event" else { return }
        guard let message = frame.value["event"]?["message"] else { return }
        captureChildTerminalNotice(message: message, parentIDs: parentIDs)
    }

    /// Writes the notice's preview under every non-empty distinct parent id
    /// (issue #323); the id names the verified root's durable session id,
    /// which matches the row key both while the root is loaded and after its
    /// worker unloads.
    private func captureChildTerminalNotice(message: JSONValue, parentIDs: [String]) {
        guard message["role"]?.stringValue == "custom",
            message["customType"]?.stringValue == "rlm_child_terminal_notice",
            let details = message["details"],
            let childId = details["childId"]?.stringValue,
            let preview = details["lastAssistantTextPreview"]?.stringValue,
            !preview.isEmpty
        else { return }
        for parentID in Set(parentIDs.filter { !$0.isEmpty }) {
            childAnswerPreviews[
                ChildAnswerPreviewKey(parentID: parentID, rlmChildId: childId)
            ] = preview
        }
    }

    /// Issue #51: opening a failed child (or a subtree containing a failure)
    /// clears the root's red dot, exactly like opening the panel: the root's
    /// failures count as seen from now on.
    private func markSubagentFailuresSeenIfViewingFailedChild() {
        guard let child = viewedSubagentChild else { return }
        guard child.outcome == .error || !child.errorDescendants.isEmpty else { return }
        markSubagentFailuresSeen()
    }

    /// Record that the selected root's subagent failures are seen now
    /// (issue #51; the same bookkeeping as opening the panel, issue #50):
    /// the ids of the root's current failed descendants join the persisted
    /// seen set (both each row's live id and its durable id, so a row that
    /// reloads under a different live id stays seen, issue #473).
    private func markSubagentFailuresSeen() {
        guard let key = selectedKey else { return }
        var seen = state.subagentSeenFailedChildren[key] ?? []
        if let entry = selectedEntry,
            let tree = subagentForest.tree(matching: SubagentForest.RootIdentity(entry: entry)) {
            for node in tree.errorDescendants {
                seen.insert(node.id)
                seen.insert(durableSessionIDByRowID[node.id] ?? node.id)
            }
        }
        if state.subagentSeenFailedChildren[key] != seen {
            state.subagentSeenFailedChildren[key] = seen
            persistState()
        }
        recomputeSubagentFailureFlags()
    }

    /// Keep the same child selected if its roster key changes on unload or
    /// reload. Only a missing child falls back to its parent (or the root).
    private func reconcileViewedChildAfterRoster(
        previousForest: SubagentForest,
        previousDurableIDsByRowID: [String: String]
    ) {
        guard let tree = selectedSubagentTree,
            let selectedID = selectedSubagentNodeID,
            tree.path(to: selectedID) == nil
        else { return }

        // The reconcile can re-point the selection (same session, new node
        // id) or fall back to another node; either way the viewed child's ⏱
        // item follows (issue #421).
        defer { Task { await loadChildHeartbeats() } }

        var fallbackID: String?
        var childName: String?
        if let entry = selectedEntry,
            let previousTree = previousForest.tree(matching: SubagentForest.RootIdentity(entry: entry)),
            let oldPath = previousTree.path(to: selectedID),
            oldPath.count > 1,
            let oldChild = oldPath.last
        {
            let oldParentID = oldPath[oldPath.count - 2].id
            let durableParentID = previousDurableIDsByRowID[oldParentID] ?? oldParentID
            let parent = ([tree] + tree.descendants).first {
                durableSessionIDByRowID[$0.id] == durableParentID
            }
            if let durableChildID = previousDurableIDsByRowID[selectedID],
                let child = parent?.childNodes.first(where: { durableSessionIDByRowID[$0.id] == durableChildID })
            {
                selectedSubagentNodeID = child.id
                return
            }
            fallbackID = parent?.id
            childName = oldChild.name
        }

        // An old root selection or an unknown node does not name a missing child.
        selectedSubagentNodeID = fallbackID == tree.id ? nil : fallbackID
        if let childName {
            let destination = fallbackID == nil ? "the root" : "its parent"
            childViewNotice = "\(childName) is no longer listed — showing \(destination)."
        }
    }

    // MARK: - Creating a new session (issue #27, requirements/system/session-lifecycle.md; #36)

    /// How many roster refreshes `createSession` tries before giving up on
    /// finding the just-created row in the Sessions list.
    private static let newSessionListAttempts = 8
    /// Pause between those refresh attempts (list lag is normally zero).
    private static let newSessionListRetryDelay: UInt64 = 250_000_000

    /// Create a new root Prime Agent session through the daemon ("+" in the
    /// Sessions sidebar, requirements/system/session-lifecycle.md). On success the new session is selected and
    /// attached right away using the ids the create response returned — even
    /// when the roster has not listed it yet (#36): a provisional Sessions row
    /// stands in until the next refresh merges the real row, so the sheet
    /// closes after one create and a lagging roster can never tempt a second
    /// Create click. The input bar is focused for the first message. Returns
    /// false on failure or while a create is already in flight (the sheet then
    /// stays open and shows `createSessionError`); nothing is created twice on
    /// a double-click.
    @discardableResult
    public func createSession(cwd: String, modelSpec: String?) async -> Bool {
        // Double-trigger safety (#62): the view model is @MainActor, so a
        // second trigger cannot interleave before the first suspension, and
        // the flag is set before the first await — a raced Cmd+N plus menu
        // click creates exactly one session.
        guard !isCreatingSession else { return false }
        isCreatingSession = true
        createSessionError = nil
        defer { isCreatingSession = false }

        let config: NewSessionConfig
        do {
            config = try NewSessionConfig(cwd: cwd, modelSpec: modelSpec)
        } catch {
            createSessionError = String(describing: error)
            return false
        }

        let created: CreatedSession
        do {
            created = try await creator.createSession(config: config)
        } catch {
            createSessionError = String(describing: error)
            return false
        }

        // Refresh the roster right away so the new session shows up
        // immediately when the daemon lists it without lag. When the roster
        // lags, the create response's ids are authoritative (#36): fall back
        // to a provisional row instead of waiting or failing.
        await refreshNow()
        let key = sessionsEntryKey(matching: created) ?? registerProvisionalSession(created)

        setVisibleList(.sessions)
        select(key)
        inputFocusRequestID &+= 1
        return true
    }

    /// Outcome of `quickCreateSession`: what happened, so a double trigger
    /// (`inFlight`) is not confused with a refusal (`failed`).
    public enum QuickCreateOutcome: Equatable, Sendable {
        /// The session was created, selected and attached.
        case created
        /// A create was already in flight; nothing happened, nothing changed.
        case inFlight
        /// The daemon refused; `createSessionError` holds the reason.
        case failed
    }

    /// Issue #49: the one-click New Session path — "+" and Cmd+N create right
    /// away in the home directory with the daemon/CLI default model, without
    /// the sheet. Same flow as a sheet create (refresh, provisional row,
    /// select, attach, focus). The outcome distinguishes a refusal (the error
    /// lands in `createSessionError`; the UI opens the sheet, which shows it
    /// inline, requirements/system/session-lifecycle.md) from a create already in flight (nothing happened, nothing
    /// changed — a raced double trigger must not be mistaken for a failure
    /// and pop the sheet).
    @discardableResult
    public func quickCreateSession() async -> QuickCreateOutcome {
        guard !isCreatingSession else { return .inFlight }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return await createSession(cwd: home, modelSpec: nil) ? .created : .failed
    }

    /// The Sessions-list row key of a just-created session: the durable
    /// session id when the daemon reported it, else whichever row carries the
    /// live `activeSessionId`.
    private func sessionsEntryKey(matching created: CreatedSession) -> String? {
        let entries = entriesByList[.sessions] ?? [:]
        if let sessionId = created.sessionId, entries[sessionId] != nil {
            return sessionId
        }
        if let entry = entries.values.first(where: { $0.activeSessionId == created.activeSessionId }) {
            return entry.key
        }
        return nil
    }

    /// Provisional Sessions rows for just-created sessions the roster does
    /// not list yet (#36), keyed like a roster row would be (the durable
    /// session id when the create response carries one), with the time the
    /// row was registered for expiry. Cleared by
    /// `reconcileProvisionalSessions` once the roster lists the real row.
    private struct ProvisionalSession {
        let entry: SidebarEntry
        let registeredAt: Date
    }

    private var provisionalSessions: [String: ProvisionalSession] = [:]

    /// How long a provisional row bridges roster lag before it is dropped
    /// (#62): the create response's ids should appear in a listing within a
    /// few refresh cycles; past this the row is a phantom and is removed.
    private static let provisionalRowLifetime: TimeInterval = 30

    /// Stand in a Sessions row for a just-created session the roster does not
    /// list yet (#36) and return its key. The row is online with the live id
    /// from the create response, so it can be selected and attached at once;
    /// the roster's real row replaces it on a later refresh.
    ///
    /// Accepted tradeoff (issue #66): if the roster already lists a row under
    /// this key (a raced refresh the matcher missed), the provisional row
    /// overwrites it until the next refresh restores the roster's version.
    private func registerProvisionalSession(_ created: CreatedSession) -> String {
        let key = created.sessionId ?? created.activeSessionId
        let entry = SidebarEntry(
            kind: .sessions,
            key: key,
            sessionId: created.sessionId ?? key,
            hasDurableSessionId: created.sessionId != nil,
            activeSessionId: created.activeSessionId,
            isOnline: true,
            lastActivityAt: now(),
            savedSessionPath: created.sessionFile
        )
        provisionalSessions[key] = ProvisionalSession(entry: entry, registeredAt: now())
        var entries = entriesByList[.sessions] ?? [:]
        entries[key] = entry
        entriesByList[.sessions] = entries
        recomputeSections(.sessions)
        return key
    }

    /// Merge provisional Sessions rows into a fresh roster snapshot (#36):
    /// a provisional whose real row has appeared is dropped — migrating the
    /// row's records to the real key when it differs, so there is no
    /// duplicate row and no selection jump — and a provisional the roster
    /// still omits is kept until a later refresh lists it. A real row is
    /// matched by the live id, or — when the create response omitted the
    /// durable session id and the first listing is offline (no live id) — by
    /// the saved session file (#62). A provisional the roster still omits
    /// after `provisionalRowLifetime` is expired instead of standing in
    /// forever (#62).
    private func reconcileProvisionalSessions() {
        guard !provisionalSessions.isEmpty else { return }
        var entries = entriesByList[.sessions] ?? [:]
        var stateChanged = false
        let currentTime = now()
        for (provisionalKey, record) in provisionalSessions {
            let provisional = record.entry
            let realKey: String?
            if entries[provisionalKey] != nil {
                realKey = provisionalKey
            } else {
                realKey = entries.first {
                    $0.value.activeSessionId == provisional.activeSessionId
                        || ($0.value.savedSessionPath != nil
                            && $0.value.savedSessionPath == provisional.savedSessionPath)
                }?.key
            }
            if let realKey, let confirmed = entries[realKey] {
                if realKey != provisionalKey {
                    migrateSessionsRowState(from: provisional, to: confirmed)
                    stateChanged = true
                }
                provisionalSessions.removeValue(forKey: provisionalKey)
                continue
            }
            if currentTime.timeIntervalSince(record.registeredAt) > Self.provisionalRowLifetime {
                // The roster never listed the session: drop the phantom row
                // (a fresh snapshot does not contain it) and repair the
                // selection; `resolveSelection` falls back to a real row.
                if selectedKeys[.sessions] == provisionalKey {
                    selectedKeys[.sessions] = nil
                }
                provisionalSessions.removeValue(forKey: provisionalKey)
                stateChanged = true
            } else {
                entries[provisionalKey] = provisional
            }
        }
        entriesByList[.sessions] = entries
        if stateChanged {
            persistState()
        }
    }

    /// A live-only roster row can already have replaced (or bypassed) a
    /// provisional row. When its key disappears, migrate only to an unambiguous
    /// durable row that the roster reports for the very same live worker.
    private func reconcileLiveOnlySessions(
        previous: [String: SidebarEntry], next: [String: SidebarEntry]
    ) -> Bool {
        let confirmedByLiveID = Dictionary(grouping: next.values.filter {
            $0.durableSessionId != nil && $0.activeSessionId != nil
        }, by: \.activeSessionId)
        var stateChanged = false
        for entry in previous.values where entry.durableSessionId == nil && next[entry.key] == nil {
            guard provisionalSessions[entry.key] == nil,  // handled by the provisional merge below
                entry.activeSessionId == entry.key,
                let matches = confirmedByLiveID[entry.key], matches.count == 1,
                let confirmed = matches.first
            else { continue }
            migrateSessionsRowState(from: entry, to: confirmed)
            stateChanged = true
        }
        return stateChanged
    }

    /// Move one Sessions row's selection and records to the confirmed roster
    /// key (#36, #219), including in-memory operations and persisted state.
    private func migrateSessionsRowState(from previous: SidebarEntry, to confirmed: SidebarEntry) {
        if previous.sessionId == previous.activeSessionId {
            rekeyProvisionalVoiceClips(from: previous, to: confirmed)
        }
        let oldSideKey = SideQuestionSessionKey(previous)
        let newSideKey = SideQuestionSessionKey(confirmed)
        if oldSideKey != newSideKey, let existingSide = sideQuestionsBySession.removeValue(forKey: oldSideKey) {
            if sideQuestionsBySession[newSideKey] == nil {
                sideQuestionsBySession[newSideKey] = existingSide
            }
        }
        let old = previous.listID
        let new = confirmed.listID
        let oldKey = old.key
        let newKey = new.key
        if selectedKeys[.sessions] == oldKey {
            selectedKeys[.sessions] = newKey
        }
        var listState = state.listState(.sessions)
        listState.moveRecord(from: oldKey, to: newKey)
        state.updateList(.sessions, with: listState)
        if let seen = state.subagentSeenFailedChildren.removeValue(forKey: oldKey) {
            state.subagentSeenFailedChildren[newKey] = seen.union(state.subagentSeenFailedChildren[newKey] ?? [])
        }
        if unreadByList[.sessions]?.remove(oldKey) != nil {
            unreadByList[.sessions]?.insert(newKey)
        }
        if let baseline = baselineActivityAt.removeValue(forKey: old),
            baselineActivityAt[new] == nil
        {
            baselineActivityAt[new] = baseline
        }
        if let wasWorking = previousWorking.removeValue(forKey: old),
            previousWorking[new] == nil
        {
            previousWorking[new] = wasWorking
        }
        if let draft = draftsByEntry.removeValue(forKey: old), draftsByEntry[new] == nil {
            draftsByEntry[new] = draft
        }
        if let pending = pendingMessagesByEntry.removeValue(forKey: old),
            pendingMessagesByEntry[new] == nil
        {
            pendingMessagesByEntry[new] = pending
        }
        if let sendErr = sendErrorByEntry.removeValue(forKey: old), sendErrorByEntry[new] == nil {
            sendErrorByEntry[new] = sendErr
        }
        for (token, send) in inFlightSends where send.row == old && send.sessionId == previous.sessionId {
            inFlightSends[token]?.row = new
            inFlightSends[token]?.sessionId = confirmed.sessionId
            inFlightSends[token]?.identity = LocalWorkIdentity(confirmed)
        }
        wakeCoordinator.rekey(from: old, to: new)
        moveActiveWake(from: old, to: new, rowSessionId: confirmed.sessionId)
    }

    // MARK: - Roster application

    @ObservationIgnored private var appliedRosterOrder: UInt64 = 0
    @ObservationIgnored private var appliedRosterRowOrder: UInt64 = 0

    private func receiveContinueRoster(order: UInt64) -> Bool {
        guard order > continueRosterReceivedThrough,
              continueRosterReceivedOutOfOrder.insert(order).inserted else { return false }
        // Compact the delivered prefix without confusing a first late
        // response with a duplicate of one already observed.
        while continueRosterReceivedOutOfOrder.remove(continueRosterReceivedThrough + 1) != nil {
            continueRosterReceivedThrough += 1
        }
        return true
    }

    private func observeContinueRoster(_ sample: ContinueListSample) {
        // A superseded reply can still expose newer-known conflicting work.
        // Its application time, not its request start, fences earlier reads.
        guard let root = continueEpisode?.root, let boundAt = continueAttachedAt else { return }
        // Pre-attachment reads cannot prove idle or replace the binding, but
        // known work on the exact bound worker still fences an ongoing claim.
        guard sample.startedAt > boundAt else {
            if root.hasKnownWorkOnAttachedWorker(in: sample.rows) { noteContinueConflict() }
            return
        }
        if root.hasDifferentWorker(in: sample.rows, scope: .roster) {
            resetContinueAttachment()
        } else if root.idleRow(in: sample.rows, scope: .roster) == nil {
            noteContinueConflict()
        }
    }

    private func reconcileUnknownContinueDelivery(_ sample: ContinueListSample) {
        guard let root = continueEpisode?.root, let failure = continueFailure,
              continueTarget(root) != nil, continueSampleIsFresh(sample, for: failure),
              root.idleRow(in: sample.rows, scope: .roster) != nil else {
            continueUnknownIdleCheckpoint = nil
            return
        }
        let eligible = continuePendingPrompts.filter { token, pending in
            guard let unknownAt = pending.deliveryUnknownAt, inFlightSends[token] == nil else { return false }
            return pending.identity.durableID == root.durableID && pending.identity.liveID == root.liveID
                && pending.dispatchUptime < unknownAt && unknownAt < failure.settledAt
        }
        guard !eligible.isEmpty else {
            continueUnknownIdleCheckpoint = nil
            return
        }
        guard let first = continueUnknownIdleCheckpoint, first.failureID == failure.id else {
            continueUnknownIdleCheckpoint = (failure.id, .now)
            return
        }
        // Overlapping reads cannot establish two successive observations of idle.
        guard sample.startedAt > first.receivedAt else { return }
        for token in eligible.keys { continuePendingPrompts.removeValue(forKey: token) }
        continueUnknownIdleCheckpoint = nil
        pruneConsumedContinueEchoes()
    }

    func applyRosterSnapshot(_ snapshot: RosterSnapshot) {
        hasLoadedRoster = true
        let firstReceipt = snapshot.requestOrder.map(receiveContinueRoster(order:)) ?? false
        if firstReceipt, snapshot.failure == nil, let sample = snapshot.continueSample { observeContinueRoster(sample) }
        if let order = snapshot.requestOrder {
            if order > appliedRosterOrder {
                appliedRosterOrder = order
                rosterFailure = snapshot.failure
                staffFailure = snapshot.staffFailure
                if firstReceipt, snapshot.failure == nil, snapshot.rowOrder == order,
                   let sample = snapshot.continueSample {
                    reconcileUnknownContinueDelivery(sample)
                } else {
                    continueUnknownIdleCheckpoint = nil
                }
            }
            // Failures can deliver an unseen successful row set. Apply it once,
            // independently of which request last updated the error indicator.
            guard let rowOrder = snapshot.rowOrder, rowOrder > appliedRosterRowOrder else { return }
            appliedRosterRowOrder = rowOrder
        } else {
            rosterFailure = snapshot.failure
            staffFailure = snapshot.staffFailure
        }
        let hasAuthoritativeRows = snapshot.rowOrder != nil || snapshot.failure == nil
        var replacedAttachedWorker = false
        // Publish raw proof only for this successful request, never last-good rows.
        if snapshot.requestOrder == nil || snapshot.requestOrder == appliedRosterOrder {
            continueListSample = snapshot.failure == nil ? snapshot.continueSample : nil
        }
        if rebirthEnabled {
            rebirthEvidence = snapshot.rebirthEvidence
            if snapshot.failure == nil, let evidence = snapshot.rebirthEvidence,
               let listStartedAt = snapshot.rebirthListStartedAt {
                if let target = currentTarget, let instance = rebirthAttachedInstanceID,
                   let observedAt = rebirthAttachmentObservedAt, observedAt < listStartedAt,
                   evidence.provesWorkerStopped(durableID: target.durableSessionId,
                                                liveID: target.activeSessionId, instanceID: instance) {
                    replacedAttachedWorker = true
                    rebirthHasMatchingAttach = false
                    invalidateUndispatchedRebirths()
                }
                attachedSideQuestionRuns = attachedSideQuestionRuns.filter { _, observation in
                    let owner = observation.worker
                    return owner.observedAt >= listStartedAt || !evidence.provesWorkerStopped(
                        durableID: owner.identity.durableID, liveID: owner.identity.liveID, instanceID: owner.instanceID)
                }
                for (runID, owner) in localSideQuestionWork where sideQuestionStartsInFlight[runID] == nil
                    && owner.observedAt < listStartedAt
                    && evidence.provesWorkerStopped(durableID: owner.identity.durableID,
                                                    liveID: owner.identity.liveID, instanceID: owner.instanceID) {
                    noteLocalSideQuestionSettlement(runID: runID, identity: owner.identity)
                    localSideQuestionWork.removeValue(forKey: runID)
                }
                pruneRetainedSideQuestionAttachments()
                pendingSendEvidence.removeAll { work in
                    // A local send may still be in its handshake or write,
                    // even though the worker observed at claim is now gone.
                    guard inFlightSends[work.token] == nil else { return false }
                    if work.dispatchedUptime < listStartedAt && evidence.provesWorkerStopped(
                        durableID: work.identity.durableID, liveID: work.identity.liveID, instanceID: work.workerInstanceID
                    ) { return true }
                    guard let ack = work.acknowledgedAt, ack < listStartedAt, let liveID = work.identity.liveID,
                          work.isSlashPrompt || work.queueRemovalObservedAt.map({ $0 < listStartedAt }) == true
                              || work.ambiguousEchoObservedAt.map({ $0 < listStartedAt }) == true
                    else { return false }
                    return snapshot.bots.contains { bot in
                        bot.activeSessionId == liveID && bot.durableSessionId == bot.sessionId
                            && (work.identity.durableID == nil || work.identity.durableID == bot.sessionId)
                            && evidence.idleRoot(name: bot.key, sessionId: bot.sessionId, activeSessionId: liveID) != nil
                    }
                }
                pruneConsumedPendingEchoes()
            }
            if rebirthAttachedWorkAt != nil || rebirthIdentityChangedAt != nil || rebirthObservedLiveTurnAt != nil
                || rebirthRetryAt != nil || rebirthObservedCompactionAt != nil,
               let listStartedAt = snapshot.rebirthListStartedAt, let target = currentTarget,
               snapshot.rebirthEvidence?.idleRoot(name: target.key, sessionId: target.sessionId,
                                                  activeSessionId: target.activeSessionId) != nil {
                if let observedAt = rebirthAttachedWorkAt, listStartedAt > observedAt { rebirthAttachedWorkAt = nil }
                if let changedAt = rebirthIdentityChangedAt, listStartedAt > changedAt { rebirthIdentityChangedAt = nil }
                if let turnAt = rebirthObservedLiveTurnAt, listStartedAt > turnAt { rebirthObservedLiveTurnAt = nil }
                if let retryAt = rebirthRetryAt, listStartedAt > retryAt { rebirthRetryAt = nil }
                if let compactionAt = rebirthObservedCompactionAt, listStartedAt > compactionAt { rebirthObservedCompactionAt = nil }
            }
            if hasAuthoritativeRows, let activeIDs = snapshot.rebirthEvidence?.activeDurableIDs {
                for (sessionID, operation) in rebirthOperations where !activeIDs.contains(sessionID) {
                    rebirthOperations.removeValue(forKey: sessionID)
                    forgetRebirthPendingSend(operation.token)
                }
            }
        }
        if hasAuthoritativeRows, !modelSwitchEvidence.isEmpty {
            let liveRows = Dictionary(grouping: snapshot.rawSessions.filter(\.hasLiveWorker), by: \.activeSessionId)
            for (activeID, switchEvidence) in modelSwitchEvidence {
                if let rows = liveRows[activeID] {
                    if let expected = switchEvidence.awaitingRosterConfirmation,
                       rows.count == 1, ModelIdentity(rows[0].status) == expected {
                        modelSwitchEvidence[activeID]?.awaitingRosterConfirmation = nil
                    }
                } else if !switchingModels.contains(activeID) {
                    modelSwitchEvidence.removeValue(forKey: activeID)
                }
            }
        }

        // The subagent trees follow the raw rows of every refresh (issue #50).
        // The previous forest is kept for the viewed-child reconciliation
        // below (issue #51).
        let previousForest = subagentForest
        let previousDurableIDsByRowID = durableSessionIDByRowID
        subagentForest = SubagentForest.build(rows: snapshot.rawSessions)
        // The durable-id map follows the same rows (issue #323) and is
        // replaced wholesale, like the forest.
        var durableIDsByRowID: [String: String] = [:]
        for row in snapshot.rawSessions {
            durableIDsByRowID[row.activeSessionId] =
                row.sessionId.flatMap { $0.isEmpty ? nil : $0 } ?? row.activeSessionId
        }
        durableSessionIDByRowID = durableIDsByRowID

        var stateChanged = false

        if !snapshot.renames.isEmpty {
            let before = state
            state.applyRenames(snapshot.renames)
            if state != before {
                stateChanged = true
            }
            for list in SidebarListKind.botLists {
                for rename in snapshot.renames {
                    if selectedKeys[list] == rename.from {
                        selectedKeys[list] = rename.to
                    }
                    if unreadByList[list]?.remove(rename.from) != nil {
                        unreadByList[list]?.insert(rename.to)
                    }
                    let old = SidebarEntryID(list, rename.from)
                    let new = SidebarEntryID(list, rename.to)
                    if let baseline = baselineActivityAt.removeValue(forKey: old),
                        baselineActivityAt[new] == nil
                    {
                        baselineActivityAt[new] = baseline
                    }
                    if let wasWorking = previousWorking.removeValue(forKey: old),
                        previousWorking[new] == nil
                    {
                        previousWorking[new] = wasWorking
                    }
                    if let draft = draftsByEntry.removeValue(forKey: old),
                        draftsByEntry[new] == nil
                    {
                        draftsByEntry[new] = draft
                    }
                    if let pending = pendingMessagesByEntry.removeValue(forKey: old),
                        pendingMessagesByEntry[new] == nil
                    {
                        pendingMessagesByEntry[new] = pending
                    }
                    if let sendErr = sendErrorByEntry.removeValue(forKey: old),
                        sendErrorByEntry[new] == nil
                    {
                        sendErrorByEntry[new] = sendErr
                    }
                    for (token, send) in inFlightSends where send.row == old {
                        inFlightSends[token]?.row = new
                    }
                    wakeCoordinator.rekey(from: old, to: new)
                    moveActiveWake(
                        from: old, to: new,
                        rowSessionId: snapshot.bots.first { $0.key == rename.to }?.sessionId
                    )
                }
            }
        }

        // Retired bots feed the Retired footer (issue #99); the active rows
        // stay untouched by it.
        retiredBots = snapshot.retiredBots

        var previousBots: [String: SidebarEntry] = [:]
        var nextByBotList: [SidebarListKind: [String: SidebarEntry]] = [:]
        for list in SidebarListKind.botLists {
            nextByBotList[list] = [:]
            for (key, entry) in entriesByList[list] ?? [:] {
                previousBots[key] = entry
            }
        }
        staffRoster = snapshot.staffRoster
        for entry in snapshot.bots {
            let targetList: SidebarListKind
            if staffRoster?.contains(entry.key) == true {
                targetList = .bots
            } else if entry.kind == .bots {
                targetList = SidebarListKind.botTab(for: entry.labels)
            } else {
                targetList = entry.kind.isBotList ? entry.kind : .bots
            }
            let normalized = entry.kind == targetList ? entry : entry.withKind(targetList)
            nextByBotList[targetList]?[normalized.key] = normalized
        }
        var previousBotByPostRenameKey = previousBots
        for rename in snapshot.renames {
            if let prev = previousBots[rename.from] {
                previousBotByPostRenameKey[rename.to] = prev
            }
        }
        migrateCrossTabBotRuntimeState(
            previous: previousBotByPostRenameKey,
            nextByList: nextByBotList
        )
        // Follow the renamed row for delivery and its wake wait, not a replacement session.
        for (clipID, var attempt) in transcribingVoiceClips where attempt.target.kind.isBotList {
            guard let rename = snapshot.renames.first(where: { $0.from == attempt.target.key }),
                  let renamed = SidebarListKind.botLists.lazy.compactMap({ nextByBotList[$0]?[rename.to] })
                      .first(where: { $0.sessionId == attempt.target.sessionId }) else { continue }
            attempt.target = renamed
            transcribingVoiceClips[clipID] = attempt
        }
        for list in SidebarListKind.botLists {
            entriesByList[list] = applyingRosterRows(
                list: list,
                previous: entriesByList[list] ?? [:],
                next: nextByBotList[list] ?? [:]
            )
        }
        // Archived sessions (issue #99) leave the active list and keep their
        // rows for the Archived footer; a Restore returns them through the
        // next refresh.
        let archivedKeys = Set(state.archivedSessionKeys)
        var nextSessions: [String: SidebarEntry] = [:]
        for entry in snapshot.sessions where !archivedKeys.contains(entry.key) {
            nextSessions[entry.key] = entry
        }
        for entry in snapshot.sessions where archivedKeys.contains(entry.key) {
            archivedEntries[entry.key] = entry
        }
        let previousSessions = entriesByList[.sessions] ?? [:]
        entriesByList[.sessions] = applyingRosterRows(
            list: .sessions,
            previous: previousSessions,
            next: nextSessions
        )
        if reconcileLiveOnlySessions(previous: previousSessions, next: nextSessions) {
            stateChanged = true
        }
        if hasAuthoritativeRows {
            retireProvisionalSessionsConvertedToBots(snapshot, previousSessions: previousSessions)
        }
        // Provisional rows of just-created sessions survive refreshes while
        // the roster lags and merge away once the real row appears (#36).
        reconcileProvisionalSessions()
        for list in SidebarListKind.allCases {
            recomputeSections(list)
        }
        if snapshot.failure == nil, let transcriptCache {
            let visible = Set(SidebarListKind.allCases.flatMap {
                presentedEntries(in: $0).compactMap(\.durableSessionId)
            })
            transcriptCache.retainOnly(visibleDurableSessionIds: visible)
        }
        // Pending bubbles of rows the user switched away from have no
        // attached transcript to reconcile against, so the roster's row
        // state stands in (#62). Runs before `updateUnread` refreshes
        // `previousWorking`, so the "was working, now idle" signal refers to
        // the previous refresh.
        reconcileDetachedPendingMessages()

        // Resolve each list's selection: restore the saved selection on initial
        // load, or fall back to the first ordered row when the selected row is
        // gone (requirements/system/identity.md, #24). Each list keeps its own selection.
        for list in SidebarListKind.allCases {
            if resolveSelection(list) {
                stateChanged = true
            }
        }
        // Also reload when a selected bot keeps its key but changes session.
        syncVoiceClipsForSelection()

        // Update unread indicators across both lists.
        for list in SidebarListKind.allCases {
            if updateUnread(list) {
                stateChanged = true
            }
        }

        if stateChanged {
            persistState()
        }

        // The red dots depend on the fresh rows AND the fresh sidebar entries
        // (issue #50), so they recompute last.
        recomputeSubagentFailureFlags()

        // The child view follows the fresh tree: a deleted viewed child
        // falls back to its parent, a finished one switches to the summary
        // page, and the child attachment follows the worker axis (issue #51).
        reconcileViewedChildAfterRoster(
            previousForest: previousForest, previousDurableIDsByRowID: previousDurableIDsByRowID
        )
        syncChildAttachment(trigger: .roster)

        // A dwell of a row that came online (or vanished) ends here; a row
        // still offline keeps counting (the timer is not restarted, and a
        // failed wake never auto-restarts, #83).
        updateSelectionTiming(selectedEntry, passive: true)
        wakeCoordinator.rosterRefreshed(selectedEntry: selectedEntry)

        syncStatusActionState()
        syncAttachmentForSelection(forceReconnect: replacedAttachedWorker, trigger: .roster)
        if snapshot.failure == nil { recordFirstRoster() }

        // A failed refresh can project an unseen last-good row set above, but
        // isn't a new observation. The metrics sink only builds counts when due.
        if snapshot.failure == nil {
            rpcMetrics?.sampleSidebarInventory {
                let retained = SidebarInventory.retainedCounts(
                    snapshot: snapshot,
                    archivedKeys: state.archivedSessionKeys,
                    visibleBots: activeBots,
                    visibleSessions: presentedEntries(in: .sessions)
                )
                return SidebarInventory { list in
                    let (counts, online) = tabTally(for: list, countOnline: true)
                    return SidebarInventory.Counts(
                        total: counts.total + retained[list, default: 0],
                        visible: counts.total,
                        online: online,
                        running: counts.running,
                        unread: counts.attention
                    )
                }
            }
        }
    }

    /// Retire provisional Sessions rows whose session the roster now lists as
    /// a bot row — keyed by the durable id, or by the live id of a plain alias
    /// row — so the provisional merge does not resurrect them in Sessions.
    /// Identity is verified against the daemon's own live root row, never a
    /// bot name or a replacement worker.
    private func retireProvisionalSessionsConvertedToBots(
        _ snapshot: RosterSnapshot, previousSessions: [String: SidebarEntry]
    ) {
        let plainDurableIDs = Set(previousSessions.values.compactMap(\.durableSessionId))
        let liveRoots = snapshot.rawSessions.filter { $0.hasLiveWorker && $0.rlmDepth == 0 }
        let liveRows = Dictionary(grouping: liveRoots, by: \.activeSessionId)
        for row in snapshot.sessions + snapshot.bots {
            guard let durableID = row.durableSessionId else { continue }
            if let liveID = row.activeSessionId, let matches = liveRows[liveID], matches.count == 1,
               matches[0].sessionId == durableID {
                let plainAlias = previousSessions[liveID].flatMap {
                    $0.durableSessionId == nil && $0.activeSessionId == liveID ? $0 : nil
                }
                if let plainAlias, row.kind.isBotList {
                    provisionalSessions.removeValue(forKey: plainAlias.key)
                }
            }
            guard row.kind.isBotList else { continue }
            if plainDurableIDs.contains(durableID) {
                provisionalSessions.removeValue(forKey: durableID)
            }
        }
    }

    /// Migrates in-memory runtime state when an active bot changes sidebar tab
    /// (`B <-> L <-> C`) due to a `fleet.json` label edit while running.
    /// Row-owned drafts follow the bot across tabs; session-scoped work
    /// (in-flight sends, pending bubbles, send/wake state, active voice/side-question
    /// targets, unread baselines) follows only when `sessionId` matches, preserving
    /// rebirth isolation. Persisted per-tab state stays independent per tab.
    private func migrateCrossTabBotRuntimeState(
        previous: [String: SidebarEntry],
        nextByList: [SidebarListKind: [String: SidebarEntry]]
    ) {
        for (newList, entries) in nextByList {
            for (key, nextEntry) in entries {
                guard let prevEntry = previous[key], prevEntry.kind != newList else { continue }
                let oldList = prevEntry.kind
                let old = SidebarEntryID(oldList, key)
                let new = SidebarEntryID(newList, key)

                if let draft = draftsByEntry.removeValue(forKey: old), draftsByEntry[new] == nil {
                    draftsByEntry[new] = draft
                }

                guard prevEntry.sessionId == nextEntry.sessionId else {
                    pendingMessagesByEntry.removeValue(forKey: old)
                    continue
                }

                if let pending = pendingMessagesByEntry.removeValue(forKey: old),
                    pendingMessagesByEntry[new] == nil
                {
                    pendingMessagesByEntry[new] = pending
                }
                if let sendErr = sendErrorByEntry.removeValue(forKey: old),
                    sendErrorByEntry[new] == nil
                {
                    sendErrorByEntry[new] = sendErr
                }
                for (token, send) in inFlightSends
                    where send.row == old && send.sessionId == nextEntry.sessionId
                {
                    inFlightSends[token]?.row = new
                }
                wakeCoordinator.rekey(from: old, to: new)
                moveActiveWake(from: old, to: new, rowSessionId: nextEntry.sessionId)
                if voiceTarget?.listID == old && voiceTarget?.sessionId == nextEntry.sessionId {
                    voiceTarget = nextEntry
                }
                for (clipID, var attempt) in transcribingVoiceClips
                    where attempt.target.listID == old && attempt.target.sessionId == nextEntry.sessionId
                {
                    attempt.target = nextEntry
                    transcribingVoiceClips[clipID] = attempt
                }
                let oldSideKey = SideQuestionSessionKey(row: old, sessionId: nextEntry.sessionId)
                let newSideKey = SideQuestionSessionKey(nextEntry)
                if oldSideKey != newSideKey,
                    let existingSide = sideQuestionsBySession.removeValue(forKey: oldSideKey),
                    sideQuestionsBySession[newSideKey] == nil
                {
                    sideQuestionsBySession[newSideKey] = existingSide
                }
                if unreadByList[oldList]?.remove(key) != nil {
                    unreadByList[newList, default: []].insert(key)
                }
                if let baseline = baselineActivityAt.removeValue(forKey: old),
                    baselineActivityAt[new] == nil
                {
                    baselineActivityAt[new] = baseline
                }
                if let wasWorking = previousWorking.removeValue(forKey: old),
                    previousWorking[new] == nil
                {
                    previousWorking[new] = wasWorking
                }
            }
        }
    }

    /// Applies a fresh roster snapshot's rows to one list: pending bubbles
    /// die with the session they were sent to (rebirth, requirements/system/identity.md), and a just-woken
    /// row's live state overlays until the refresh confirms it (#62).
    private func applyingRosterRows(
        list: SidebarListKind,
        previous: [String: SidebarEntry],
        next: [String: SidebarEntry]
    ) -> [String: SidebarEntry] {
        for (key, entry) in next {
            if let old = previous[key], old.sessionId != entry.sessionId {
                pendingMessagesByEntry.removeValue(forKey: SidebarEntryID(list, key))
            }
        }
        return wakeCoordinator.applyingOverlay(list: list, previous: previous, next: next)
    }

    /// Restores or repairs one list's selection. Returns true when persisted
    /// state changed.
    private func resolveSelection(_ list: SidebarListKind) -> Bool {
        // Sorting the presentation is only needed when choosing a fallback.
        if selectedEntry(in: list) != nil { return false }
        let orderedFirst = presentedEntries(in: list).first?.key
        var listState = state.listState(list)
        var changed = false

        if selectedKeys[list] == nil {
            if let saved = listState.selected, presentedEntry(forKey: saved, in: list) != nil {
                selectedKeys[list] = saved
            } else if let first = orderedFirst {
                selectedKeys[list] = first
                if listState.selected != first {
                    listState.selected = first
                    changed = true
                }
            }
        } else {
            selectedKeys[list] = orderedFirst
            if listState.selected != orderedFirst {
                listState.selected = orderedFirst
                changed = true
            }
        }

        if changed {
            state.updateList(list, with: listState)
        }
        return changed
    }

    /// Updates the unread dots of one list. Returns true when persisted state changed.
    private func updateUnread(_ list: SidebarListKind) -> Bool {
        let entries = Array((entriesByList[list] ?? [:]).values)
        let activeKeys = Set(entries.map(\.key))
        unreadByList[list] = (unreadByList[list] ?? []).intersection(activeKeys)

        var listState = state.listState(list)
        var changed = false
        // A session shown in Bots is viewed under its canonical Sessions key.
        let viewedKey = (selectedEntry?.kind == list) ? selectedEntry?.key : nil

        for entry in entries {
            let id = SidebarEntryID(list, entry.key)
            let wasWorking = previousWorking[id] ?? false
            previousWorking[id] = entry.isWorking

            if entry.key == viewedKey {
                unreadByList[list]?.remove(entry.key)
                baselineActivityAt.removeValue(forKey: id)
                let seenCandidate = latestTimestamp(
                    now(),
                    entry.lastActivityAt,
                    (loadedTarget == id) ? conversation.lastAssistantReplyAt : nil
                )
                if listState.lastSeenAt[entry.key] == nil || listState.lastSeenAt[entry.key]! < seenCandidate {
                    listState.recordSeen(entry.key, at: seenCandidate)
                    changed = true
                }
                continue
            }

            if let seenAt = listState.lastSeenAt[entry.key] {
                if let activity = entry.lastActivityAt, activity > seenAt {
                    unreadByList[list]?.insert(entry.key)
                } else if wasWorking && !entry.isWorking {
                    unreadByList[list]?.insert(entry.key)
                }
            } else {
                if let baseline = baselineActivityAt[id] {
                    if let activity = entry.lastActivityAt, activity > baseline {
                        unreadByList[list]?.insert(entry.key)
                    } else if wasWorking && !entry.isWorking {
                        unreadByList[list]?.insert(entry.key)
                    }
                } else if let activity = entry.lastActivityAt {
                    baselineActivityAt[id] = activity
                } else if wasWorking && !entry.isWorking {
                    unreadByList[list]?.insert(entry.key)
                }
            }
        }

        if changed {
            state.updateList(list, with: listState)
        }
        return changed
    }

    // MARK: - Root conversation timing

    private var timingMetrics: DaemonRPCMetrics? {
        guard let rpcMetrics, rpcMetrics.exporter != nil else { return nil }
        return rpcMetrics
    }

    private func recordFirstRoster() {
        guard let started = firstRosterStarted, let metrics = timingMetrics else { return }
        hasRecordedFirstRoster = true
        firstRosterStarted = nil
        metrics.recordSelection(phase: .firstRoster, start: .launch, outcome: .ok,
                                seconds: DaemonRPCMetrics.elapsedSeconds(from: started, to: conversationTimingClock.now()))
    }

    private func updateSelectionTiming(_ entry: SidebarEntry?, passive: Bool = false) {
        guard let metrics = timingMetrics else { return }
        let identity = entry.map(TimedSelectionIdentity.init)
        guard identity != timedSelectionIdentity else { return }
        selectionTiming?.cancel()
        wakeTiming?.cancel()
        wakeTiming = nil
        timedSelectionIdentity = identity
        selectionTiming = nil
        if let entry {
            let start: SelectionStart = !hasTimedSelection ? .launch : (entry.isOnline ? .online : .offline)
            hasTimedSelection = true
            let selection = SelectionTiming(metrics: metrics, clock: conversationTimingClock, start: start)
            selectionTiming = selection
            if passive, !entry.isOnline, entry.durableSessionId.flatMap({ transcriptCache?.entry(durableSessionId: $0) }) == nil {
                selection.installed(.offlineIdle)
            }
        }
        timingPresentationRevision &+= 1
    }

    private func openTimedWake(_ entry: SidebarEntry, mayInstall: () -> Bool = { true }) async throws -> String {
        let isCurrent = {
            self.currentBotOrSessionEntry(for: entry).map { $0.sessionId == entry.sessionId } ?? true
        }
        guard let metrics = timingMetrics, timedSelectionIdentity == TimedSelectionIdentity(entry)
            else { return try await wakeCoordinator.wake(entry: entry, isCurrent: { isCurrent() && mayInstall() }) }
        let selection = selectionTiming
        selection?.begin(.wake)
        wakeTiming?.cancel()
        let trace = AttachTrace(metrics: metrics, trigger: .wake, clock: conversationTimingClock, wakeOnly: true)
        wakeTiming = trace
        defer { if wakeTiming === trace { wakeTiming = nil } }
        do {
            let liveID = try await wakeCoordinator.wake(entry: entry, isCurrent: { isCurrent() && mayInstall() })
            trace.finishWake()
            selection?.end(.wake)
            return liveID
        } catch {
            let outcome = AttachTrace.outcome(for: error)
            trace.fail(outcome)
            selection?.fail(outcome)
            throw error
        }
    }

    private func beginAttachTiming(_ trigger: AttachTrigger) -> AttachTrace? {
        guard let metrics = timingMetrics else { return nil }
        cancelAttachTiming()
        selectionTiming?.hasStartedAttach = true
        let trace = AttachTrace(metrics: metrics, trigger: trigger, clock: conversationTimingClock)
        attemptTiming = trace
        timingPresentationRevision &+= 1
        return trace
    }

    private func cancelAttachTiming() {
        guard let trace = attemptTiming else { return }
        trace.cancel()
        attemptTiming = nil
        timingPresentationRevision &+= 1
    }

    private func stopConversationTiming() {
        guard let metrics = timingMetrics else { return }
        if let started = firstRosterStarted {
            metrics.recordSelection(phase: .firstRoster, start: .launch, outcome: .cancelled,
                                    seconds: DaemonRPCMetrics.elapsedSeconds(from: started, to: conversationTimingClock.now()))
            firstRosterStarted = nil
            hasRecordedFirstRoster = true
        }
        selectionTiming?.cancel()
        selectionTiming = nil
        timedSelectionIdentity = nil
        wakeTiming?.cancel()
        wakeTiming = nil
        observedSpinner = nil
    }

    private func recordInstalledConversation(_ trace: AttachTrace?, selection: SelectionTiming?) {
        guard let trace else { return }
        trace.end(.load)
        trace.installed()
        selection?.installed(conversation.items.isEmpty ? .empty : .transcript)
        timingPresentationRevision &+= 1
    }

    private func recordAttachFailure(_ error: any Error, trace: AttachTrace?, selection: SelectionTiming?) {
        guard let trace else { return }
        let outcome = AttachTrace.outcome(for: error)
        trace.fail(outcome)
        selection?.fail(trace.failureOutcome ?? outcome)
    }

    /// The root view supplies the same spinner eligibility it renders. A key
    /// change is observed even when two attempts reuse one view instance.
    public func conversationPresentation(showingSpinner: Bool) -> ConversationPresentation? {
        guard timingMetrics != nil else { return nil }
        _ = timingPresentationRevision
        let attached: Bool
        if case .attached = connectionState { attached = true } else { attached = false }
        return ConversationPresentation(
            attempt: attached ? attemptTiming?.id : nil,
            selection: selectionTiming?.readyToPresent == true ? selectionTiming?.id : nil,
            spinner: showingSpinner ? attemptTiming?.id : nil
        )
    }

    public func observeConversationPresentation(_ presentation: ConversationPresentation?) {
        guard timingMetrics != nil else { return }
        if observedSpinner?.id != presentation?.spinner {
            observedSpinner?.end(.attachingVisible)
            observedSpinner = nil
            if let trace = attemptTiming, trace.id == presentation?.spinner {
                trace.begin(.attachingVisible)
                observedSpinner = trace
            }
        }
    }

    public func finishConversationPresentation(_ presentation: ConversationPresentation) {
        guard !isViewingSubagentChild else { return }
        if let trace = attemptTiming, trace.id == presentation.attempt { trace.end(.present) }
        if let selection = selectionTiming, selection.id == presentation.selection { selection.presented() }
    }

    // MARK: - Attachment & streaming

    private func isLoadedSession(_ entry: SidebarEntry) -> Bool {
        if let durable = entry.durableSessionId, let loaded = loadedDurableSessionId {
            return durable == loaded
        }
        return loadedTarget == entry.listID && loadedSessionId == entry.sessionId
    }

    private func publishSavedTranscript(for entry: SidebarEntry) {
        guard let durableID = entry.durableSessionId,
              !archivingSessionIDs.contains(durableID), !retiringBotSessionIDs.contains(durableID),
              let saved = transcriptCache?.entry(durableSessionId: durableID) else { return }
        conversation.replace(with: saved.conversation)
        presentedSavedTranscript = saved
        transcriptSource = .saved
        selectionTiming?.savedCopyInstalled()
        timingPresentationRevision &+= 1
    }

    private func clearSavedTranscript() {
        guard transcriptSource == .saved else { return }
        resetSavedTranscriptPresentation()
        conversation.replace(with: ConversationModel())
        transcriptSource = .none
    }

    private func resetSavedTranscriptPresentation() {
        savedTagTask?.cancel()
        savedTagTask = nil
        presentedSavedTranscript = nil
        savedTranscriptRefreshError = nil
        showsSavedTranscriptUpdatingTag = false
        rejectedSavedTranscript = false
    }

    private func removeSavedTranscript(durableID: String) {
        transcriptCache?.remove(durableSessionId: durableID)
        if loadedDurableSessionId == durableID { clearSavedTranscript() }
    }

    private func delaySavedTranscriptUpdatingTag() {
        guard transcriptSource == .saved, savedTagTask == nil else { return }
        let sleep = self.sleep
        savedTagTask = Task { [weak self] in
            do { try await sleep(0.3) } catch { return }
            guard !Task.isCancelled, let self, self.transcriptSource == .saved else { return }
            self.showsSavedTranscriptUpdatingTag = true
        }
    }

    private func recordSavedTranscriptRefreshFailure(_ reason: String) {
        if transcriptSource == .saved { savedTranscriptRefreshError = reason }
    }

    private func syncAttachmentForSelection(forceReconnect: Bool, refreshContextOnAttach: Bool = true,
                                            trigger: AttachTrigger = .selection, sidebarNavigation: Bool = false) {
        let selectedDurableID = selectedEntry?.durableSessionId
        refuseGuarded(.otherRootSelected) { $0.token.facts.durableSessionId != selectedDurableID }
        guard let entry = selectedEntry else {
            teardownAttachment(resetConversation: true, retainSideQuestionListener: sidebarNavigation && !forceReconnect)
            loadedTarget = nil
            loadedSessionId = nil
            loadedDurableSessionId = nil
            rootGenerationRing = []
            rootGenerationRingLiveID = nil
            connectionState = .none
            return
        }

        guard let activeSessionId = entry.activeSessionId, entry.isOnline else {
            let sameLoadedSession = isLoadedSession(entry)
            teardownAttachment(resetConversation: !sameLoadedSession,
                               retainSideQuestionListener: sidebarNavigation && !forceReconnect && !sameLoadedSession)
            // The generation ring belongs to the row: leaving the row clears
            // it, staying on it keeps the committed generations (#331).
            if !sameLoadedSession {
                rootGenerationRing = []
                rootGenerationRingLiveID = nil
                publishSavedTranscript(for: entry)
            }
            savedTagTask?.cancel()
            savedTagTask = nil
            showsSavedTranscriptUpdatingTag = false
            loadedTarget = entry.listID
            loadedSessionId = entry.sessionId
            loadedDurableSessionId = entry.durableSessionId
            connectionState = .offline
            contextStatsGeneration &+= 1
            contextStats = nil
            // Going offline drops the heartbeat fetch's result too (issue #111).
            heartbeatJobs = []
            heartbeatError = nil
            return
        }

        let target = AttachTarget(
            list: entry.kind,
            key: entry.key,
            sessionId: entry.sessionId,
            activeSessionId: activeSessionId,
            durableSessionId: rebirthEnabled ? entry.durableSessionId : nil
        )
        if let root = continueEpisode?.root, entry.durableSessionId != root.durableID {
            resetContinueAttachment()
        }

        if !forceReconnect, currentTarget == target {
            switch connectionState {
            case .attaching, .attached, .reconnecting:
                return
            case .none, .offline, .error:
                // A roster tick retries a failed first attach only once the
                // error-state backoff allows it; a manual Retry, another row,
                // or a new live id attaches at once (#331).
                if case .error = connectionState, trigger == .roster,
                   let failedAt = attachRetryFailedAt,
                   now().timeIntervalSince(failedAt)
                       < ReconnectBackoff.delay(base: reconnectDelay, attempt: attachRetryAttempts) {
                    return
                }
            }
        }

        if currentTarget != target {
            attachRetryAttempts = 0
            attachRetryFailedAt = nil
        }
        let isNewSession = !isLoadedSession(entry)
        teardownAttachment(resetConversation: isNewSession,
                           retainSideQuestionListener: sidebarNavigation && !forceReconnect && isNewSession)
        if isNewSession {
            rootGenerationRing = []
            rootGenerationRingLiveID = nil
            publishSavedTranscript(for: entry)
        }
        loadedTarget = entry.listID
        loadedSessionId = entry.sessionId
        loadedDurableSessionId = entry.durableSessionId
        currentTarget = target

        // The first attach belongs to the selection, even when its row was
        // restored by the roster. Subsequent poll-driven attempts are roster retries.
        let startTrigger = trigger == .roster && selectionTiming?.hasStartedAttach == false ? .selection : trigger
        beginAttach(
            request: AttachRequest(target: target, durableSessionId: entry.durableSessionId, trigger: startTrigger),
            isReconnect: false,
            refreshContextOnAttach: refreshContextOnAttach
        )
    }

    private func beginAttach(request: AttachRequest, isReconnect: Bool, refreshContextOnAttach: Bool = true) {
        let target = request.target
        let trace = beginAttachTiming(request.trigger)
        let selection = selectionTiming
        attachmentChanged()
        attachGeneration += 1
        let generation = attachGeneration
        rootSideQuestionObservationRoute = LocalWorkIdentity(durableID: request.durableSessionId,
                                                              liveID: target.activeSessionId)
        // Any new attach supersedes a pending worker replacement.
        workerReplacementScheduledGeneration = nil
        attachTask?.cancel()

        if !isReconnect {
            connectionState = .attaching
        }

        delaySavedTranscriptUpdatingTag()
        let attacher = self.attacher
        let priorEventGenerations = rootGenerationRingLiveID == target.activeSessionId ? rootGenerationRing : []

        // Issue #71: frames hop to the main actor through the coalescer, not
        // one Task per frame (streaming bursts otherwise peg the main thread).
        let eventCoalescer = DaemonFrameCoalescer(
            deliverMeasured: { [weak self] frame, firstReceipt, drops in
                self?.handleLiveEvent(frame, firstReceipt: firstReceipt, drops: drops,
                                      generation: generation, target: target)
            },
            collapsible: Self.isCollapsibleStreamingUpdate
        )

        attachTask = Task { @MainActor [weak self] in
            do {
                // The root never sends a resume cursor: every root attach
                // requests a fresh full snapshot (#331).
                let result = try await attacher.attach(
                    activeSessionId: target.activeSessionId,
                    resumeCursor: nil,
                    trace: trace,
                    durableSessionId: request.durableSessionId,
                    priorEventGenerations: priorEventGenerations,
                    onEvent: { frame in
                        eventCoalescer.enqueue(frame)
                    },
                    onDisconnect: { [weak self] in
                        eventCoalescer.noteDisconnect { [weak self] in
                            self?.handleUnexpectedDisconnect(generation: generation, target: target)
                        }
                    }
                )

                guard let self else {
                    await result.handle.detach()
                    return
                }
                await self.commitAttach(
                    request: request,
                    result: result,
                    generation: generation,
                    trace: trace,
                    selection: selection,
                    refreshContextOnAttach: refreshContextOnAttach,
                    eventCoalescer: eventCoalescer
                )
            } catch {
                guard let self, self.attachGeneration == generation, !Task.isCancelled else {
                    return
                }
                self.recordAttachFailure(error, trace: trace, selection: selection)
                self.recordSavedTranscriptRefreshFailure(String(describing: error))
                self.noteGuardedAttachFailure(request.durableSessionId)
                if isReconnect {
                    self.scheduleReconnect(
                        generation: generation,
                        target: target,
                        reason: String(describing: error)
                    )
                } else {
                    self.attachRetryAttempts += 1
                    self.attachRetryFailedAt = self.now()
                    self.connectionState = .error(String(describing: error))
                }
            }
        }
    }

    /// Install one accepted attach result in a single main-actor turn
    /// (#331): a stale result (superseded attach, changed target or durable
    /// id, cancellation) detaches once and installs nothing; otherwise the
    /// model installs through the replacement planner (which degenerates to
    /// a first install over a fresh model), the shared post-attach work
    /// runs, and event delivery starts. Work that can await runs after the
    /// turn.
    private func commitAttach(
        request: AttachRequest,
        result: AttachResult,
        generation: UInt64,
        trace: AttachTrace?,
        selection: SelectionTiming?,
        refreshContextOnAttach: Bool,
        eventCoalescer: DaemonFrameCoalescer
    ) async {
        let target = request.target
        // X→Y durable change while the attach was in flight makes the older
        // result stale; unknown→known changes nothing (#331).
        let durableStale = request.durableSessionId != nil
            && Self.rowDurableSessionID(for: target, entry: selectedEntry) != nil
            && request.durableSessionId != Self.rowDurableSessionID(for: target, entry: selectedEntry)
        guard attachGeneration == generation, currentTarget == target, !Task.isCancelled, !durableStale else {
            await result.handle.detach()
            return
        }

        if let saved = presentedSavedTranscript {
            let snapshot = result.snapshot
            let worker = snapshot.snapshot["summary"]?["workerInstanceId"]?.stringValue
            let regressed = snapshot.activeSessionId == saved.liveSessionId
                && worker == saved.workerInstanceId
                && snapshot.lastEventGeneration == saved.lastEventGeneration
                && (snapshot.lastEventSequence ?? 0) < (saved.lastEventSequence ?? 0)
            if snapshot.proof?.proven != true || regressed {
                if let id = request.durableSessionId { transcriptCache?.remove(durableSessionId: id) }
                let reason = regressed ? "The snapshot is older than the saved copy." : "The snapshot could not be verified."
                rejectedSavedTranscript = true
                recordSavedTranscriptRefreshFailure(reason)
                noteGuardedAttachFailure(request.durableSessionId, rejected: true)
                recordAttachFailure(DaemonClient.ClientError.snapshotFailed(reason), trace: trace, selection: selection)
                attachRetryAttempts += 1
                attachRetryFailedAt = now()
                connectionState = .error(reason)
                await result.handle.detach()
                return
            }
        }

        trace?.beginLoad()
        let replacedHandle = activeHandle
        let settlementRoute = Self.sideQuestionRoute(request, snapshot: result.snapshot)
        if let settlementRoute { rootSideQuestionObservationRoute = settlementRoute }
        rootAttachment = RootAttachment(generation: generation, handle: result.handle, coalescer: eventCoalescer,
                                        sideQuestionRoute: settlementRoute)
        workerReplacementScheduledGeneration = nil
        // Every root install goes through the replacement planner: identical
        // content keeps the published revision, append/diverged bump it, an
        // unprovable shared row raises the row epoch (so expanded state and
        // the quote pill cannot move to another row), and an empty full
        // snapshot clears the view. Reconnect retries, re-selection in the
        // error state and wake can all install over an already-loaded
        // transcript, and over a fresh model the planner degenerates to a
        // first install. The child path keeps `load`. The new snapshot's
        // header decides the working state (#331).
        if let transcriptCache, let id = request.durableSessionId {
            let loaded = ConversationModel(snapshot: result.snapshot)
            conversation.replace(with: loaded)
            if !archivingSessionIDs.contains(id), !retiringBotSessionIDs.contains(id) {
                transcriptCache.store(durableSessionId: id, snapshot: result.snapshot, conversation: loaded)
            }
        } else {
            conversation.replace(snapshot: result.snapshot)
        }
        resetSavedTranscriptPresentation()
        transcriptSource = .live
        Self.commitGenerationRing(&rootGenerationRing, owner: &rootGenerationRingLiveID,
                                  liveID: target.activeSessionId, snapshot: result.snapshot)
        // Children that finished before this attach left their
        // terminal notices in the history: harvest their answer
        // previews for the child summary pages (issue #51), keyed by
        // the verified root's identity (issue #323).
        for message in result.snapshot.messages {
            captureChildTerminalNotice(
                message: message,
                parentIDs: [rootNoticeParentID(for: target)]
            )
        }
        // The thinking-level menu needs the session's supported levels
        // (issue #38); absent in older snapshots.
        reportedThinkingLevels = Self.thinkingLevels(from: result.snapshot)
        bindContinueAttachment(result.snapshot, target: target, durableID: request.durableSessionId)
        if let root = continueEpisode?.root {
            reconcileContinuePendingPrompts(from: result.snapshot, root: root)
        }
        captureRebirthAttachHint(from: result.snapshot)
        reconcilePendingSendEvidence(from: result.snapshot, target: target)
        connectionState = .attached
        recordGuardedCommit(result.snapshot, durableID: request.durableSessionId, generation: generation)
        reconnectAttempts = 0
        attachRetryAttempts = 0
        attachRetryFailedAt = nil
        reconcilePendingMessages(for: SidebarEntryID(target.list, target.key))
        markEntrySeen(SidebarEntryID(target.list, target.key))
        recordInstalledConversation(trace, selection: selection)
        result.handle.startDeliveringEvents()

        // The replaced handle detaches once, outside the install turn.
        if let replacedHandle {
            await replacedHandle.detach()
        }

        // The context item follows the (possibly new) attached
        // session (issue #42), including rebirths and reconnects;
        // the ⏱ item's heartbeats follow the same refresh (issue
        // #111).
        if refreshContextOnAttach, attachGeneration == generation {
            await loadContextStats(
                for: SidebarEntryID(target.list, target.key),
                activeSessionId: target.activeSessionId,
                sessionId: target.sessionId
            )
        }
        await loadHeartbeats()
        trace?.end(.postAttach)
    }

    /// Freeze provenance before delivery starts. A verified attach may
    /// identify the store even if its name is not eligible for Rebirth.
    private static func sideQuestionRoute(_ request: AttachRequest, snapshot: DaemonSnapshot) -> LocalWorkIdentity? {
        let liveID = request.target.activeSessionId
        let requestedDurableID = request.durableSessionId
        let header = snapshot.snapshot
        let state = header["state"], summary = header["summary"]
        let claimedStore = state?["sessionId"]?.stringValue
        let claimedSummaryStore = summary?["sessionId"]?.stringValue
        if let requestedDurableID,
           [claimedStore, claimedSummaryStore].compactMap({ $0 }).contains(where: { !$0.isEmpty && $0 != requestedDurableID }) {
            return nil
        }
        let verifiedStore: String?
        if snapshot.hasVerifiedAttachIdentity, snapshot.activeSessionId == liveID,
           header["activeSessionId"] == .string(liveID), state?["activeSessionId"] == .string(liveID),
           summary?["activeSessionId"] == .string(liveID), let claimedStore, !claimedStore.isEmpty,
           claimedStore == claimedSummaryStore {
            verifiedStore = claimedStore
        } else {
            verifiedStore = nil
        }
        return LocalWorkIdentity(durableID: requestedDurableID ?? verifiedStore, liveID: liveID)
    }

    /// The selected row's raw durable session id when it still matches
    /// `target` (#331).
    private static func rowDurableSessionID(for target: AttachTarget, entry: SidebarEntry?) -> String? {
        guard let entry,
              entry.listID == SidebarEntryID(target.list, target.key),
              entry.sessionId == target.sessionId,
              entry.activeSessionId == target.activeSessionId
        else { return nil }
        return entry.durableSessionId
    }

    /// The generation ring holds the last (at most 4) generations committed
    /// for the current live id; the newest entry is the current one. A
    /// snapshot without a generation clears it: nothing is called proven
    /// and frames display as today (#331).
    private static func commitGenerationRing(
        _ ring: inout [String], owner: inout String?, liveID: String?, snapshot: DaemonSnapshot
    ) {
        if owner != liveID {
            ring = []
            owner = liveID
        }
        guard let generation = snapshot.lastEventGeneration, !generation.isEmpty else {
            ring = []
            return
        }
        ring.removeAll { $0 == generation }
        ring.append(generation)
        if ring.count > 4 {
            ring.removeFirst(ring.count - 4)
        }
    }

    private static func rootAttachmentTopologyChanged(_ frame: DaemonEventFrame, liveID: String?) -> Bool {
        guard let liveID else { return false }
        return (frame.type == "session_binding" && frame.value["previousActiveSessionId"] == .string(liveID))
            || (frame.activeSessionId == liveID
                && ["session_replaced", "session_resynced", "session_attached", "session_detached"].contains(frame.type))
    }

    private func handleLiveEvent(
        _ frame: DaemonEventFrame,
        firstReceipt: ContinuousClock.Instant,
        drops: Int,
        generation: UInt64,
        target: AttachTarget
    ) {
        if let retained = retainedSideQuestionAttachments[generation] {
            handleRetainedSideQuestionEvent(frame, retained: retained)
            return
        }
        guard attachGeneration == generation, currentTarget == target else { return }
        let bindingChanged = frame.type == "session_binding"
            && frame.value["previousActiveSessionId"] == .string(target.activeSessionId)
        if bindingChanged || frame.type == "daemon_closing"
            || ((frame.activeSessionId == nil || frame.activeSessionId == target.activeSessionId)
                && ["session_replaced", "session_resynced", "session_attached", "session_detached", "session_closed"].contains(frame.type)) {
            refuseGuarded(.attachmentRevoked) { $0.token.currentAttachment?.attachGeneration == generation }
        }
        // The upstream topology reset covers both binding and topology
        // changes (see `rootAttachmentTopologyChanged`); the guarded-send
        // revocation above is the #319 addition.
        if Self.rootAttachmentTopologyChanged(frame, liveID: target.activeSessionId) {
            rootAttachment?.sideQuestionRoute = nil
            resetContinueAttachment()
            if rebirthEnabled {
                // The replacement notice cannot establish a new attachment.
                rebirthHasMatchingAttach = false
                rebirthIdentityChangedAt = .now
                invalidateUndispatchedRebirths()
                return
            }
        }
        // Read activity broadcasts without projecting another client's thread.
        if frame.type == "side_question_event" {
            observeAttachedSideQuestion(frame, generation: generation)
            return
        }

        // A bare `heartbeats_changed` broadcast: refetch the selected entry's
        // heartbeats — the ⏱ popover's list while it is open (issue #38) and,
        // since issue #111, the status bar's ⏱ item even with the popover
        // closed, so created/deleted heartbeats appear and disappear live. It
        // is not a session transcript event.
        if frame.type == "heartbeats_changed" {
            if isHeartbeatPopoverOpen || selectedEntry?.isOnline == true {
                Task { await loadHeartbeats() }
            }
            // While a child detail view is open, the same broadcast also
            // refreshes the viewed child's ⏱ readout (issue #464). The
            // daemon sends the frame bare (no session id); when it does name
            // one, refetch only if it resolves to the viewed child — and the
            // landing guard in `loadChildHeartbeats` makes even a needless
            // refetch harmless.
            if let child = viewedSubagentChild {
                let namesViewedChild: Bool
                if let frameID = frame.activeSessionId, !frameID.isEmpty {
                    namesViewedChild = durableSubagentID(forRowID: frameID)
                        == durableSubagentID(forRowID: child.id)
                } else {
                    namesViewedChild = true
                }
                if namesViewedChild {
                    Task { await loadChildHeartbeats() }
                }
            }
            return
        }

        if frame.type == "daemon_closing" {
            handleUnexpectedDisconnect(generation: generation, target: target)
            return
        }

        if frame.type == "session_closed" {
            guard frame.activeSessionId == target.activeSessionId else { return }
            // Rust's explicit kill clears the lane before this notice.
            // A shutdown/recovery close is not a delivery/cancel receipt.
            if frame.value["reason"] == .string("killed") {
                if let root = continueEpisode?.root, root.liveID == target.activeSessionId {
                    continuePendingPrompts = continuePendingPrompts.filter { token, pending in
                        inFlightSends[token] != nil || pending.identity.liveID != root.liveID
                            || pending.workerID != root.workerID
                    }
                    pruneConsumedContinueEchoes()
                }
                pendingSendEvidence.removeAll {
                    $0.identity.liveID == target.activeSessionId && inFlightSends[$0.token] == nil
                }
                pruneConsumedPendingEchoes()
            }
            if tracksSideQuestionWork, let closingIdentity = rootAttachment?.sideQuestionRoute {
                attachedSideQuestionRuns = attachedSideQuestionRuns.filter {
                    !Self.sameSideQuestionRoute($0.key.identity, closingIdentity)
                }
                for (runID, owner) in localSideQuestionWork where sideQuestionStartsInFlight[runID] == nil
                    && Self.sameSideQuestionRoute(owner.identity, closingIdentity) {
                    noteLocalSideQuestionSettlement(runID: runID, identity: owner.identity)
                    localSideQuestionWork.removeValue(forKey: runID)
                }
                pruneRetainedSideQuestionAttachments()
            }
            _ = conversation.apply(frame)
            projectTurnLatency()
            stopTracingAttachment(activeOutcome: .aborted)
            let handle = activeHandle
            rootAttachment = nil
            currentTarget = nil
            connectionState = .offline
            attachmentChanged()
            if !rebirthEnabled {
                contextStatsGeneration &+= 1
                contextStats = nil
            }
            heartbeatJobs = []
            heartbeatError = nil
            if let handle {
                Task { await handle.detach() }
            }
            Task { [weak self] in
                await self?.refreshNow()
            }
            return
        }

        // Root event admission (#331): one check before every other use of a
        // `session_event` frame. Other or missing live ids, sequences at or
        // below the watermark, and generations of earlier attachments of
        // this live id are ignored; an unknown generation means the worker
        // was replaced (one fresh full attach, paced for repeats).
        if frame.type == "session_event" {
            switch Self.admitSessionEvent(
                frame: frame,
                activeSessionId: target.activeSessionId,
                generationRing: rootGenerationRing,
                watermarkGeneration: conversation.lastEventGeneration,
                watermarkSequence: conversation.lastEventSequence
            ) {
            case .use: break
            case .ignore: return
            case .unknownGeneration:
                scheduleWorkerReplacementReconnect(generation: generation, target: target)
                return
            }
        }

        if frame.sessionEventType == "session_info_changed" || frame.sessionEventType == "service_tier_changed" {
            refuseGuarded(.modelChanged) { $0.token.currentAttachment?.attachGeneration == generation }
        }

        // A child's terminal notice carries its final answer preview for the
        // child summary page (issue #51); the notice still renders in the
        // root transcript as before. Keyed by the verified root's durable
        // session id (issue #323).
        captureChildTerminalNotice(frame, parentIDs: [rootNoticeParentID(for: target)])
        observeContinue(frame)

        let revision = conversation.itemsRevision
        let userEcho = activeTurnTrace != nil || !waitingTurnTraces.isEmpty || !pendingSendEvidence.isEmpty
            ? conversation.traceUserEcho(in: frame) : nil
        var accepted = false
        let changed = conversation.apply(frame, accepted: &accepted)
        if accepted, frame.activeSessionId == target.activeSessionId,
           let eventType = frame.sessionEventType, eventType == "message_start" || eventType == "message_end" {
            if let message = frame.value["event"]?["message"],
               userEcho != nil || Self.slashCommandEcho(message) != nil {
                consumePendingEcho(message, target: target)
            }
        }
        if rebirthEnabled, accepted, let type = frame.sessionEventType {
            switch type {
            case "agent_end": rebirthObservedLiveTurnAt = nil
            case "agent_start", "turn_start", "tool_execution_start": rebirthObservedLiveTurnAt = .now
            case "message_start", "message_update", "message_end":
                let event = frame.value["event"]
                let message = event?["message"] ?? event?["assistantMessageEvent"]?["partial"]
                let role = message?["role"]?.stringValue
                if role == "assistant", type != "message_end" { rebirthObservedLiveTurnAt = .now }
                if type != "message_update" {
                    let customType = message?["customType"]?.stringValue
                    let injectedPromptTypes = ["heartbeat_prompt", "heartbeat", "async_bash_completion", "factory_progress_notice"]
                    if role == "user" || (role == "custom" && customType.map(injectedPromptTypes.contains) == true) {
                        // Prompt delivery is work evidence, including end-only messages.
                        rebirthAttachedWorkAt = .now
                    }
                }
            case "auto_retry_start":
                rebirthRetryAt = .now
            case "auto_retry_end":
                rebirthRetryAt = nil
            case "bash_start":
                rebirthAttachedWorkAt = .now
            case "session_action_update":
                let actions = frame.value["event"]?["actions"]
                if !RebirthEvidence.actionsAreIdle(actions) { rebirthAttachedWorkAt = .now }
                if frame.activeSessionId == target.activeSessionId {
                    observePendingQueue(actions, liveID: target.activeSessionId)
                }
            case "rlm_child_update":
                if frame.value["event"]?["child"]?["status"] == .string("running") {
                    // An older idle list cannot overrule work learned from this
                    // attachment while the final read/admission was suspended.
                    rebirthAttachedWorkAt = .now
                }
            case "session_info_changed", "service_tier_changed":
                // This frame is not a proof of a new identity. Invalidate
                // undispatched work and let a later raw list prove it again.
                rebirthIdentityChangedAt = .now
                invalidateUndispatchedRebirths()
            case "compaction_start", "compaction_summary_delta": rebirthObservedCompactionAt = .now
            case "compaction_end": rebirthObservedCompactionAt = nil
            default: break
            }
        }
        if accepted, activeTurnTrace != nil || !waitingTurnTraces.isEmpty || finishedTracedTurnInAgentRun {
            traceLiveEvent(frame, firstReceipt: firstReceipt, drops: drops,
                           rebuilt: revision != conversation.itemsRevision, userEcho: userEcho)
        }
        if changed {
            let id = SidebarEntryID(target.list, target.key)
            reconcilePendingMessages(for: id)
            if selectedEntry?.listID == id {
                markEntrySeen(id)
            }
        }
        if conversation.isStreamingRebuildPending {
            scheduleStreamingRenderFlush()
        }
        // The context size only moves at turn boundaries and compactions, so
        // it is refetched exactly there — no polling loop (issue #42). Only
        // `compaction_*` events match the compaction trigger (a loose
        // substring match could catch unrelated event types), and the fetch
        // is debounced so a boundary's turn_end + agent_end pair costs one
        // request (issue #61).
        if let eventType = frame.sessionEventType, Self.refetchesContextStats(eventType) {
            scheduleContextStatsRefresh(
                for: SidebarEntryID(target.list, target.key),
                activeSessionId: target.activeSessionId,
                sessionId: target.sessionId
            )
        }
    }

    /// Schedule the debounced streaming-render flush (issue #71): while a
    /// throttled streaming delta waits to be re-projected, exactly one task
    /// is pending; it fires one render interval later and re-projects the
    /// newest partial (both the root and the child conversation).
    private func scheduleStreamingRenderFlush() {
        guard streamingRenderFlushTask == nil else { return }
        streamingRenderFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(ConversationLimits.streamingRenderInterval * 1_000_000_000)
            )
            guard let self else { return }
            self.streamingRenderFlushTask = nil
            if self.conversation.flushPendingStreamingUpdate() {
                self.projectTurnLatency()
            }
            if self.childConversation.isStreamingRebuildPending {
                _ = self.childConversation.flushPendingStreamingUpdate()
            }
        }
    }

    /// Whether a session event of `eventType` moves the context size
    /// (issue #42): turn boundaries and compactions.
    static func refetchesContextStats(_ eventType: String) -> Bool {
        eventType == "turn_end" || eventType == "agent_end" || eventType.hasPrefix("compaction")
    }

    private enum SessionEventAdmission {
        case use
        case ignore
        case unknownGeneration
    }

    /// Admission for root and child `session_event` frames, before any frame
    /// side effects. Without a frame generation or a snapshot-committed ring,
    /// fall back to the model's sequence checks. A sequence gap is normal.
    private static func admitSessionEvent(
        frame: DaemonEventFrame,
        activeSessionId: String,
        generationRing: [String],
        watermarkGeneration: String?,
        watermarkSequence: UInt64?
    ) -> SessionEventAdmission {
        guard frame.activeSessionId == activeSessionId else { return .ignore }
        guard let frameGeneration = frame.eventGeneration else { return .use }
        guard let current = generationRing.last else { return .use }
        if frameGeneration == current {
            if let sequence = frame.eventSequence,
               watermarkGeneration == frameGeneration,
               let watermark = watermarkSequence, sequence <= watermark {
                return .ignore
            }
            return .use
        }
        if generationRing.contains(frameGeneration) { return .ignore }
        return .unknownGeneration
    }

    /// Whether two consecutive buffered frames may collapse into one
    /// (issue #71): the daemon streams assistant deltas as full-message
    /// `message_update` frames, so a run of them for one session leaves the
    /// same model state as applying only the newest (its cursor sequence is
    /// the highest). Collapsing a burst run applies the final text once
    /// instead of re-projecting per delta.
    nonisolated static func isCollapsibleStreamingUpdate(
        _ previous: DaemonEventFrame,
        _ next: DaemonEventFrame
    ) -> Bool {
        guard previous.type == "session_event", next.type == "session_event",
            previous.sessionEventType == "message_update",
            next.sessionEventType == "message_update",
            let sessionId = previous.activeSessionId,
            sessionId == next.activeSessionId,
            previous.eventGeneration == next.eventGeneration
        else { return false }
        return true
    }

    /// Debounced `get_session_stats` fetch (issue #61). Cancelling and
    /// rescheduling coalesces the turn_end + agent_end pair of one boundary.
    private func scheduleContextStatsRefresh(
        for listID: SidebarEntryID, activeSessionId: String, sessionId: String
    ) {
        contextStatsRefreshTask?.cancel()
        contextStatsRefreshTask = Task { [weak self] in
            let delayMs = UInt64(Self.contextStatsRefreshDelayMs) * 1_000_000
            if delayMs > 0 {
                try? await Task.sleep(nanoseconds: delayMs)
            }
            guard !Task.isCancelled else { return }
            await self?.loadContextStats(for: listID, activeSessionId: activeSessionId, sessionId: sessionId)
        }
    }

    private func handleUnexpectedDisconnect(generation: UInt64, target: AttachTarget) {
        if retainedSideQuestionAttachments[generation] != nil {
            closeRetainedSideQuestionAttachment(generation)
            return
        }
        guard attachGeneration == generation, currentTarget == target,
            workerReplacementScheduledGeneration != generation else { return }
        rootAttachment = nil
        provenSendCommit = nil
        refuseGuarded(.attachmentDisconnected) { $0.token.currentAttachment?.attachGeneration == generation }
        stopTracingAttachment()
        scheduleReconnect(generation: generation, target: target, reason: "Reconnecting to daemon…")
    }

    private func scheduleReconnect(generation: UInt64, target: AttachTarget, reason: String) {
        guard attachGeneration == generation, currentTarget == target else { return }
        // A closing frame and a later socket close can report the same drop.
        guard reconnectScheduledGeneration != generation else { return }
        reconnectScheduledGeneration = generation
        connectionState = .reconnecting(reason)
        resetContinueAttachment()
        invalidateUndispatchedRebirths()
        // Exponential backoff while the daemon stays unreachable (issue #61):
        // the delay doubles per consecutive failed attempt, capped.
        let delay = ReconnectBackoff.delay(base: reconnectDelay, attempt: reconnectAttempts)
        reconnectAttempts += 1
        attachTask?.cancel()
        attachTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard let self, self.attachGeneration == generation, !Task.isCancelled else { return }
            guard self.currentTarget == target else { return }
            self.beginAttach(request: self.reconnectRequest(for: target), isReconnect: true)
        }
    }

    /// The reconnect request for `target` (#331): the row may have changed
    /// while the delay ran, so the current row's durable id is re-checked
    /// here rather than reused from the schedule-time capture.
    private func reconnectRequest(for target: AttachTarget) -> AttachRequest {
        AttachRequest(
            target: target,
            durableSessionId: Self.rowDurableSessionID(for: target, entry: selectedEntry),
            trigger: .reconnect
        )
    }

    /// An unknown cursor generation means the worker was replaced (#331):
    /// detach the current handle once and keep the transcript visible while
    /// starting a fresh full attach. Repeats for one live ID are paced even
    /// after successful attaches; failures enter the normal reconnect backoff.
    private func scheduleWorkerReplacementReconnect(generation: UInt64, target: AttachTarget) {
        guard attachGeneration == generation, currentTarget == target else { return }
        // A redelivered unknown-generation frame during the detach or wait
        // still passes the generation guard (a new attach bumps it only once
        // the replacement starts): schedule once per attach generation.
        if workerReplacementScheduledGeneration == generation { return }
        workerReplacementScheduledGeneration = generation
        provenSendCommit = nil
        refuseGuarded(.workerChanged) { $0.token.currentAttachment?.attachGeneration == generation }
        let delay = rootReplacementPacing.nextDelay(liveID: target.activeSessionId, now: now(), base: reconnectDelay)
        let handle = activeHandle
        rootAttachment = nil
        stopTracingAttachment()
        connectionState = .reconnecting("Reconnecting to daemon…")
        resetContinueAttachment()
        invalidateUndispatchedRebirths()
        reconnectAttempts = 0
        attachTask?.cancel()
        let sleep = self.sleep
        attachTask = Task { @MainActor [weak self] in
            if let handle { await handle.detach() }
            if delay > 0 { try? await sleep(delay) }
            guard let self, self.attachGeneration == generation, !Task.isCancelled else { return }
            guard self.currentTarget == target else { return }
            self.beginAttach(request: self.reconnectRequest(for: target), isReconnect: true)
        }
    }

    private func observePendingQueue(_ actions: JSONValue?, liveID: String) {
        let observedAt = ContinuousClock.now
        let queued = RebirthEvidence.knownQueuedActions(actions)?.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for index in pendingSendEvidence.indices where pendingSendEvidence[index].identity.liveID == liveID {
            let work = pendingSendEvidence[index]
            let text = work.wireText.trimmingCharacters(in: .whitespacesAndNewlines)
            pendingSendEvidence[index].queueRemovalObservedAt = queued?.contains(text) == false ? observedAt : nil
        }
    }

    private static func wireMilliseconds(_ date: Date) -> Double {
        (date.timeIntervalSince1970 * 1_000).rounded(.down)
    }

    private static func slashCommandEcho(_ message: JSONValue?) -> String? {
        guard message?["role"] == .string("custom"), message?["customType"] == .string("session_slash_command"),
              let text = message?["details"]?["command"]?["text"]?.stringValue,
              message?["content"] == .string(text) else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func consumePendingEcho(_ message: JSONValue, target: AttachTarget, repeatedInSnapshot: Bool = false) {
        guard rebirthHasMatchingAttach, !pendingSendEvidence.isEmpty,
              let durableID = rebirthVerifiedAttachedDurableID,
              let witness = Self.pendingEchoWitness(message) else { return }
        guard let index = pendingSendEvidence.firstIndex(where: {
            $0.identity.liveID == target.activeSessionId
                && ($0.identity.durableID == nil || $0.identity.durableID == durableID)
                && witness.milliseconds >= Self.wireMilliseconds($0.dispatchedAt)
                && ($0.workerInstanceID == nil || $0.workerInstanceID == rebirthAttachedInstanceID
                    || inFlightSends[$0.token] != nil)
                && (!witness.isSlash || $0.isSlashPrompt)
                && $0.wireText.trimmingCharacters(in: .whitespacesAndNewlines) == witness.text
        }) else { return }
        // A live start, its end, a replay and a history row are one message.
        guard consumedPendingEchoes[durableID, default: []].insert(witness).inserted else {
            if repeatedInSnapshot { pendingSendEvidence[index].ambiguousEchoObservedAt = .now }
            return
        }
        pendingSendEvidence.remove(at: index)
        pruneConsumedPendingEchoes()
    }

    private static func pendingEchoWitness(_ message: JSONValue, plainWireText: String? = nil) -> PendingEchoWitness? {
        guard let timestamp = ConversationModel.messageTimestamp(message["timestamp"]) else { return nil }
        let slash = slashCommandEcho(message)
        guard let text = plainWireText?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? ConversationModel.userEchoText(message) ?? slash else { return nil }
        return PendingEchoWitness(milliseconds: wireMilliseconds(timestamp), text: text, isSlash: slash != nil)
    }

    private func pruneConsumedPendingEchoes() {
        // A live-only pending row may later acquire a durable store. Do not
        // discard any store's witnesses while such an unresolved send exists.
        guard !pendingSendEvidence.contains(where: { $0.identity.durableID == nil }) else { return }
        let pendingStores = Set(pendingSendEvidence.compactMap { $0.identity.durableID })
        consumedPendingEchoes = consumedPendingEchoes.filter { pendingStores.contains($0.key) }
    }

    private func reconcilePendingSendEvidence(from snapshot: DaemonSnapshot, target: AttachTarget) {
        guard rebirthHasMatchingAttach, !pendingSendEvidence.isEmpty else { return }
        var seen: Set<PendingEchoWitness> = []
        for message in snapshot.messages {
            guard let witness = Self.pendingEchoWitness(message) else { continue }
            consumePendingEcho(message, target: target, repeatedInSnapshot: !seen.insert(witness).inserted)
        }
    }

    private func captureRebirthAttachHint(from snapshot: DaemonSnapshot) {
        guard rebirthEnabled else { return }
        rebirthHasMatchingAttach = false
        rebirthVerifiedAttachedDurableID = nil
        rebirthAttachedInstanceID = nil
        rebirthAttachmentObservedAt = nil
        rebirthAttachedWorkAt = nil
        rebirthObservedLiveTurnAt = nil
        rebirthRetryAt = nil
        rebirthObservedCompactionAt = nil
        let header = snapshot.snapshot
        guard snapshot.hasVerifiedAttachIdentity, let target = currentTarget,
              snapshot.activeSessionId == target.activeSessionId,
              header["activeSessionId"] == .string(target.activeSessionId),
              let state = header["state"], let summary = header["summary"],
              state["activeSessionId"] == .string(target.activeSessionId),
              summary["activeSessionId"] == .string(target.activeSessionId),
              let durableID = state["sessionId"]?.stringValue, !durableID.isEmpty,
              summary["sessionId"] == .string(durableID),
              let instanceID = RebirthEvidence.workerInstanceID(summary),
              target.durableSessionId == nil || target.durableSessionId == durableID else { return }
        guard let name = state["sessionName"]?.stringValue, !name.isEmpty,
              summary["sessionName"] == .string(name), !target.list.isBotList || name == target.key,
              let summaryBusy = RebirthEvidence.rootSummaryHasWork(summary),
              let streaming = state["isStreaming"]?.boolValue,
              let compacting = state["isCompacting"]?.boolValue,
              let bashRunning = state["isBashRunning"]?.boolValue,
              state["sessionActions"]?.objectValue != nil else { return }
        rebirthHasMatchingAttach = true
        rebirthVerifiedAttachedDurableID = durableID
        rebirthAttachedInstanceID = instanceID
        rebirthAttachmentObservedAt = .now
        // The new header is independent of a transcript retained on replay.
        let busy = summaryBusy || streaming || compacting || bashRunning
            || !RebirthEvidence.actionsAreIdle(state["sessionActions"])
        rebirthAttachedWorkAt = busy ? .now : nil
    }

    private func attachmentChanged() {
        provenSendCommit = nil
        refuseGuarded(.newerAttach) { $0.token.currentAttachment != nil }
        resetContinueAttachment()
        guard rebirthEnabled else { return }
        invalidateUndispatchedRebirths()
        rebirthHasMatchingAttach = false
        rebirthVerifiedAttachedDurableID = nil
        rebirthAttachedInstanceID = nil
        rebirthAttachmentObservedAt = nil
        rebirthAttachedWorkAt = nil
        rebirthIdentityChangedAt = nil
        rebirthObservedLiveTurnAt = nil
        rebirthRetryAt = nil
        rebirthObservedCompactionAt = nil
        contextStatsRefreshTask?.cancel()
        contextStatsGeneration &+= 1
        contextStats = nil
    }

    /// `detachTimeout` switches the handle detach from a scheduled async task
    /// to a synchronous bounded `detachBlocking` (the app-quit path, #170).
    private func teardownAttachment(
        resetConversation: Bool,
        detachTimeout: TimeInterval? = nil,
        retainSideQuestionListener: Bool = false
    ) {
        let retained = retainSideQuestionListener && retainSideQuestionAttachment()
        let handle = activeHandle
        rootAttachment = nil
        rootSideQuestionObservationRoute = nil
        cancelAttachTiming()
        attachmentChanged()
        attachGeneration += 1
        attachTask?.cancel()
        attachTask = nil
        if !rebirthEnabled { contextStatsRefreshTask?.cancel() }
        // The shared flush task is deliberately NOT cancelled here (#487,
        // like the child teardown in #460): its body swallows cancellation
        // and self-clears, so cancelling it only fires the flush early and
        // can clobber a newer task's reference — breaking the one-pending-
        // task invariant of the streaming render throttle (issue #71). A
        // reset conversation has nothing pending left to flush; a kept one
        // (stop, reconnect) is flushed on its own schedule — on the quit
        // path the process exits first, which is harmless.
        stopTracingAttachment()
        currentTarget = nil
        reconnectAttempts = 0
        workerReplacementScheduledGeneration = nil
        if let handle, !retained {
            if let detachTimeout {
                handle.detachBlocking(timeout: detachTimeout)
            } else {
                Task { await handle.detach() }
            }
        }
        if resetConversation {
            resetSavedTranscriptPresentation()
            transcriptSource = .none
            conversation = ConversationModel()
            reportedThinkingLevels = nil
        }
    }

    /// Attach synchronously during an offline wake before sending the user's message,
    /// so saved history loads first and live events from the new turn arrive immediately.
    private func attachForWake(
        list: SidebarListKind,
        key: String,
        sessionId: String,
        activeSessionId: String,
        durableSessionId: String?
    ) async {
        let id = SidebarEntryID(list, key)
        let target = AttachTarget(
            list: list,
            key: key,
            sessionId: sessionId,
            activeSessionId: activeSessionId,
            durableSessionId: rebirthEnabled ? durableSessionId : nil
        )
        // Reuse a finished attach for this live id (e.g. a roster tick won
        // the race while the open was in flight): the history is installed,
        // so one attach per live id is enough (#331).
        if currentTarget == target, connectionState == .attached {
            return
        }
        // Reuse a running attach, but let it settle first: a send that
        // follows must compute its pending baseline on the loaded history,
        // not on an empty transcript — otherwise the snapshot's copy of the
        // sent text reconciles the pending bubble away before its own echo
        // exists (issue #331 review).
        if currentTarget == target, connectionState == .attaching, let running = attachTask {
            await running.value
            // Retry through the normal path below only when this row's own
            // attach failed or dropped while the wake was suspended. If the
            // user moved to another row (or another session or live id
            // replaced this one), the selection drives the attachment: the
            // wake's row must not take over the view.
            guard currentTarget == target,
                selectedEntry?.listID == id,
                selectedEntry?.sessionId == sessionId else { return }
            if connectionState == .attached {
                return
            }
        }
        // The durable id was captured before the open call (#331).
        let request = AttachRequest(target: target, durableSessionId: durableSessionId, trigger: .wake)
        let isNewSession = if let durableSessionId, let loadedDurableSessionId {
            durableSessionId != loadedDurableSessionId
        } else {
            loadedTarget != id || loadedSessionId != sessionId
        }
        teardownAttachment(resetConversation: isNewSession)
        if isNewSession {
            rootGenerationRing = []
            rootGenerationRingLiveID = nil
        }
        loadedTarget = id
        loadedSessionId = sessionId
        loadedDurableSessionId = durableSessionId
        currentTarget = target
        let trace = beginAttachTiming(.wake)
        let selection = selectionTiming
        attachGeneration += 1
        let generation = attachGeneration
        rootSideQuestionObservationRoute = LocalWorkIdentity(durableID: request.durableSessionId,
                                                              liveID: target.activeSessionId)
        // Any new attach supersedes a pending worker replacement.
        workerReplacementScheduledGeneration = nil
        connectionState = .attaching
        delaySavedTranscriptUpdatingTag()

        // Issue #71: batched main-actor hops, like the root attachment.
        let eventCoalescer = DaemonFrameCoalescer(
            deliverMeasured: { [weak self] frame, firstReceipt, drops in
                self?.handleLiveEvent(frame, firstReceipt: firstReceipt, drops: drops,
                                      generation: generation, target: target)
            },
            collapsible: Self.isCollapsibleStreamingUpdate
        )

        do {
            let result = try await attacher.attach(
                activeSessionId: activeSessionId,
                resumeCursor: nil,
                trace: trace,
                durableSessionId: request.durableSessionId,
                priorEventGenerations: rootGenerationRingLiveID == activeSessionId ? rootGenerationRing : [],
                onEvent: { frame in
                    eventCoalescer.enqueue(frame)
                },
                onDisconnect: { [weak self] in
                    eventCoalescer.noteDisconnect { [weak self] in
                        self?.handleUnexpectedDisconnect(generation: generation, target: target)
                    }
                }
            )
            await commitAttach(
                request: request,
                result: result,
                generation: generation,
                trace: trace,
                selection: selection,
                refreshContextOnAttach: true,
                eventCoalescer: eventCoalescer
            )
        } catch {
            // Do not abort the send if pre-send attach failed; the post-wake roster
            // refresh or user retry will attach cleanly.
            if attachGeneration == generation, currentTarget == target {
                recordAttachFailure(error, trace: trace, selection: selection)
                recordSavedTranscriptRefreshFailure(String(describing: error))
                noteGuardedAttachFailure(request.durableSessionId)
                attachRetryAttempts += 1
                attachRetryFailedAt = now()
                connectionState = .error(String(describing: error))
            }
        }
    }

    // MARK: - Turn latency (issue #211)

    private func traceLiveEvent(
        _ frame: DaemonEventFrame, firstReceipt: ContinuousClock.Instant, drops: Int,
        rebuilt: Bool, userEcho: (text: String, filtered: Bool)?
    ) {
        guard let type = frame.sessionEventType else { return }
        let kind = TurnLatencyTracer.EventKind(rawValue: type) ?? .other
        let event = frame.value["event"]
        // Keep prompt comparison in the view model, not in the tracing sink.
        let match = userEcho.flatMap { echo in
            preferredWaitingTurn(at: firstReceipt) { $0.sentText == echo.text }
        }
        if let match {
            activeTurnTrace?.turn.replacedByNextUserMessage()
            let waiting = waitingTurnTraces.remove(at: match)
            if let opening = waiting.openingEvent {
                waiting.turn.received(kind: opening.kind, at: opening.receipt)
            }
            // An opening frame can only belong to one user send.
            clearTraceOpeningEvents()
            activeTurnTrace = ActiveTurnTrace(turn: waiting.turn, projectionBoundary: conversation.committedRecordCount)
        } else if let userEcho, !userEcho.filtered {
            activeTurnTrace?.turn.replacedByNextUserMessage()
            activeTurnTrace = nil
            clearTraceOpeningEvents()
        } else if kind == .turnStart || (kind == .agentStart && activeTurnTrace == nil) {
            let midRun = activeTurnTrace != nil
            // A tool continuation can open either another step of the old
            // trace or a new step steered by the waiting user. Only the
            // matching steer echo can claim this opening frame.
            clearSpeculativeTraceOpeningEvents()
            for index in waitingTurnTraces.indices where (waitingTurnTraces[index].turn.mode == .steer
                || (!midRun && !waitingTurnTraces[index].awaitingPreviousAgentEnd))
                && waitingTurnTraces[index].turn.dispatchedAt.map({ $0 <= firstReceipt }) == true {
                if kind == .turnStart, finishedTracedTurnInAgentRun {
                    // Keep lifecycle evidence separate from first-frame timing.
                    waitingTurnTraces[index].openedAfterTracedCompletion = true
                }
                if waitingTurnTraces[index].openingEvent == nil {
                    let turn = waitingTurnTraces[index].turn
                    let speculative = kind == .turnStart && turn.mode == .steer && (midRun || turn.wasBusy)
                    waitingTurnTraces[index].openingEvent = (kind, firstReceipt, speculative)
                }
            }
        } else {
            let message = event?["message"] ?? event?["assistantMessageEvent"]?["partial"]
            let role = message?["role"]?.stringValue
            let assistantOrToolMessage = (kind == .messageStart || kind == .messageUpdate || kind == .messageEnd)
                && (role == "assistant" || role == "toolResult")
            let toolExecution = kind == .toolStart || kind == .toolUpdate || kind == .toolEnd
            if assistantOrToolMessage || toolExecution || kind == .turnEnd || kind == .agentStart {
                clearSpeculativeTraceOpeningEvents()
            }
            if kind == .turnEnd {
                for index in waitingTurnTraces.indices where waitingTurnTraces[index].openedAfterTracedCompletion {
                    waitingTurnTraces[index].completedUnmatchedTurnAfterTracedCompletion = true
                    waitingTurnTraces[index].openedAfterTracedCompletion = false
                }
            }
        }
        if kind == .agentEnd {
            // Without a matching echo we cannot attribute response spans.
            // Close one eligible send, not a follow-up still queued behind
            // this run. If this run already completed a traced turn, require
            // a subsequent turn_start and turn_end before using fallback.
            if activeTurnTrace == nil,
               let index = preferredWaitingTurn(at: firstReceipt, where: {
                   if finishedTracedTurnInAgentRun { return $0.completedUnmatchedTurnAfterTracedCompletion }
                   return !$0.awaitingPreviousAgentEnd || $0.openingEvent?.speculative == false
               }) {
                waitingTurnTraces.remove(at: index).turn.finish(.unobserved)
            }
            // Busy is sampled from the projected state. Even a boundary
            // received before dispatch can clear that state once projected;
            // the receipt check above still prevents it from finishing the send.
            for index in waitingTurnTraces.indices {
                waitingTurnTraces[index].awaitingPreviousAgentEnd = false
            }
            clearTraceOpeningEvents()
            finishedTracedTurnInAgentRun = false
        }
        guard let active = activeTurnTrace,
              active.turn.dispatchedAt.map({ $0 <= firstReceipt }) == true else { return }
        active.turn.received(kind: kind, at: firstReceipt, drops: drops)
        if rebuilt { projectTurnLatency() }
        if kind == .messageEnd || kind == .turnEnd || kind == .agentEnd {
            let message = event?["message"] ?? event?["assistantMessage"] ?? event?["messages"]?.arrayValue?.last
            let outcome: TurnLatencyTracer.Outcome?
            switch message?["stopReason"]?.stringValue {
            case "aborted": outcome = .aborted
            case "error": outcome = .failed
            default: outcome = event?["error"]?.stringValue?.isEmpty == false ? .failed : nil
            }
            let observedAt = ContinuousClock.now
            active.turn.noteStep(outcome: outcome, endedAt: kind == .turnEnd ? observedAt : nil)
            // A turn_end can also close an intermediate tool step; agent_end
            // is the fallback when no terminal assistant stop reason is sent.
            let stopReason = message?["stopReason"]?.stringValue
            if kind == .agentEnd || (kind == .turnEnd && (stopReason == "stop" || outcome != nil)) {
                active.turn.finished(at: observedAt)
                activeTurnTrace = nil
                if kind != .agentEnd { finishedTracedTurnInAgentRun = true }
            }
        }
    }

    private func preferredWaitingTurn(at receipt: ContinuousClock.Instant, where matches: (WaitingTurnTrace) -> Bool)
        -> Int? {
        var firstFollowUp: Int?
        for (index, waiting) in waitingTurnTraces.enumerated()
            where waiting.turn.dispatchedAt.map({ $0 <= receipt }) == true && matches(waiting) {
            // The daemon inserts steering ahead of queued follow-ups. FIFO
            // still applies within each mode.
            if waiting.turn.mode == .steer { return index }
            if firstFollowUp == nil { firstFollowUp = index }
        }
        return firstFollowUp
    }

    private func clearSpeculativeTraceOpeningEvents() {
        for index in waitingTurnTraces.indices where waitingTurnTraces[index].openingEvent?.speculative == true {
            waitingTurnTraces[index].openingEvent = nil
        }
    }

    private func clearTraceOpeningEvents() {
        for index in waitingTurnTraces.indices {
            waitingTurnTraces[index].openingEvent = nil
            waitingTurnTraces[index].openedAfterTracedCompletion = false
            waitingTurnTraces[index].completedUnmatchedTurnAfterTracedCompletion = false
        }
    }

    private func projectTurnLatency() {
        guard let active = activeTurnTrace, active.turn.needsProjection else { return }
        let content = conversation.projectedAssistantContent(since: active.projectionBoundary)
        active.turn.projected(reasoning: content.reasoning, text: content.text)
    }

    private func stopTracingAttachment(activeOutcome: TurnLatencyTracer.Outcome = .unobserved) {
        activeTurnTrace?.turn.finish(activeOutcome)
        activeTurnTrace = nil
        for waiting in waitingTurnTraces { waiting.turn.finish(.unobserved) }
        waitingTurnTraces.removeAll()
        finishedTracedTurnInAgentRun = false
    }

    // MARK: - Pending message reconciliation

    private func computePendingBaseline(for id: SidebarEntryID, text: String) -> Int {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let transcriptMatches = (loadedTarget == id)
            ? matchingUserMessageCount(for: normalized)
            : 0
        let existingPendingMatches = (pendingMessagesByEntry[id] ?? []).filter {
            $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == normalized
        }.count
        return transcriptMatches + existingPendingMatches
    }

    private func updatePendingBaseline(id: UUID, for entryID: SidebarEntryID) {
        guard var list = pendingMessagesByEntry[entryID],
            let idx = list.firstIndex(where: { $0.id == id })
        else { return }
        let old = list[idx]
        let normalized = old.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let transcriptMatches = (loadedTarget == entryID)
            ? matchingUserMessageCount(for: normalized)
            : 0
        let earlierMatches = list[..<idx].filter {
            $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == normalized
        }.count
        list[idx] = PendingMessage(
            id: old.id,
            text: old.text,
            mode: old.mode,
            sentAt: old.sentAt,
            baselineMatchingCount: transcriptMatches + earlierMatches
        )
        pendingMessagesByEntry[entryID] = list
    }

    private func removePendingMessage(id: UUID, for entryID: SidebarEntryID) {
        guard var list = pendingMessagesByEntry[entryID] else { return }
        list.removeAll { $0.id == id }
        if list.isEmpty {
            pendingMessagesByEntry.removeValue(forKey: entryID)
        } else {
            pendingMessagesByEntry[entryID] = list
        }
        pruneGuardedEchoes()
    }

    /// Reconcile pending bubbles of rows without a live attachment (#62):
    /// the user switched away, so no transcript events arrive for them. The
    /// roster's row state stands in — a pending message is delivered once the
    /// row is online, no longer working, and its activity moved past the send
    /// (or it was observed working and has gone idle since, which means the
    /// turn it was running ended).
    private func reconcileDetachedPendingMessages() {
        // Accepted tradeoff (issue #66): a send whose connection died before
        // its response — so no error surfaced either — keeps its pending
        // bubble until unrelated activity moves the row's lastActivityAt (or
        // the roster shows it working and going idle). There is no event that
        // says "dropped on the floor".
        for (id, pendings) in pendingMessagesByEntry where loadedTarget != id {
            guard let entry = entriesByList[id.list]?[id.key],
                entry.isOnline, !entry.isWorking
            else { continue }
            let wasWorking = previousWorking[id] ?? false
            let remaining = pendings.filter { pending in
                if pending.guardedDurableID != nil { return true }
                let newerActivity = entry.lastActivityAt.map { $0 > pending.sentAt } ?? false
                return !(newerActivity || wasWorking)
            }
            if remaining.isEmpty {
                pendingMessagesByEntry.removeValue(forKey: id)
            } else if remaining.count != pendings.count {
                pendingMessagesByEntry[id] = remaining
            }
        }
    }

    private func reconcilePendingMessages(for id: SidebarEntryID) {
        guard loadedTarget == id,
            let existing = pendingMessagesByEntry[id],
            !existing.isEmpty
        else { return }
        let matched: Set<UUID>
        if transcriptSource == .live, let durableID = loadedDurableSessionId {
            matched = guardedEcho.matchingBubbles(durableID: durableID, items: conversation.items, pending: existing)
        } else {
            matched = []
        }
        let remaining = existing.filter { pending in
            if pending.guardedDurableID != nil { return !matched.contains(pending.id) }
            // A send whose prompt has not gone out on the wire cannot have
            // its echo in the transcript yet: a snapshot copy of its text is
            // an earlier copy (history), so the bubble stays until its own
            // echo (#331). Once dispatched, the count decides as before.
            if let send = inFlightSends[pending.id], !send.dispatched {
                return true
            }
            let normalized = pending.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return matchingUserMessageCount(for: normalized)
                <= pending.baselineMatchingCount
        }
        if remaining.isEmpty {
            pendingMessagesByEntry.removeValue(forKey: id)
        } else if remaining != existing {
            pendingMessagesByEntry[id] = remaining
        }
        pruneGuardedEchoes()
    }

    private func pruneGuardedEchoes() {
        guardedEcho.retainOnly(Set(pendingMessagesByEntry.values.flatMap { $0.compactMap(\.guardedDurableID) }))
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

    /// `state.availableThinkingLevels` of an attach snapshot, when present.
    private static func thinkingLevels(from snapshot: DaemonSnapshot) -> [String]? {
        snapshot.snapshot["state"]?["availableThinkingLevels"]?.arrayValue?.compactMap(\.stringValue)
    }

    private func recomputeSections(_ list: SidebarListKind) {
        let entries = Array((entriesByList[list] ?? [:]).values)
        sectionsByList[list] = orderSidebar(
            entries,
            state: state.listState(list),
            staff: list == .bots ? staffRoster ?? StaffRoster(flat: fixedBotNames) : .empty
        )
    }

    private func markEntrySeen(_ id: SidebarEntryID) {
        unreadByList[id.list]?.remove(id.key)
        baselineActivityAt.removeValue(forKey: id)
        let candidate = latestTimestamp(
            now(),
            entriesByList[id.list]?[id.key]?.lastActivityAt,
            (loadedTarget == id) ? conversation.lastAssistantReplyAt : nil
        )
        var listState = state.listState(id.list)
        if let existing = listState.lastSeenAt[id.key], existing >= candidate {
            return
        }
        listState.recordSeen(id.key, at: candidate)
        state.updateList(id.list, with: listState)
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
