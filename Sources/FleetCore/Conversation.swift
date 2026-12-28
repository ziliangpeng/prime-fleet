/// Conversation model built from a daemon attach snapshot plus live session events
/// (requirements/system/conversation-model.md).
import Foundation

public enum ConversationLimits {
    /// Maximum character length kept in an expanded activity entry's full detail
    /// before truncation (requirements/ui/conversation/activity-trace.md).
    public static let maxActivityDetailLength = 20_000

    /// Maximum character length of an assistant message rendered while it is
    /// still streaming (issue #71): the daemon sends full-message deltas, so
    /// re-rendering the whole partial text per delta re-typesets a growing
    /// message every frame (O(text^2) per message, which pegged the main
    /// thread on long replies). While streaming, only the tail of a very long
    /// partial is rendered; the complete text renders once at `message_end`.
    public static let maxStreamingTextLength = 3_000

    /// Minimum wall time between re-projections while streaming deltas arrive
    /// (issue #71): each `message_update` carries the full partial text, so
    /// rendering every delta re-typesets the message per frame; renders are
    /// rate-capped, and the newest partial is flushed by the
    /// next rebuild or by `flushPendingStreamingUpdate()` (scheduled by the
    /// view model), so the visible tail lags the stream by at most one
    /// interval.
    public static let streamingRenderInterval: TimeInterval = 0.15
}

/// A plain-text user message (either the collapsed session start prompt or a normal bubble).
public struct UserMessageItem: Equatable, Sendable, Identifiable {
    public let id: String
    public let text: String
    public let timestamp: Date?
    var echoReceipt: ContinuousClock.Instant? = nil
    var echoEffort: String? = nil

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.text == rhs.text && lhs.timestamp == rhs.timestamp
    }

    public init(id: String, text: String, timestamp: Date? = nil) {
        self.id = id
        self.text = text
        self.timestamp = timestamp
    }
}

/// Delivery lifecycle of a saved voice clip (requirements/system/voice.md).
public enum VoiceClipDeliveryState: String, Codable, Equatable, Sendable {
    /// Default single-clip mode: transcribe and auto-send immediately (also
    /// the implicit state of legacy `index.json` entries).
    case autoSend
    /// Multi-clip draft: transcribed and held unsent in the conversation until
    /// an explicit Send is accepted by the daemon.
    case unsent
    /// Removed from pending by the user without sending or deleting the recording.
    case discarded
    /// Accepted by the daemon.
    case sent
}

/// One recorded voice message (issue #127): a playable clip bubble with its
/// duration and normalized waveform bars, persisted by `VoiceClipStore` and
/// merged into the transcript by `FleetViewModel`.
public struct VoiceClipItem: Equatable, Sendable, Identifiable {
    public let id: String
    /// The persisted `.wav` file inside the voice clip store.
    public let audioURL: URL
    /// Playback duration in seconds parsed from the WAV data.
    public let duration: TimeInterval
    /// Normalized 0…1 peak bars extracted from the recorded 16-bit PCM WAV.
    public let waveform: [Float]
    public let timestamp: Date
    /// Durable session that owns this clip; absent in older indexes.
    public internal(set) var sessionId: String?
    /// Elapsed transcription wall time, `nil` until transcription succeeds.
    public var transcriptionDuration: TimeInterval?
    public var transcriptionError: String?
    /// Transcribed text retained for multi-clip recordings.
    public var transcript: String?
    /// Delivery state of the clip.
    public var deliveryState: VoiceClipDeliveryState
    /// In-memory state only; an interrupted clip can be retried after a restart.
    public var isTranscribing: Bool

    public var isUnsent: Bool {
        deliveryState == .unsent
    }

    public var isReadyToSend: Bool {
        deliveryState == .unsent
            && !isTranscribing
            && transcriptionError == nil
            && !(transcript?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    public var canRetryTranscription: Bool {
        guard !isTranscribing, deliveryState == .autoSend || deliveryState == .unsent else { return false }
        if transcriptionError != nil || transcriptionDuration == nil { return true }
        if deliveryState == .unsent {
            return transcript?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
        }
        return false
    }

    public init(
        id: String,
        audioURL: URL,
        duration: TimeInterval,
        waveform: [Float],
        timestamp: Date,
        sessionId: String? = nil,
        transcriptionDuration: TimeInterval? = nil,
        transcriptionError: String? = nil,
        transcript: String? = nil,
        deliveryState: VoiceClipDeliveryState = .autoSend,
        isTranscribing: Bool = false
    ) {
        self.id = id
        self.audioURL = audioURL
        self.duration = duration
        self.waveform = waveform
        self.timestamp = timestamp
        self.sessionId = sessionId
        self.transcriptionDuration = transcriptionDuration
        self.transcriptionError = transcriptionError
        self.transcript = transcript
        self.deliveryState = deliveryState
        self.isTranscribing = isTranscribing
    }
}

/// A rendered assistant text message (block-level Markdown, plus live streaming state).
public struct AssistantMessageItem: Equatable, Sendable, Identifiable {
    public let id: String
    public let text: String
    public let blocks: [MarkdownBlock]
    public let botLinkGuards: MarkdownLinkGuards?
    public let isStreaming: Bool
    public let isFinal: Bool
    public let isElided: Bool
    public let timestamp: Date?

    public init(
        id: String,
        text: String,
        blocks: [MarkdownBlock]? = nil,
        isStreaming: Bool = false,
        isFinal: Bool = false,
        isElided: Bool = false,
        timestamp: Date? = nil
    ) {
        self.id = id
        self.text = text
        if let blocks {
            self.blocks = blocks
            self.botLinkGuards = nil
        } else if isFinal && !isElided {
            let parsed = MarkdownParser.parseForBotLinks(text)
            self.blocks = parsed.blocks
            self.botLinkGuards = parsed.botLinkGuards
        } else {
            self.blocks = MarkdownParser.parse(text)
            self.botLinkGuards = nil
        }
        self.isStreaming = isStreaming
        self.isFinal = isFinal
        self.isElided = isElided
        self.timestamp = timestamp
    }
}

/// One non-chat event collapsed inside an `ActivityGroup` (tool call/result, subagent reply,
/// agent message, heartbeat, thinking, or other displayed custom event).
public struct ActivityEntry: Equatable, Sendable, Identifiable {
    public enum Kind: Equatable, Sendable {
        case toolCall(name: String)
        case subagentReply
        case agentMessage
        case heartbeat
        case thinking
        case other(String)
    }

    public let id: String
    public let toolCallId: String?
    public let kind: Kind
    /// One-line summary shown in the compact row when its group is open.
    public let title: String
    /// Full content shown when this row's detail card is expanded, truncated to `maxActivityDetailLength`.
    public let detail: String
    public let isTruncated: Bool
    public let isError: Bool
    public let isRunning: Bool
    public let timestamp: Date?
    public let duration: TimeInterval?

    public init(
        id: String,
        toolCallId: String? = nil,
        kind: Kind,
        title: String,
        detail: String,
        isTruncated: Bool = false,
        isError: Bool = false,
        isRunning: Bool = false,
        timestamp: Date? = nil,
        duration: TimeInterval? = nil
    ) {
        self.id = id
        self.toolCallId = toolCallId
        self.kind = kind
        self.title = title
        self.detail = detail
        self.isTruncated = isTruncated
        self.isError = isError
        self.isRunning = isRunning
        self.timestamp = timestamp
        self.duration = duration
    }
}

/// A contiguous run of non-chat activity between two visible messages, collapsed into one line.
public struct ActivityGroup: Equatable, Sendable, Identifiable {
    public let id: String
    public let entries: [ActivityEntry]

    public init(id: String, entries: [ActivityEntry]) {
        self.id = id
        self.entries = entries
    }

    /// Number of tool executions in this group.
    public var toolCount: Int {
        entries.reduce(0) { count, entry in
            if case .toolCall = entry.kind { return count + 1 }
            return count
        }
    }

    /// Collapsed one-line label (e.g. `ran 3 tools`, `ran 2 tools · 1 subagent reply`).
    public var summary: String {
        summaryParts(toolDurationText: nil, thinkingDurationText: nil)
    }

    /// Collapsed one-line label with the thinking and tool durations split
    /// out when known (issue #116): `ran 3 tools 2.1s · thinking 16.4s`,
    /// `thinking 16.4s`, `thinking · ran 3 tools 2.1s`. A tool subtotal is
    /// omitted unless every tool is timed. No trailing total is appended.
    public var summaryWithDurations: String {
        summaryParts(
            toolDurationText: completeToolDuration.map(DurationFormat.format),
            thinkingDurationText: thinkingDuration.map(DurationFormat.format)
        )
    }

    private func summaryParts(toolDurationText: String?, thinkingDurationText: String?) -> String {
        var tools = 0
        var subagentReplies = 0
        var agentMessages = 0
        var heartbeats = 0
        var thinking = 0
        var other = 0

        for entry in entries {
            switch entry.kind {
            case .toolCall: tools += 1
            case .subagentReply: subagentReplies += 1
            case .agentMessage: agentMessages += 1
            case .heartbeat: heartbeats += 1
            case .thinking: thinking += 1
            case .other: other += 1
            }
        }

        var parts: [String] = []
        if tools > 0 {
            var part = tools == 1 ? "ran 1 tool" : "ran \(tools) tools"
            if let toolDurationText {
                part += " \(toolDurationText)"
            }
            parts.append(part)
        }
        if subagentReplies > 0 {
            parts.append(subagentReplies == 1 ? "1 subagent reply" : "\(subagentReplies) subagent replies")
        }
        if agentMessages > 0 {
            parts.append(agentMessages == 1 ? "1 agent message" : "\(agentMessages) agent messages")
        }
        if heartbeats > 0 {
            parts.append(heartbeats == 1 ? "1 heartbeat" : "\(heartbeats) heartbeats")
        }
        if thinking > 0 {
            var part = "thinking"
            if let thinkingDurationText {
                part += " \(thinkingDurationText)"
            }
            parts.append(part)
        }
        if other > 0 {
            parts.append(other == 1 ? "1 event" : "\(other) events")
        }
        return parts.isEmpty ? "ran 0 tools" : parts.joined(separator: " · ")
    }

    /// Total known duration across entries in this group, if any entry carries one.
    public var duration: TimeInterval? {
        let durations = entries.compactMap(\.duration)
        guard !durations.isEmpty else { return nil }
        return durations.reduce(0, +)
    }

    /// Total known duration of the thinking entries in this group (issue
    /// #116), `nil` when no thinking entry carries one.
    public var thinkingDuration: TimeInterval? {
        durationSum { kind in
            if case .thinking = kind { return true }
            return false
        }
    }

    /// Total known duration of the tool entries in this group (issue #116),
    /// `nil` when no tool entry carries one.
    public var toolDuration: TimeInterval? {
        durationSum { kind in
            if case .toolCall = kind { return true }
            return false
        }
    }

    /// Tool subtotal for collapsed labels, `nil` if any tool is untimed or there are no tools.
    public var completeToolDuration: TimeInterval? {
        var total: TimeInterval?
        for entry in entries {
            guard case .toolCall = entry.kind else { continue }
            guard let duration = entry.duration else { return nil }
            total = (total ?? 0) + duration
        }
        return total
    }

    private func durationSum(where kindMatches: (ActivityEntry.Kind) -> Bool) -> TimeInterval? {
        let durations = entries.compactMap { kindMatches($0.kind) ? $0.duration : nil }
        guard !durations.isEmpty else { return nil }
        return durations.reduce(0, +)
    }
}

/// Thin divider representing a context compaction point in the transcript.
public struct CompactionItem: Equatable, Sendable, Identifiable {
    public let id: String
    public let tokensBefore: Int?
    public let summary: String?
    public let timestamp: Date?

    public var label: String { "context compacted" }

    public init(
        id: String,
        tokensBefore: Int? = nil,
        summary: String? = nil,
        timestamp: Date? = nil
    ) {
        self.id = id
        self.tokensBefore = tokensBefore
        self.summary = summary
        self.timestamp = timestamp
    }
}

/// Short error line for a failed or aborted assistant turn.
public struct ErrorItem: Equatable, Sendable, Identifiable {
    public let id: String
    public let message: String
    public let isAborted: Bool
    public let timestamp: Date?

    public init(
        id: String,
        message: String,
        isAborted: Bool = false,
        timestamp: Date? = nil
    ) {
        self.id = id
        self.message = message
        self.isAborted = isAborted
        self.timestamp = timestamp
    }
}

/// One subagent spawn line in the parent's conversation (issue #52):
/// `⑂ name · status · Open ›`. The line carries only the child's identity;
/// the status is resolved from the tree model by `rlmChildId` within the
/// line's own parent conversation (issue #375) — one source — and never
/// stored here, and there is no live duration.
public struct SpawnLineItem: Equatable, Sendable, Identifiable {
    public let id: String
    /// The child id within its parent (`rlmChildId`); dedupes the line.
    public let rlmChildId: String
    /// The child's display name.
    public let name: String
    /// When the event that added or anchored the line happened, when it
    /// carries a timestamp (the terminal notice does; a live
    /// `rlm_child_update` does not); `nil` hides the line's timestamp
    /// affordances (issue #76).
    public let timestamp: Date?

    public init(id: String, rlmChildId: String, name: String, timestamp: Date? = nil) {
        self.id = id
        self.rlmChildId = rlmChildId
        self.name = name
        self.timestamp = timestamp
    }
}

/// One visible item in the conversation pane (requirements/ui/conversation/transcript.md; the spawn
/// line is issue #52).
public enum ConversationItem: Equatable, Sendable, Identifiable {
    /// First user message of the session, collapsed into `▸ session start prompt`.
    case startPrompt(UserMessageItem)
    /// Subsequent user messages (right-aligned bubbles, plain text).
    case user(UserMessageItem)
    /// Assistant text (left, full width, Markdown blocks).
    case assistant(AssistantMessageItem)
    /// Collapsed non-chat activity between visible messages (`▸ ran N tools`).
    case activityGroup(ActivityGroup)
    /// Thin `context compacted` divider.
    case compaction(CompactionItem)
    /// Short red error/abort line.
    case error(ErrorItem)
    /// Subagent spawn line, `⑂ name · status · Open ›` (issue #52).
    case spawnLine(SpawnLineItem)
    /// A recorded voice message, playable in place (issue #127).
    case voiceClip(VoiceClipItem)

    public var id: String {
        switch self {
        case let .startPrompt(item): return item.id
        case let .user(item): return item.id
        case let .assistant(item): return item.id
        case let .activityGroup(group): return group.id
        case let .compaction(item): return item.id
        case let .error(item): return item.id
        case let .spawnLine(item): return item.id
        case let .voiceClip(item): return item.id
        }
    }

    /// The item's content for tail comparison, with position-derived row ids stripped (issue #481):
    /// `load` renumbers message, activity-entry, and group ids by position, so a head-growing
    /// replacement shifts ids without changing the tail's content. Stable identity fields (a
    /// spawn line's rlmChildId, an entry's toolCallId) stay.
    var tailContent: ConversationItem {
        switch self {
        case let .startPrompt(item):
            return .startPrompt(UserMessageItem(id: "", text: item.text, timestamp: item.timestamp))
        case let .user(item):
            return .user(UserMessageItem(id: "", text: item.text, timestamp: item.timestamp))
        case let .assistant(item):
            return .assistant(AssistantMessageItem(
                id: "", text: item.text, blocks: item.blocks, isStreaming: item.isStreaming,
                isFinal: item.isFinal, isElided: item.isElided, timestamp: item.timestamp
            ))
        case let .activityGroup(item):
            return .activityGroup(ActivityGroup(id: "", entries: item.entries.map {
                ActivityEntry(
                    id: "", toolCallId: $0.toolCallId, kind: $0.kind, title: $0.title, detail: $0.detail,
                    isTruncated: $0.isTruncated, isError: $0.isError, isRunning: $0.isRunning,
                    timestamp: $0.timestamp, duration: $0.duration
                )
            }))
        case let .compaction(item):
            return .compaction(CompactionItem(
                id: "", tokensBefore: item.tokensBefore, summary: item.summary, timestamp: item.timestamp
            ))
        case let .error(item):
            return .error(ErrorItem(id: "", message: item.message, isAborted: item.isAborted, timestamp: item.timestamp))
        case let .spawnLine(item):
            return .spawnLine(SpawnLineItem(id: "", rlmChildId: item.rlmChildId, name: item.name, timestamp: item.timestamp))
        case .voiceClip:
            return self
        }
    }
}

/// Stateful conversation projection fed by a `DaemonSnapshot` and subsequent live
/// `DaemonEventFrame` values from `DaemonClient`.
public struct ConversationModel: Equatable, Sendable {
    public private(set) var activeSessionId: String?
    public private(set) var items: [ConversationItem] = []
    /// Monotonic revision of `items`, bumped on every re-projection
    /// (issue #71). Views observe this instead of comparing whole `items`
    /// arrays, which costs a full item-by-item diff of a multi-thousand-item
    /// transcript per change. Excluded from `==`: it is history, not content.
    public private(set) var itemsRevision: UInt64 = 0
    /// Identity epoch of the projected rows (issue #331): rises when a
    /// replacement cannot prove that a shared row is the same row, so views
    /// rebuild row identity instead of moving expanded state to another
    /// row. Monotonic for the model's lifetime; excluded from `==`.
    public private(set) var transcriptEpoch: UInt64 = 0
    /// Rises only when a transcript replacement was installed through
    /// `replace` — never on a first `load` or an ordinary live `apply`
    /// (issue #331): the view re-anchors a pinned reading position on this
    /// signal, so live output never moves the pin. Excluded from `==`.
    public private(set) var replacementRevision: UInt64 = 0
    public private(set) var isWorking: Bool = false
    public private(set) var lastEventSequence: UInt64?
    public private(set) var lastEventGeneration: String?
    public let maxActivityDetailLength: Int

    private var committedRecords: [Record] = []
    /// Wall clock for the streaming render throttle (injectable for tests).
    private let clock: @Sendable () -> Date
    /// When the last streaming delta was re-projected (issue #71).
    private var lastStreamingRenderAt: Date?
    /// A streaming delta was accepted but not yet re-projected (throttled);
    /// `flushPendingStreamingUpdate()` renders it.
    private var streamingRebuildPending = false
    /// Memoized `ActivityEntry` projections, parallel to `committedRecords`
    /// (issue #71): re-projecting every record re-trims and re-truncates its
    /// stored detail text, which is O(total transcript bytes) per frame on
    /// long sessions. Records are only appended or updated in place (every
    /// mutation site is in this type), so an index-keyed cache stays valid:
    /// appends extend it with empty slots, an in-place update resets its
    /// slot, `load` clears it. `nil` means "not yet computed".
    private var activityEntryCache: [ActivityEntry?] = []
    private var streamingAssistant: StreamingAssistantState?
    private var projectedStreamingContent = (reasoning: false, text: false)
    private var hasSeenStartPrompt: Bool = false
    /// Non-assistant roles whose `message_start` already applied the message,
    /// as counts per role (not one slot): interleaved or reordered frames of
    /// different roles cannot make a `message_end` re-apply a message, and a
    /// `message_end` without a preceding start still applies (issue #61).
    private var pendingNonAssistantEnds: [String: Int] = [:]
    private var nextIdCounter: Int = 0

    /// Cursor for reconnecting with `DaemonClient.attach(activeSessionId:resumeCursor:)`.
    public var resumeCursor: ResumeCursor? {
        guard let sequence = lastEventSequence else { return nil }
        if let generation = lastEventGeneration {
            return ResumeCursor(
                activeSessionId: activeSessionId,
                generation: generation,
                sequence: sequence
            )
        }
        return ResumeCursor(activeSessionId: activeSessionId, eventSequence: sequence)
    }

    /// Timestamp of the latest finalized assistant text message (for unread tracking).
    public var lastAssistantReplyAt: Date? {
        for item in items.reversed() {
            if case let .assistant(assistant) = item, !assistant.isStreaming, let ts = assistant.timestamp {
                return ts
            }
        }
        return nil
    }

    public init(
        maxActivityDetailLength: Int = ConversationLimits.maxActivityDetailLength,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.maxActivityDetailLength = max(1, maxActivityDetailLength)
        self.clock = clock
    }

    /// Equality covers the content and cursors, not the memoization cache or
    /// `itemsRevision` (issue #71): those are render history, and two models
    /// that arrived at the same state through different frame counts are
    /// equal.
    public static func == (lhs: ConversationModel, rhs: ConversationModel) -> Bool {
        lhs.activeSessionId == rhs.activeSessionId
            && lhs.items == rhs.items
            && lhs.isWorking == rhs.isWorking
            && lhs.lastEventSequence == rhs.lastEventSequence
            && lhs.lastEventGeneration == rhs.lastEventGeneration
            && lhs.maxActivityDetailLength == rhs.maxActivityDetailLength
            && lhs.committedRecords == rhs.committedRecords
            && lhs.streamingAssistant == rhs.streamingAssistant
            && lhs.hasSeenStartPrompt == rhs.hasSeenStartPrompt
            && lhs.pendingNonAssistantEnds == rhs.pendingNonAssistantEnds
            && lhs.nextIdCounter == rhs.nextIdCounter
    }

    public init(
        snapshot: DaemonSnapshot,
        maxActivityDetailLength: Int = ConversationLimits.maxActivityDetailLength,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.maxActivityDetailLength = max(1, maxActivityDetailLength)
        self.clock = clock
        load(snapshot: snapshot)
    }

    /// Install a replacement snapshot (issue #331): a fresh full snapshot
    /// replaces the projected content while keeping the published revision
    /// when the rows did not move, and raising the row epoch when a shared
    /// row cannot be proven the same. Over a fresh model it degenerates to a
    /// first install; `load` remains the direct install for other callers.
    public mutating func replace(snapshot: DaemonSnapshot) {
        var replacement = self
        replacement.load(snapshot: snapshot)
        replace(with: replacement)
    }

    /// Install an already loaded model through the same replacement planner.
    mutating func replace(with replacement: ConversationModel) {
        let oldRevision = itemsRevision
        let oldEpoch = transcriptEpoch
        let oldReplacementRevision = replacementRevision
        let plan = TranscriptWindow.replacementPlan(
            oldItems: items,
            newItems: replacement.items,
            pinnedStartIndex: nil
        )
        self = replacement
        replacementRevision = oldReplacementRevision &+ 1
        // Decision 10: identical content keeps the published revision (the
        // first install still publishes); append and diverged raise it. A
        // diverged replacement with an unprovable shared row raises the
        // epoch so the view rebuilds row identity.
        switch plan.replacementClass {
        case .identical:
            itemsRevision = oldRevision == 0 ? oldRevision &+ 1 : oldRevision
        case .append, .diverged:
            itemsRevision = oldRevision &+ 1
        }
        if plan.replacementClass == .diverged, !plan.sharedRowsProvable {
            transcriptEpoch = oldEpoch &+ 1
        } else {
            transcriptEpoch = oldEpoch
        }
    }

    /// Replace the conversation state with an attach snapshot.
    public mutating func load(snapshot: DaemonSnapshot) {
        activeSessionId = snapshot.activeSessionId
        committedRecords = []
        activityEntryCache = []
        streamingAssistant = nil
        lastStreamingRenderAt = nil
        streamingRebuildPending = false
        hasSeenStartPrompt = false
        pendingNonAssistantEnds = [:]
        nextIdCounter = 0
        lastEventSequence = snapshot.lastEventSequence
        lastEventGeneration = snapshot.lastEventGeneration
        isWorking = Self.snapshotIndicatesWorking(snapshot.snapshot)

        for message in snapshot.messages {
            appendTranscriptMessage(message, isFromSnapshot: true)
        }
        rebuildItems()
    }

    /// Apply one live daemon frame (typically `type == "session_event"`).
    /// Frames for other sessions, duplicate sequence numbers, and unknown event types
    /// are ignored. Returns `true` when the model state changed the caller
    /// reacts to (a record or the streaming state changed, `isWorking`
    /// flipped); a throttled streaming delta reports true while its
    /// re-projection waits for the next rebuild or a scheduled flush.
    @discardableResult
    public mutating func apply(_ frame: DaemonEventFrame) -> Bool {
        var accepted = false
        return apply(frame, accepted: &accepted)
    }

    @discardableResult
    mutating func apply(_ frame: DaemonEventFrame, accepted: inout Bool) -> Bool {
        accepted = false
        if let expected = activeSessionId,
            let frameSession = frame.activeSessionId,
            frameSession != expected
        {
            return false
        }

        // Issue #116: delivery time of the frame (`meta.emittedAt`), used as
        // the end timestamp of an assistant turn when the event itself
        // carries no `timestamp`.
        let frameTimestamp = parseTimestamp(frame.value["meta"]?["emittedAt"])

        if frame.type == "session_closed" {
            let hadStreaming = streamingAssistant != nil
            let wasWorking = isWorking
            finalizeStreamingAssistant(endedAt: frameTimestamp)
            isWorking = false
            if hadStreaming {
                rebuildItems()
            }
            // A throttled streaming delta can still be waiting for its
            // re-projection; the session is over, so nothing will flush it
            // (issue #73). Reset the flag, not just the visible state.
            streamingRebuildPending = false
            return hadStreaming || wasWorking
        }

        guard frame.type == "session_event" else {
            return false
        }

        if !acceptCursor(sequence: frame.eventSequence, generation: frame.eventGeneration) {
            return false
        }

        guard let event = frame.value["event"],
            let eventType = event["type"]?.stringValue
        else {
            return false
        }

        accepted = true
        let previousWorking = isWorking
        let isStreamingDelta = eventType == "message_update"
        let handled = applySessionEvent(type: eventType, event: event, frameTimestamp: frameTimestamp,
                                        receipt: frame.receivedAt)
        if handled {
            // Issue #71: streaming deltas are re-projected at most once per
            // `ConversationLimits.streamingRenderInterval` (each delta carries
            // the full partial text, so rendering every one re-typesets the
            // message); a throttled delta is flushed by the next rebuild or
            // by `flushPendingStreamingUpdate()`. Every other event rebuilds
            // immediately.
            if isStreamingDelta, let lastRender = lastStreamingRenderAt,
                clock().timeIntervalSince(lastRender) < ConversationLimits.streamingRenderInterval
            {
                streamingRebuildPending = true
            } else {
                rebuildItems()
                lastStreamingRenderAt = isStreamingDelta ? clock() : nil
                streamingRebuildPending = false
            }
        }
        // Issue #71: the previous `items != previousItems` was a full diff of
        // the whole transcript per frame; the event handlers already report
        // whether they changed a record or the streaming state, so `handled`
        // carries that instead (an event that deduped into a no-op, like a
        // repeated spawn-line notice, reports no change, exactly as the array
        // diff did).
        return handled || isWorking != previousWorking
    }

    /// Committed record boundary used to exclude older assistant output from latency spans.
    var committedRecordCount: Int { committedRecords.count }

    /// Inspect only new, already-projected records. The streaming flags are
    /// computed during the same rebuild that publishes `items`.
    func projectedAssistantContent(since boundary: Int) -> (reasoning: Bool, text: Bool) {
        var content = projectedStreamingContent
        for record in committedRecords.dropFirst(boundary) {
            Self.markAssistantContent(record, in: &content)
            if content.reasoning && content.text { break }
        }
        return content
    }

    private static func markAssistantContent(_ record: Record, in content: inout (reasoning: Bool, text: Bool)) {
        switch record {
        case .assistant: content.text = true
        case .activity(let activity) where activity.kind == .thinking: content.reasoning = true
        default: break
        }
    }

    /// Also returns filtered user text so a locally sent message can match
    /// its echo even when it is intentionally absent from the transcript.
    func traceUserEcho(in frame: DaemonEventFrame) -> (text: String, filtered: Bool)? {
        guard frame.sessionEventType == "message_start" || frame.sessionEventType == "message_end",
              let message = frame.value["event"]?["message"], message["role"]?.stringValue == "user"
        else { return nil }
        if frame.sessionEventType == "message_end", pendingNonAssistantEnds["user", default: 0] > 0 {
            return nil  // The matching message_start already supplied this echo.
        }
        guard let text = Self.userEchoText(message) else { return nil }
        let filtered = text.hasPrefix("[harness-digest]") || classifyBracketedUserActivity(text) != nil
        return (text, filtered)
    }

    /// Whether a streaming delta was accepted but not yet re-projected
    /// (issue #71): the view model schedules `flushPendingStreamingUpdate()`
    /// while this is true, so the visible tail lags the stream by at most one
    /// render interval.
    public var isStreamingRebuildPending: Bool {
        streamingRebuildPending
    }

    /// Re-project now when a streaming delta was throttled (issue #71).
    /// Returns whether a rebuild ran.
    @discardableResult
    public mutating func flushPendingStreamingUpdate() -> Bool {
        guard streamingRebuildPending else { return false }
        streamingRebuildPending = false
        rebuildItems()
        lastStreamingRenderAt = clock()
        return true
    }

    // MARK: - Internal record storage

    private struct ActivityRecord: Equatable, Sendable {
        var id: String
        var toolCallId: String?
        /// The original saved tool name, including an empty name. `nil` for live tools.
        let snapshotToolName: String?
        var kind: ActivityEntry.Kind
        var title: String
        var inputText: String?
        var outputText: String?
        /// Whether `inputText` / `outputText` was capped at store time
        /// (issue #71): the entry then renders as truncated, exactly as the
        /// full text did before store-side capping.
        var inputTextCapped: Bool
        var outputTextCapped: Bool
        var isError: Bool
        var isRunning: Bool
        var timestamp: Date?
        var duration: TimeInterval?
        /// The tool's own execution start from its `tool_execution_start`
        /// event, distinct from `timestamp` (the display timestamp, which
        /// stays the assistant message start for rows created from the
        /// message stream). Snapshot-origin rows never take one.
        var executionStartedAt: Date?

        init(
            id: String,
            toolCallId: String? = nil,
            kind: ActivityEntry.Kind,
            title: String,
            inputText: String?,
            outputText: String?,
            isError: Bool,
            isRunning: Bool,
            timestamp: Date?,
            duration: TimeInterval?,
            executionStartedAt: Date? = nil,
            maxDetailLength: Int,
            snapshotToolName: String? = nil
        ) {
            self.id = id
            self.toolCallId = toolCallId
            self.snapshotToolName = snapshotToolName
            self.kind = kind
            self.title = title
            let boundedInput = Self.bounded(inputText, maxDetailLength: maxDetailLength)
            self.inputText = boundedInput.text
            self.inputTextCapped = boundedInput.capped
            let boundedOutput = Self.bounded(outputText, maxDetailLength: maxDetailLength)
            self.outputText = boundedOutput.text
            self.outputTextCapped = boundedOutput.capped
            self.isError = isError
            self.isRunning = isRunning
            self.timestamp = timestamp
            self.duration = duration
            self.executionStartedAt = executionStartedAt
        }

        func toEntry(maxDetailLength: Int) -> ActivityEntry {
            var combined = Self.composeDetail(input: inputText, output: outputText)
            var truncated = inputTextCapped || outputTextCapped
            if combined.count > maxDetailLength {
                combined = String(combined.prefix(maxDetailLength))
                truncated = true
            }
            if truncated {
                combined += "\n… (truncated)"
            }
            return ActivityEntry(
                id: id,
                toolCallId: toolCallId,
                kind: kind,
                title: title,
                detail: combined,
                isTruncated: truncated,
                isError: isError,
                isRunning: isRunning,
                timestamp: timestamp,
                duration: duration
            )
        }

        /// Bound one stored detail text to `maxDetailLength` (issue #71): the
        /// visible detail is truncated to the same cap at display time, so
        /// retaining more only grows memory over hours of tool output.
        static func bounded(
            _ text: String?,
            maxDetailLength: Int
        ) -> (text: String?, capped: Bool) {
            guard let text, text.count > maxDetailLength else { return (text, false) }
            return (String(text.prefix(maxDetailLength)), true)
        }

        private static func composeDetail(input: String?, output: String?) -> String {
            let cleanInput = input?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanOutput = output?.trimmingCharacters(in: .whitespacesAndNewlines)
            switch (cleanInput?.isEmpty == false ? cleanInput : nil,
                    cleanOutput?.isEmpty == false ? cleanOutput : nil)
            {
            case let (i?, o?):
                return "\(i)\n\n--- output ---\n\(o)"
            case let (i?, nil):
                return i
            case let (nil, o?):
                return o
            case (nil, nil):
                return ""
            }
        }

    }

    private enum Record: Equatable, Sendable {
        case startPrompt(UserMessageItem)
        case user(UserMessageItem)
        case assistant(AssistantMessageItem)
        case activity(ActivityRecord)
        case compaction(CompactionItem)
        case error(ErrorItem)
        case spawnLine(SpawnLineItem)
    }

    private struct StreamingAssistantState: Equatable, Sendable {
        let baseId: String
        var message: JSONValue
    }

    // MARK: - Cursor tracking

    private mutating func acceptCursor(sequence: UInt64?, generation: String?) -> Bool {
        if let sequence {
            if let generation {
                if lastEventGeneration == generation,
                    let lastSeq = lastEventSequence,
                    sequence <= lastSeq
                {
                    return false
                }
                lastEventGeneration = generation
                lastEventSequence = sequence
            } else {
                if let lastSeq = lastEventSequence, sequence <= lastSeq {
                    return false
                }
                lastEventSequence = sequence
            }
        }
        return true
    }

    private mutating func nextId(_ prefix: String = "item") -> String {
        nextIdCounter += 1
        return "\(prefix)-\(nextIdCounter)"
    }

    /// Consume one pending `message_end` expectation of `role`. Returns true
    /// when a `message_start` of the same role already applied the message,
    /// so the end must not apply it again (issue #61).
    private mutating func consumeNonAssistantEnd(role: String) -> Bool {
        guard let pending = pendingNonAssistantEnds[role], pending > 0 else {
            return false
        }
        if pending == 1 {
            pendingNonAssistantEnds.removeValue(forKey: role)
        } else {
            pendingNonAssistantEnds[role] = pending - 1
        }
        return true
    }

    // MARK: - Live event handling

    private mutating func applySessionEvent(type: String, event: JSONValue, frameTimestamp: Date?,
                                            receipt: ContinuousClock.Instant) -> Bool {
        switch type {
        case "agent_start", "turn_start":
            isWorking = true
            return false

        case "agent_end":
            let hadStreaming = streamingAssistant != nil
            finalizeStreamingAssistant(endedAt: finalizingTimestamp(event: event, frameTimestamp: frameTimestamp))
            isWorking = false
            return hadStreaming

        case "turn_end":
            let hadStreaming = streamingAssistant != nil
            finalizeStreamingAssistant(endedAt: finalizingTimestamp(event: event, frameTimestamp: frameTimestamp))
            var appendedError = false
            if let errorText = event["error"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                !errorText.isEmpty
            {
                appendedError = appendErrorIfNotDuplicate(
                    message: errorText,
                    isAborted: false,
                    timestamp: parseTimestamp(event["timestamp"])
                )
            } else if let message = event["message"],
                let errorRecord = assistantErrorRecord(from: message, id: nextId("error"))
            {
                if case let .error(item) = errorRecord {
                    appendedError = appendErrorIfNotDuplicate(
                        message: item.message,
                        isAborted: item.isAborted,
                        timestamp: item.timestamp
                    )
                }
            }
            return hadStreaming || appendedError

        case "message_start":
            guard let message = event["message"] else { return false }
            let role = message["role"]?.stringValue ?? ""
            if role == "assistant" {
                finalizeStreamingAssistant(endedAt: finalizingTimestamp(event: event, frameTimestamp: frameTimestamp))
                streamingAssistant = StreamingAssistantState(baseId: nextId("assistant"), message: message)
                isWorking = true
                return true
            }
            if role == "toolResult" {
                finalizeStreamingAssistant(endedAt: finalizingTimestamp(event: event, frameTimestamp: frameTimestamp))
                applyToolResultMessage(message, frameTimestamp: frameTimestamp)
                pendingNonAssistantEnds[role, default: 0] += 1
                return true
            }
            if Self.isKnownNonAssistantRole(role) {
                finalizeStreamingAssistant(endedAt: finalizingTimestamp(event: event, frameTimestamp: frameTimestamp))
                let applied = appendTranscriptMessage(message, receipt: receipt)
                pendingNonAssistantEnds[role, default: 0] += 1
                return applied
            }
            return false

        case "message_update":
            guard let rawMessage = event["message"] ?? event["assistantMessageEvent"]?["partial"] else {
                return false
            }
            guard rawMessage["role"]?.stringValue == "assistant" else {
                return false
            }
            if streamingAssistant != nil {
                streamingAssistant?.message = rawMessage
            } else {
                streamingAssistant = StreamingAssistantState(
                    baseId: nextId("assistant"),
                    message: rawMessage
                )
            }
            isWorking = true
            return true

        case "message_end":
            guard let message = event["message"] else { return false }
            let role = message["role"]?.stringValue ?? ""
            if role == "assistant" {
                let baseId = streamingAssistant?.baseId ?? nextId("assistant")
                streamingAssistant = nil
                let records = expandAssistantMessage(
                    message,
                    baseId: baseId,
                    isStreaming: false,
                    isFinal: true,
                    endedAt: finalizingTimestamp(event: event, frameTimestamp: frameTimestamp)
                )
                committedRecords.append(contentsOf: records)
                return true
            }
            if role == "toolResult" {
                // A `message_start` for the same message already applied it
                // (issue #61); without one, the end is the only carrier.
                if consumeNonAssistantEnd(role: role) {
                    return false
                }
                applyToolResultMessage(message, frameTimestamp: frameTimestamp)
                return true
            }
            if Self.isKnownNonAssistantRole(role) {
                if consumeNonAssistantEnd(role: role) {
                    return false
                }
                finalizeStreamingAssistant(endedAt: finalizingTimestamp(event: event, frameTimestamp: frameTimestamp))
                return appendTranscriptMessage(message, receipt: receipt)
            }
            return false

        case "rlm_child_update":
            // Issue #52: live-only event (never in the attach snapshot) —
            // one line per child at the end of the conversation. The
            // payload's own status is ignored: the tree model is the one
            // source of the line's status.
            guard let child = event["child"],
                let childId = child["id"]?.stringValue,
                !childId.isEmpty
            else { return false }
            let name = child["sessionName"]?.stringValue ?? childId
            return appendOrUpdateSpawnLine(
                childId: childId,
                name: name,
                timestamp: parseTimestamp(event["timestamp"])
            )

        case "tool_execution_start":
            finalizeStreamingAssistant(endedAt: finalizingTimestamp(event: event, frameTimestamp: frameTimestamp))
            let callId = event["toolCallId"]?.stringValue ?? ""
            let toolName = event["toolName"]?.stringValue ?? "tool"
            let args = event["args"]
            let timestamp = parseTimestamp(event["timestamp"])
            // The tool's own execution start: the event's `timestamp`, else
            // the frame's `meta.emittedAt`, else arrival at the model.
            let start = timestamp ?? frameTimestamp ?? clock()
            applyToolExecutionStart(
                toolCallId: callId,
                toolName: toolName,
                args: args,
                timestamp: timestamp,
                start: start
            )
            isWorking = true
            return true

        case "tool_execution_update":
            let callId = event["toolCallId"]?.stringValue ?? ""
            let partial = extractToolOutput(from: event["partialResult"])
            return applyToolExecutionUpdate(toolCallId: callId, output: partial)

        case "tool_execution_end":
            let callId = event["toolCallId"]?.stringValue ?? ""
            let toolName = event["toolName"]?.stringValue ?? "tool"
            let output = extractToolOutput(from: event["result"])
            let isError = event["isError"]?.boolValue ?? false
            let timestamp = parseTimestamp(event["timestamp"])
            applyToolExecutionEnd(
                toolCallId: callId,
                toolName: toolName,
                output: output,
                isError: isError,
                timestamp: timestamp,
                end: finalizingTimestamp(event: event, frameTimestamp: frameTimestamp)
            )
            return true

        case "compaction_start":
            isWorking = true
            return false

        case "compaction_end":
            let aborted = event["aborted"]?.boolValue ?? false
            let skipped = event["skipped"]?.boolValue ?? false
            let errorMessage = event["errorMessage"]?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let result = event["result"]
            let explicitNullResult = result?.isNull == true
                && event["tokensBefore"] == nil
                && event["summary"] == nil
            if !aborted && !skipped && !explicitNullResult
                && (errorMessage == nil || errorMessage?.isEmpty == true)
            {
                finalizeStreamingAssistant(endedAt: finalizingTimestamp(event: event, frameTimestamp: frameTimestamp))
                let tokens = (result?["tokensBefore"] ?? event["tokensBefore"])?.intValue.map(Int.init)
                let summary = (result?["summary"] ?? event["summary"])?.stringValue
                committedRecords.append(
                    .compaction(
                        CompactionItem(
                            id: nextId("compaction"),
                            tokensBefore: tokens,
                            summary: summary,
                            timestamp: parseTimestamp(event["timestamp"])
                        )
                    )
                )
                return true
            }
            if let errorMessage, !errorMessage.isEmpty,
                event["errorSeverity"]?.stringValue == "error"
            {
                return appendErrorIfNotDuplicate(
                    message: errorMessage,
                    isAborted: aborted,
                    timestamp: parseTimestamp(event["timestamp"])
                )
            }
            return false

        default:
            // Unknown event types (model_change, session_info_changed, goal_update, etc.)
            // are skipped cleanly.
            return false
        }
    }

    private mutating func finalizeStreamingAssistant(endedAt: Date?) {
        guard let streaming = streamingAssistant else { return }
        streamingAssistant = nil
        let records = expandAssistantMessage(
            streaming.message,
            baseId: streaming.baseId,
            isStreaming: false,
            isFinal: false,
            endedAt: endedAt
        )
        committedRecords.append(contentsOf: records)
    }

    /// The timestamp a finalizing event gives the assistant turn it closes
    /// (issue #116): the event's own `timestamp` when present, else the
    /// frame's `meta.emittedAt` delivery time.
    private func finalizingTimestamp(event: JSONValue, frameTimestamp: Date?) -> Date? {
        parseTimestamp(event["timestamp"]) ?? frameTimestamp
    }

    private mutating func appendErrorIfNotDuplicate(
        message: String,
        isAborted: Bool,
        timestamp: Date?
    ) -> Bool {
        if case let .error(last) = committedRecords.last,
            last.message == message && last.isAborted == isAborted
        {
            return false
        }
        committedRecords.append(
            .error(ErrorItem(id: nextId("error"), message: message, isAborted: isAborted, timestamp: timestamp))
        )
        return true
    }

    // MARK: - Transcript message decoding

    private static func isKnownNonAssistantRole(_ role: String) -> Bool {
        switch role {
        case "user", "custom", "compactionSummary", "bashExecution", "branchSummary":
            return true
        default:
            return false
        }
    }

    /// Returns whether the message added or changed anything visible (issue
    /// #71: `apply` reports this instead of diffing whole item arrays).
    @discardableResult
    private mutating func appendTranscriptMessage(_ message: JSONValue, isFromSnapshot: Bool = false,
                                                  receipt: ContinuousClock.Instant? = nil) -> Bool {
        if let role = message["role"]?.stringValue {
            switch role {
            case "user":
                return appendUserMessage(message, receipt: receipt)
            case "assistant":
                let baseId = nextId("assistant")
                committedRecords.append(
                    contentsOf: expandAssistantMessage(
                        message, baseId: baseId, isStreaming: false, isFinal: true, isFromSnapshot: isFromSnapshot
                    )
                )
                return true
            case "toolResult":
                applyToolResultMessage(message, isFromSnapshot: isFromSnapshot)
                return true
            case "custom":
                return appendCustomMessage(message)
            case "compactionSummary":
                committedRecords.append(
                    .compaction(
                        CompactionItem(
                            id: nextId("compaction"),
                            tokensBefore: message["tokensBefore"]?.intValue.map(Int.init),
                            summary: message["summary"]?.stringValue,
                            timestamp: parseTimestamp(message["timestamp"])
                        )
                    )
                )
                return true
            case "bashExecution":
                appendBashExecutionMessage(message)
                return true
            case "branchSummary":
                let summary = message["summary"]?.stringValue ?? ""
                guard !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return false
                }
                committedRecords.append(
                    .activity(
                        ActivityRecord(
                            id: nextId("activity"),
                            toolCallId: nil,
                            kind: .other("branch summary"),
                            title: oneLineTitle(prefix: "branch summary", body: summary),
                            inputText: summary,
                            outputText: nil,
                            isError: false,
                            isRunning: false,
                            timestamp: parseTimestamp(message["timestamp"]),
                            duration: nil,
                            maxDetailLength: maxActivityDetailLength
                        )
                    )
                )
                return true
            default:
                // Unknown roles are skipped cleanly.
                return false
            }
        }

        // Also tolerate JSONL compaction entries (`{"type": "compaction", ...}`).
        guard message["type"]?.stringValue == "compaction" else { return false }
        committedRecords.append(
            .compaction(
                CompactionItem(
                    id: nextId("compaction"),
                    tokensBefore: message["tokensBefore"]?.intValue.map(Int.init),
                    summary: message["summary"]?.stringValue,
                    timestamp: parseTimestamp(message["timestamp"])
                )
            )
        )
        return true
    }

    @discardableResult
    private mutating func appendUserMessage(_ message: JSONValue, receipt: ContinuousClock.Instant?) -> Bool {
        guard let text = extractUserDisplayText(message) else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let timestamp = parseTimestamp(message["timestamp"])

        // Harness-injected invisible bookkeeping.
        if trimmed.hasPrefix("[harness-digest]") {
            return false
        }

        // Relayed agent/heartbeat/bash-completion notices delivered with role: "user".
        if let activityKind = classifyBracketedUserActivity(trimmed) {
            let prefix = labelForKind(activityKind)
            committedRecords.append(
                .activity(
                    ActivityRecord(
                        id: nextId("activity"),
                        toolCallId: nil,
                        kind: activityKind,
                        title: oneLineTitle(prefix: prefix, body: trimmed),
                        inputText: trimmed,
                        outputText: nil,
                        isError: false,
                        isRunning: false,
                        timestamp: timestamp,
                        duration: nil,
                        maxDetailLength: maxActivityDetailLength
                    )
                )
            )
            return true
        }

        var item = UserMessageItem(id: nextId("user"), text: text, timestamp: timestamp)
        item.echoReceipt = receipt
        item.echoEffort = message["effort"]?.stringValue
        if !hasSeenStartPrompt {
            hasSeenStartPrompt = true
            committedRecords.append(.startPrompt(item))
        } else {
            committedRecords.append(.user(item))
        }
        return true
    }

    @discardableResult
    private mutating func appendCustomMessage(_ message: JSONValue) -> Bool {
        let customType = message["customType"]?.stringValue ?? "custom"
        let display = message["display"]?.boolValue

        // Hidden bookkeeping custom messages are never shown.
        if display == false {
            return false
        }
        if display == nil && Self.hiddenCustomTypes.contains(customType) {
            return false
        }

        let contentText = extractContentText(message["content"])
        let details = message["details"]
        let timestamp = parseTimestamp(message["timestamp"])

        // Issue #52: the child-terminal notice anchors the spawn line of a
        // finished child at its place in the history (and, live, replaces
        // the running child's line added by `rlm_child_update`); the notice
        // message itself renders as no separate activity entry. A notice
        // without a child id cannot anchor a line and renders as a collapsed
        // subagent event instead of nothing (issue #61).
        if customType == "rlm_child_terminal_notice",
            let childId = details?["childId"]?.stringValue,
            !childId.isEmpty
        {
            let name = details?["sessionName"]?.stringValue ?? childId
            return appendOrUpdateSpawnLine(childId: childId, name: name, timestamp: timestamp)
        }

        let kind = classifyCustomActivity(customType: customType, content: contentText, details: details)
        let prefix = labelForKind(kind)
        let body = contentText.isEmpty ? formatJSONPreview(details) : contentText

        committedRecords.append(
            .activity(
                ActivityRecord(
                    id: nextId("activity"),
                    toolCallId: nil,
                    kind: kind,
                    title: oneLineTitle(prefix: prefix, body: body),
                    inputText: body,
                    outputText: nil,
                    isError: false,
                    isRunning: false,
                    timestamp: timestamp,
                    duration: nil,
                    maxDetailLength: maxActivityDetailLength
                )
            )
        )
        return true
    }

    /// Issue #52: add the spawn line of `childId` — one line per child, at
    /// the end of the conversation — or refresh the name of the existing
    /// line (a re-emitted update or a late terminal notice). Returns whether
    /// anything changed. The committed lines themselves are the dedupe state
    /// (issue #61): a child id whose line is missing is simply (re-)appended
    /// instead of silently dropped. Issue #76: a timestamp the event carries
    /// rides along; an existing line keeps the first timestamp it got.
    @discardableResult
    private mutating func appendOrUpdateSpawnLine(
        childId: String,
        name: String,
        timestamp: Date? = nil
    ) -> Bool {
        guard !childId.isEmpty else { return false }
        // Match on `rlmChildId`, never on the name, so with several children
        // one child's update never rewrites another's line.
        for index in committedRecords.indices {
            guard case let .spawnLine(item) = committedRecords[index],
                item.rlmChildId == childId
            else { continue }
            let newTimestamp = item.timestamp ?? timestamp
            guard item.name != name || newTimestamp != item.timestamp else { return false }
            committedRecords[index] = .spawnLine(
                SpawnLineItem(
                    id: item.id,
                    rlmChildId: item.rlmChildId,
                    name: name,
                    timestamp: newTimestamp
                )
            )
            return true
        }
        committedRecords.append(
            .spawnLine(
                SpawnLineItem(
                    id: "spawn-\(childId)",
                    rlmChildId: childId,
                    name: name,
                    timestamp: timestamp
                )
            )
        )
        return true
    }

    private mutating func appendBashExecutionMessage(_ message: JSONValue) {
        let command = message["command"]?.stringValue ?? ""
        let output = message["output"]?.stringValue
        let exitCode = message["exitCode"]?.intValue
        let cancelled = message["cancelled"]?.boolValue ?? false
        let isError = cancelled || (exitCode != nil && exitCode != 0)
        let timestamp = parseTimestamp(message["timestamp"])
        committedRecords.append(
            .activity(
                ActivityRecord(
                    id: nextId("tool"),
                    toolCallId: nil,
                    kind: .toolCall(name: "bash"),
                    title: oneLineTitle(prefix: "bash", body: command),
                    inputText: command,
                    outputText: output,
                    isError: isError,
                    isRunning: false,
                    timestamp: timestamp,
                    duration: nil,
                    maxDetailLength: maxActivityDetailLength
                )
            )
        )
    }

    private func expandAssistantMessage(
        _ message: JSONValue,
        baseId: String,
        isStreaming: Bool,
        isFinal: Bool,
        endedAt: Date? = nil,
        isFromSnapshot: Bool = false
    ) -> [Record] {
        var result: [Record] = []
        let timestamp = parseTimestamp(message["timestamp"])
        // Issue #116: the elapsed time of the assistant turn (start
        // `message.timestamp` to the finalizing event's timestamp) becomes
        // the duration of the FIRST thinking entry of the message; later
        // thinking blocks keep `nil` so group totals never double-count.
        // A streaming message has not ended yet, and missing or non-positive
        // differences are ignored.
        var pendingThinkingDuration: TimeInterval?
        if !isStreaming, let endedAt, let timestamp, endedAt > timestamp {
            pendingThinkingDuration = endedAt.timeIntervalSince(timestamp)
        }
        var textIndex = 0
        var thinkingIndex = 0
        var toolIndex = 0
        var pendingTextChunks: [String] = []

        func flushPendingText() {
            let joined = pendingTextChunks
                .map { $0 }
                .joined(separator: "\n")
            pendingTextChunks = []
            guard !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            // Issue #71: while streaming, a very long partial renders only
            // its tail (`ConversationLimits.maxStreamingTextLength`); the
            // elided head returns when the message ends.
            let renderedText: String
            let isElided = isStreaming && joined.count > ConversationLimits.maxStreamingTextLength
            if isElided {
                let kept = String(joined.suffix(ConversationLimits.maxStreamingTextLength))
                renderedText = "… earlier streaming output elided\n\n" + kept
            } else {
                renderedText = joined
            }
            let id = "\(baseId)-text-\(textIndex)"
            textIndex += 1
            result.append(
                .assistant(
                    AssistantMessageItem(
                        id: id,
                        text: renderedText,
                        isStreaming: isStreaming,
                        isFinal: isFinal,
                        isElided: isElided,
                        timestamp: timestamp
                    )
                )
            )
        }

        if let plain = message["content"]?.stringValue {
            if !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                pendingTextChunks.append(plain)
            }
        } else if let blocks = message["content"]?.arrayValue {
            for block in blocks {
                let blockType = block["type"]?.stringValue
                switch blockType {
                case "text":
                    if let text = block["text"]?.stringValue,
                        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    {
                        pendingTextChunks.append(text)
                    }
                case nil:
                    // Untagged text blocks (`{"text": "..."}`).
                    if let text = block["text"]?.stringValue,
                        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    {
                        pendingTextChunks.append(text)
                    }
                case "thinking":
                    flushPendingText()
                    if let thinking = block["thinking"]?.stringValue,
                        !thinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    {
                        let id = "\(baseId)-thinking-\(thinkingIndex)"
                        thinkingIndex += 1
                        let thinkingDuration = pendingThinkingDuration
                        pendingThinkingDuration = nil
                        result.append(
                            .activity(
                                ActivityRecord(
                                    id: id,
                                    toolCallId: nil,
                                    kind: .thinking,
                                    title: oneLineTitle(prefix: "thinking", body: thinking),
                                    inputText: thinking,
                                    outputText: nil,
                                    isError: false,
                                    isRunning: isStreaming,
                                    timestamp: timestamp,
                                    duration: thinkingDuration,
                                    maxDetailLength: maxActivityDetailLength
                                )
                            )
                        )
                    }
                case "toolCall":
                    flushPendingText()
                    let callId = block["id"]?.stringValue ?? ""
                    let rawName = block["name"]?.stringValue ?? ""
                    // While streaming, skip nameless placeholder tool calls until named.
                    if isStreaming && rawName.isEmpty {
                        continue
                    }
                    let name = rawName.isEmpty ? "tool" : rawName
                    let args = block["arguments"]
                    let inputText = formatToolArguments(args)
                    let id = callId.isEmpty ? "\(baseId)-tool-\(toolIndex)" : "\(baseId)-tool-\(callId)"
                    toolIndex += 1
                    result.append(
                        .activity(
                            ActivityRecord(
                                id: id,
                                toolCallId: callId.isEmpty ? nil : callId,
                                kind: .toolCall(name: name),
                                title: oneLineTitle(prefix: name, body: toolPreviewLine(args)),
                                inputText: inputText,
                                outputText: nil,
                                isError: false,
                                isRunning: false,
                                timestamp: timestamp,
                                duration: nil,
                                maxDetailLength: maxActivityDetailLength,
                                snapshotToolName: isFromSnapshot ? rawName : nil
                            )
                        )
                    )
                default:
                    // Unknown content block types are skipped cleanly.
                    break
                }
            }
        }

        flushPendingText()

        if !isStreaming,
            let errorRecord = assistantErrorRecord(from: message, id: "\(baseId)-error")
        {
            result.append(errorRecord)
        }

        return result
    }

    private func assistantErrorRecord(from message: JSONValue, id: String) -> Record? {
        let stopReason = message["stopReason"]?.stringValue
        let timestamp = parseTimestamp(message["timestamp"])
        let rawError = message["errorMessage"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        switch stopReason {
        case "aborted":
            let text: String
            if let rawError, !rawError.isEmpty, rawError != "Request was aborted" {
                text = rawError
            } else {
                text = "Operation aborted"
            }
            return .error(ErrorItem(id: id, message: text, isAborted: true, timestamp: timestamp))
        case "error":
            let text = (rawError?.isEmpty == false ? rawError! : "Unknown error")
            return .error(ErrorItem(id: id, message: text, isAborted: false, timestamp: timestamp))
        default:
            return nil
        }
    }

    // MARK: - Tool call pairing & live execution updates

    private func findToolRecordIndex(toolCallId: String) -> Int? {
        guard !toolCallId.isEmpty else { return nil }
        for idx in committedRecords.indices.reversed() {
            if case let .activity(record) = committedRecords[idx],
                record.toolCallId == toolCallId
            {
                return idx
            }
        }
        return nil
    }

    private mutating func applyToolExecutionStart(
        toolCallId: String,
        toolName: String,
        args: JSONValue?,
        timestamp: Date?,
        start: Date?
    ) {
        let resolvedName = toolName.isEmpty ? "tool" : toolName
        let inputText = formatToolArguments(args)
        let preview = toolPreviewLine(args)

        if let index = findToolRecordIndex(toolCallId: toolCallId),
            case var .activity(record) = committedRecords[index]
        {
            record.isRunning = true
            if case let .toolCall(existing) = record.kind, existing.isEmpty || existing == "tool" {
                record.kind = .toolCall(name: resolvedName)
            }
            if record.inputText?.isEmpty != false, let inputText, !inputText.isEmpty {
                let bounded = ActivityRecord.bounded(inputText, maxDetailLength: maxActivityDetailLength)
                record.inputText = bounded.text
                record.inputTextCapped = bounded.capped
                record.title = oneLineTitle(prefix: resolvedName, body: preview)
            }
            // Snapshot-origin rows never take a live execution start.
            if record.snapshotToolName == nil {
                record.executionStartedAt = start
            }
            if record.timestamp == nil {
                record.timestamp = timestamp
            }
            committedRecords[index] = .activity(record)
            invalidateCachedActivityEntry(at: index)
            return
        }

        committedRecords.append(
            .activity(
                ActivityRecord(
                    id: toolCallId.isEmpty ? nextId("tool") : "tool-\(toolCallId)",
                    toolCallId: toolCallId.isEmpty ? nil : toolCallId,
                    kind: .toolCall(name: resolvedName),
                    title: oneLineTitle(prefix: resolvedName, body: preview),
                    inputText: inputText,
                    outputText: nil,
                    isError: false,
                    isRunning: true,
                    timestamp: timestamp,
                    duration: nil,
                    executionStartedAt: start,
                    maxDetailLength: maxActivityDetailLength
                )
            )
        )
    }

    private mutating func applyToolExecutionUpdate(toolCallId: String, output: String) -> Bool {
        guard let index = findToolRecordIndex(toolCallId: toolCallId),
            case let .activity(existing) = committedRecords[index]
        else { return false }
        var record = existing
        if !output.isEmpty {
            let bounded = ActivityRecord.bounded(output, maxDetailLength: maxActivityDetailLength)
            record.outputText = bounded.text
            record.outputTextCapped = bounded.capped
        }
        record.isRunning = true
        // A repeated update with identical output changes nothing visible
        // (issue #73): report no change so the caller skips the rebuild and
        // the render revision stays put.
        guard record != existing else { return false }
        committedRecords[index] = .activity(record)
        invalidateCachedActivityEntry(at: index)
        return true
    }

    private mutating func applyToolExecutionEnd(
        toolCallId: String,
        toolName: String,
        output: String,
        isError: Bool,
        timestamp: Date?,
        end: Date? = nil,
        measuredHistoryDuration: TimeInterval? = nil,
        isFromSnapshot: Bool = false
    ) {
        let resolvedName = toolName.isEmpty ? "tool" : toolName
        if let index = findToolRecordIndex(toolCallId: toolCallId),
            case var .activity(record) = committedRecords[index]
        {
            record.isRunning = false
            record.isError = isError
            if !output.isEmpty {
                let bounded = ActivityRecord.bounded(output, maxDetailLength: maxActivityDetailLength)
                record.outputText = bounded.text
                record.outputTextCapped = bounded.capped
            }
            if let snapshotToolName = record.snapshotToolName {
                if record.duration == nil, snapshotToolName == toolName {
                    record.duration = measuredHistoryDuration
                }
            } else if record.duration == nil,
                let start = record.executionStartedAt,
                let end,
                end > start
            {
                // Fill-if-nil: the first end wins, and later duplicate ends
                // or results do not extend a recorded duration. The
                // assistant message start (`record.timestamp`) is never a
                // tool start; a live row without its own execution start
                // stays untimed. Non-positive differences are ignored.
                record.duration = end.timeIntervalSince(start)
            }
            committedRecords[index] = .activity(record)
            invalidateCachedActivityEntry(at: index)
            return
        }

        committedRecords.append(
            .activity(
                ActivityRecord(
                    id: toolCallId.isEmpty ? nextId("tool") : "tool-\(toolCallId)",
                    toolCallId: toolCallId.isEmpty ? nil : toolCallId,
                    kind: .toolCall(name: resolvedName),
                    title: oneLineTitle(prefix: resolvedName, body: output),
                    inputText: nil,
                    outputText: output,
                    isError: isError,
                    isRunning: false,
                    timestamp: timestamp,
                    duration: isFromSnapshot ? measuredHistoryDuration : nil,
                    maxDetailLength: maxActivityDetailLength,
                    snapshotToolName: isFromSnapshot ? toolName : nil
                )
            )
        )
    }

    /// Built-in Python kernel elapsed time, not the time since the assistant started.
    private static func measuredHistoryToolDuration(_ message: JSONValue) -> TimeInterval? {
        guard message["role"]?.stringValue == "toolResult",
            message["toolCallId"]?.stringValue?.isEmpty == false,
            message["toolName"]?.stringValue == "python_repl",
            let details = message["details"],
            details["kernelRestarted"]?.boolValue != nil,
            let status = details["status"]?.stringValue,
            status == "ok" || status == "error" || status == "aborted",
            let milliseconds = details["durationMs"]?.intValue,
            (0...86_400_000).contains(milliseconds)
        else { return nil }
        return Double(milliseconds) / 1_000
    }

    private mutating func applyToolResultMessage(
        _ message: JSONValue,
        frameTimestamp: Date? = nil,
        isFromSnapshot: Bool = false
    ) {
        let callId = message["toolCallId"]?.stringValue ?? ""
        let toolName = message["toolName"]?.stringValue ?? ""
        let output = extractContentText(message["content"])
        let isError = message["isError"]?.boolValue ?? false
        let timestamp = parseTimestamp(message["timestamp"])
        applyToolExecutionEnd(
            toolCallId: callId,
            toolName: toolName,
            output: output,
            isError: isError,
            timestamp: timestamp,
            end: timestamp ?? frameTimestamp,
            measuredHistoryDuration: Self.measuredHistoryToolDuration(message),
            isFromSnapshot: isFromSnapshot
        )
    }

    // MARK: - Grouping into visible ConversationItems

    /// Drop the memoized projection of the record at `index` (its stored
    /// text or state changed in place), keeping the cache aligned with
    /// `committedRecords` (issue #71).
    private mutating func invalidateCachedActivityEntry(at index: Int) {
        if activityEntryCache.count < committedRecords.count {
            activityEntryCache.append(
                contentsOf: Array(repeating: nil, count: committedRecords.count - activityEntryCache.count)
            )
        }
        if activityEntryCache.indices.contains(index) {
            activityEntryCache[index] = nil
        }
    }

    private mutating func rebuildItems() {
        let committedCount = committedRecords.count
        // Align the memoization cache with the committed records: appends
        // since the last rebuild extend it with empty slots; `load` already
        // cleared it (issue #71).
        if activityEntryCache.count < committedCount {
            activityEntryCache.append(
                contentsOf: Array(repeating: nil, count: committedCount - activityEntryCache.count)
            )
        } else if activityEntryCache.count > committedCount {
            activityEntryCache.removeLast(activityEntryCache.count - committedCount)
        }
        var allRecords = committedRecords
        if let streaming = streamingAssistant {
            allRecords.append(
                contentsOf: expandAssistantMessage(
                    streaming.message,
                    baseId: streaming.baseId,
                    isStreaming: true,
                    isFinal: false
                )
            )
        }

        // A spawn line flushes the pending activity group only when a visible
        // message follows it in the records: a notice anchored in the history
        // keeps its place between the activities around it. The line of a
        // live `rlm_child_update` has nothing after it (issue #52: it goes to
        // the end of the conversation), so it is deferred past the group
        // instead of splitting it in two (issue #61).
        // One reverse pass instead of a scan per spawn line (issue #71: the
        // per-line scan was O(spawn lines x records) per frame).
        var flushingSpawnLineIndices = Set<Int>()
        var visibleMessageFollows = false
        for index in allRecords.indices.reversed() {
            switch allRecords[index] {
            case .startPrompt, .user, .assistant, .compaction, .error:
                visibleMessageFollows = true
            case .spawnLine:
                if visibleMessageFollows {
                    flushingSpawnLineIndices.insert(index)
                }
            case .activity:
                break
            }
        }

        var projected: [ConversationItem] = []
        var pendingActivities: [ActivityEntry] = []
        var deferredSpawnLines: [SpawnLineItem] = []

        func flushActivities() {
            if !pendingActivities.isEmpty {
                let groupId = "group-\(pendingActivities[0].id)"
                projected.append(.activityGroup(ActivityGroup(id: groupId, entries: pendingActivities)))
                pendingActivities = []
            }
            for line in deferredSpawnLines {
                projected.append(.spawnLine(line))
            }
            deferredSpawnLines = []
        }

        projectedStreamingContent = (false, false)
        for (index, record) in allRecords.enumerated() {
            if index >= committedCount { Self.markAssistantContent(record, in: &projectedStreamingContent) }
            switch record {
            case let .activity(activity):
                // Memoized projection (issue #71): records that did not
                // change since their entry was computed are reused instead of
                // re-trimming and re-truncating their detail text. Records
                // past the committed ones belong to the streaming message and
                // are re-projected every time (they are few and always new).
                if index < committedCount, let cached = activityEntryCache[index] {
                    pendingActivities.append(cached)
                } else {
                    let entry = activity.toEntry(maxDetailLength: maxActivityDetailLength)
                    if index < committedCount {
                        activityEntryCache[index] = entry
                    }
                    pendingActivities.append(entry)
                }
            case let .startPrompt(item):
                flushActivities()
                projected.append(.startPrompt(item))
            case let .user(item):
                flushActivities()
                projected.append(.user(item))
            case let .assistant(item):
                flushActivities()
                projected.append(.assistant(item))
            case let .compaction(item):
                flushActivities()
                projected.append(.compaction(item))
            case let .error(item):
                flushActivities()
                projected.append(.error(item))
            case let .spawnLine(item):
                if flushingSpawnLineIndices.contains(index) {
                    flushActivities()
                    projected.append(.spawnLine(item))
                } else {
                    deferredSpawnLines.append(item)
                }
            }
        }
        flushActivities()
        items = projected
        itemsRevision &+= 1
    }

    // MARK: - Classification & extraction helpers

    private static let hiddenCustomTypes: Set<String> = [
        "harness_digest",
        "ipython_state",
        "refinement_notice",
    ]

    static func snapshotIndicatesWorking(_ snapshotHeader: JSONValue) -> Bool {
        if snapshotHeader["state"]?["isStreaming"]?.boolValue == true {
            return true
        }
        if snapshotHeader["summary"]?["activity"]?.stringValue == "working" {
            return true
        }
        if snapshotHeader["state"]?["status"]?.stringValue == "working" {
            return true
        }
        return false
    }

    /// Only the fleet relay prefix is classified here. Heartbeat prompts,
    /// async-bash completions and agent messages arrive as custom messages
    /// (role `custom` with a `customType`), never as plain user text — see
    /// `classifyCustomActivity`. Classifying those prefixes on role `user`
    /// would swallow a genuine user message that literally starts with them
    /// (issue #61).
    private func classifyBracketedUserActivity(_ text: String) -> ActivityEntry.Kind? {
        if text.hasPrefix("[fleet] from:") {
            return .agentMessage
        }
        return nil
    }

    private func classifyCustomActivity(
        customType: String,
        content: String,
        details: JSONValue?
    ) -> ActivityEntry.Kind {
        switch customType {
        case "heartbeat_prompt", "heartbeat":
            return .heartbeat
        case "subagent_result", "rlm_child_result", "rlm_child_status", "rlm_child_terminal_notice":
            return .subagentReply
        case "agent_message":
            let senderRole = details?["senderRole"]?.stringValue
                ?? details?["fromRole"]?.stringValue
                ?? details?["role"]?.stringValue
            if senderRole == "child"
                || content.hasPrefix("[agent-message from child")
                || content.hasPrefix("[subagent")
            {
                return .subagentReply
            }
            return .agentMessage
        case "async_bash_completion":
            return .other("async bash")
        default:
            return .other(customType)
        }
    }

    private func labelForKind(_ kind: ActivityEntry.Kind) -> String {
        switch kind {
        case let .toolCall(name): return name
        case .subagentReply: return "subagent reply"
        case .agentMessage: return "agent message"
        case .heartbeat: return "heartbeat"
        case .thinking: return "thinking"
        case let .other(label): return label
        }
    }

    static func userEchoText(_ message: JSONValue) -> String? {
        guard message["role"] == .string("user"),
              let text = Self.extractUserDisplayText(message)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    private func extractUserDisplayText(_ message: JSONValue) -> String? {
        Self.extractUserDisplayText(message)
    }

    private static func extractUserDisplayText(_ message: JSONValue) -> String? {
        let text = extractPlainContentText(message["content"])
        if !text.isEmpty {
            return text
        }
        if let blocks = message["content"]?.arrayValue, !blocks.isEmpty {
            return "[image]"
        }
        return nil
    }

    private func extractContentText(_ content: JSONValue?) -> String {
        Self.extractPlainContentText(content)
    }

    private static func extractPlainContentText(_ content: JSONValue?) -> String {
        guard let content else { return "" }
        if let plain = content.stringValue {
            return plain
        }
        guard let blocks = content.arrayValue else { return "" }
        return blocks.compactMap { block -> String? in
            if let plain = block.stringValue { return plain }
            let type = block["type"]?.stringValue
            if type == nil || type == "text" {
                return block["text"]?.stringValue
            }
            return nil
        }.joined(separator: "\n")
    }

    private func extractToolOutput(from value: JSONValue?) -> String {
        guard let value, !value.isNull else { return "" }
        if let plain = value.stringValue {
            return plain
        }
        if let content = value["content"] {
            let text = extractContentText(content)
            if !text.isEmpty { return text }
        }
        if let output = value["output"]?.stringValue {
            return output
        }
        return formatJSONPreview(value)
    }

    private func toolPreviewLine(_ args: JSONValue?) -> String {
        guard let args, !args.isNull else { return "" }
        if let obj = args.objectValue {
            for key in ["code", "command", "path", "query", "message", "prompt", "url"] {
                if let value = obj[key]?.stringValue, !value.isEmpty {
                    return value
                }
            }
        }
        return formatJSONPreview(args)
    }

    private func formatToolArguments(_ args: JSONValue?) -> String? {
        guard let args, !args.isNull else { return nil }
        if let plain = args.stringValue {
            return plain
        }
        if let obj = args.objectValue, obj.isEmpty {
            return nil
        }
        if let obj = args.objectValue, obj.count == 1 {
            if let code = obj["code"]?.stringValue { return code }
            if let cmd = obj["command"]?.stringValue { return cmd }
        }
        return formatJSONPreview(args)
    }

    private func formatJSONPreview(_ value: JSONValue?) -> String {
        guard let value, !value.isNull else { return "" }
        if let plain = value.stringValue { return plain }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private func oneLineTitle(prefix: String, body: String) -> String {
        let firstLine = body
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty }) ?? ""
        guard !firstLine.isEmpty else { return prefix }
        let maxPreview = 80
        let clipped = firstLine.count > maxPreview
            ? String(firstLine.prefix(maxPreview)) + "…"
            : firstLine
        return "\(prefix): \(clipped)"
    }

    private func parseTimestamp(_ value: JSONValue?) -> Date? {
        Self.messageTimestamp(value)
    }

    static func messageTimestamp(_ value: JSONValue?) -> Date? {
        guard let value else { return nil }
        if let iso = value.stringValue {
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(iso) {
                return date
            }
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(iso) {
                return date
            }
            return nil
        }
        if let ms = value.doubleValue, ms.isFinite, ms > 0 {
            return Date(timeIntervalSince1970: ms / 1000.0)
        }
        return nil
    }
}
