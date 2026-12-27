import Foundation

// NOTES for the integration tranche (issue #319, plan §3.1 — the rules this
// pure type implements; they become requirements/system/transcript-cache.md
// when FleetViewModel wires the cache):
//
// * Key: the durable session id. No durable id means no entry (an empty key
//   stores nothing).
// * Value: the ConversationModel as loaded, plus live id, worker id,
//   generation and sequence — the facts commitAttach's rejection step and
//   the saved-copy UI need.
// * Only snapshots whose `DaemonSnapshot.proof` says proven are stored. The
//   verdict is decided elsewhere from raw wire facts (#331); this type only
//   reads it.
// * Limits: 16 entries, 32 MB of item text in total, 8 MB per entry;
//   least recently used goes first. Reads count as use.
// * Every accepted result decides about the old entry: accepted + proven +
//   storable -> replaced; accepted + proven but empty or over a limit ->
//   removed (an empty full snapshot cannot bring an older copy back);
//   accepted but not proven -> removed; rejected result -> removed
//   (FVM calls `remove`); failed attach or stale result -> kept (FVM calls
//   nothing — a failed refresh never removes).
// * Other removal: after a successful local Archive or Retire
//   (`remove`), and when a successful roster has no visible row for the id
//   (`retainOnly`). While Archive or Retire runs for an id, storing that id
//   is refused.
// * Off switch: `enabled: false` (the defaults key
//   `local.prime-fleet transcriptCacheEnabled -bool false`) makes every
//   read a miss and every mutation a no-op.
// * Children, side questions and demo mode are not cached — the caller only
//   stores roots (the proof's root rule already excludes children).

/// One cached transcript: the conversation as loaded from the last proven
/// full snapshot, plus the identity facts of that snapshot (issue #319).
struct TranscriptCacheEntry: Equatable, Sendable {
    /// The conversation exactly as loaded; no live events are added.
    let conversation: ConversationModel
    /// Live (active) session id of the stored snapshot.
    let liveSessionId: String
    /// `workerInstanceId` from the snapshot summary, when present.
    let workerInstanceId: String?
    /// Event generation of the stored snapshot.
    let lastEventGeneration: String?
    /// Event sequence of the stored snapshot.
    let lastEventSequence: UInt64?
}

/// Small bounded memory cache of recently loaded root transcripts
/// (issue #319, plan §3.1). Final class with an internal lock: production
/// reads and writes happen on the main actor from FleetViewModel paths, but
/// every method is safe to call from any thread (the lock is never nested
/// and no callback runs while it is held).
public final class TranscriptCache: @unchecked Sendable {
    /// What `store` decided about the entry for that durable id (plan §3.1
    /// result table). "Removed" outcomes also apply when no old entry
    /// existed: nothing is stored either way.
    enum StoreOutcome: Equatable, Sendable {
        /// Inserted as a new entry.
        case stored
        /// Replaced an existing entry for the same durable id.
        case replaced
        /// Not proven: nothing stored, any old entry removed.
        case removedNotProven
        /// Proven but the conversation is empty: nothing stored, any old
        /// entry removed.
        case removedEmpty
        /// Proven but over a text limit: nothing stored, any old entry
        /// removed.
        case removedOverLimit
        /// No durable id: nothing changes.
        case skippedNoDurableID
        /// The cache is off: nothing changes.
        case skippedDisabled
        /// Archive or Retire is running for this id: nothing changes (the
        /// old entry, if any, is kept).
        case refusedArchiveOrRetireRunning
    }

    /// Defaults: 16 entries, 32 MB of item text in total, 8 MB per entry.
    static let defaultMaxEntries = 16
    static let defaultMaxTotalTextBytes = 32 * 1024 * 1024
    static let defaultMaxEntryTextBytes = 8 * 1024 * 1024

    private struct Record {
        var entry: TranscriptCacheEntry
        var textBytes: Int
        var lastUsed: UInt64
    }

    private let lock = NSLock()
    private let enabled: Bool
    private let maxEntries: Int
    private let maxTotalTextBytes: Int
    private let maxEntryTextBytes: Int
    private var records: [String: Record] = [:]
    private var useCounter: UInt64 = 0
    /// Durable ids with a local Archive or Retire in flight; storing these
    /// is refused until the run finishes (or a removal clears the mark).
    private var archiveOrRetireRunning: Set<String> = []

    /// `enabled: false` is the preference off switch: every read misses and
    /// every mutation is a no-op. The limits are injectable for tests.
    init(
        enabled: Bool = true,
        maxEntries: Int = TranscriptCache.defaultMaxEntries,
        maxTotalTextBytes: Int = TranscriptCache.defaultMaxTotalTextBytes,
        maxEntryTextBytes: Int = TranscriptCache.defaultMaxEntryTextBytes
    ) {
        self.enabled = enabled
        self.maxEntries = max(1, maxEntries)
        self.maxTotalTextBytes = max(1, maxTotalTextBytes)
        self.maxEntryTextBytes = max(1, maxEntryTextBytes)
    }

    /// The cached entry for a durable id, or nil. Reading counts as a use
    /// for least-recently-used eviction.
    func entry(durableSessionId: String) -> TranscriptCacheEntry? {
        lock.withLock {
            guard enabled, let record = records[durableSessionId] else { return nil }
            useCounter += 1
            records[durableSessionId]?.lastUsed = useCounter
            return record.entry
        }
    }

    /// Number of entries currently held (0 when disabled).
    var count: Int {
        lock.withLock { records.count }
    }

    /// Apply one accepted attach result (plan §3.1 result table). The
    /// conversation must be the model as loaded from `snapshot`; the entry
    /// facts (live id, worker id, generation, sequence) are read from the
    /// snapshot, and only a snapshot whose proof says proven is ever
    /// stored. A failed attach or a stale result is simply not reported
    /// here: the old entry is kept.
    @discardableResult
    func store(
        durableSessionId: String,
        snapshot: DaemonSnapshot,
        conversation: ConversationModel
    ) -> StoreOutcome {
        let bytes = TranscriptCache.itemTextByteCount(conversation)
        return lock.withLock {
            guard enabled else { return .skippedDisabled }
            guard !durableSessionId.isEmpty else { return .skippedNoDurableID }
            guard !archiveOrRetireRunning.contains(durableSessionId) else {
                return .refusedArchiveOrRetireRunning
            }
            guard snapshot.proof?.proven == true else {
                records[durableSessionId] = nil
                return .removedNotProven
            }
            guard !conversation.items.isEmpty else {
                records[durableSessionId] = nil
                return .removedEmpty
            }
            guard bytes <= maxEntryTextBytes else {
                records[durableSessionId] = nil
                return .removedOverLimit
            }
            let entry = TranscriptCacheEntry(
                conversation: conversation,
                liveSessionId: snapshot.activeSessionId,
                workerInstanceId: snapshot.snapshot["summary"]?["workerInstanceId"]?.stringValue,
                lastEventGeneration: snapshot.lastEventGeneration,
                lastEventSequence: snapshot.lastEventSequence
            )
            let existed = records[durableSessionId] != nil
            useCounter += 1
            records[durableSessionId] = Record(entry: entry, textBytes: bytes, lastUsed: useCounter)
            // Enforce the count and total-text limits by evicting the least
            // recently used other entries first.
            while records.count > maxEntries || totalTextBytesLocked() > maxTotalTextBytes,
                let victim = leastRecentlyUsedLocked(excluding: durableSessionId)
            {
                records[victim] = nil
            }
            // The new entry alone is over the total budget: it cannot stay.
            if totalTextBytesLocked() > maxTotalTextBytes {
                records[durableSessionId] = nil
                return .removedOverLimit
            }
            return existed ? .replaced : .stored
        }
    }

    /// Remove the entry for a durable id: after a successful local Archive
    /// or Retire, or for any other reason the caller owns. Also clears an
    /// Archive/Retire running mark for the id (a finished run). Returns
    /// whether an entry was removed.
    @discardableResult
    func remove(durableSessionId: String) -> Bool {
        lock.withLock {
            archiveOrRetireRunning.remove(durableSessionId)
            guard enabled else { return false }
            let existed = records[durableSessionId] != nil
            records[durableSessionId] = nil
            return existed
        }
    }

    /// Keep only the entries whose durable id is still a visible roster
    /// row; a successful roster with no visible row for an id removes its
    /// entry. Returns the removed ids.
    @discardableResult
    func retainOnly(visibleDurableSessionIds: Set<String>) -> [String] {
        lock.withLock {
            guard enabled else { return [] }
            var removed: [String] = []
            for id in records.keys where !visibleDurableSessionIds.contains(id) {
                records[id] = nil
                removed.append(id)
            }
            return removed
        }
    }

    /// A local Archive or Retire started for this durable id: storing it is
    /// refused until the run finishes.
    func noteArchiveOrRetireStarted(durableSessionId: String) {
        lock.withLock {
            guard enabled, !durableSessionId.isEmpty else { return }
            archiveOrRetireRunning.insert(durableSessionId)
        }
    }

    /// The local Archive or Retire for this id finished (any outcome); a
    /// successful one additionally removes the entry via `remove`.
    func noteArchiveOrRetireFinished(durableSessionId: String) {
        _ = lock.withLock {
            archiveOrRetireRunning.remove(durableSessionId)
        }
    }

    // MARK: - Internals (all under the lock)

    private func totalTextBytesLocked() -> Int {
        var total = 0
        for record in records.values { total += record.textBytes }
        return total
    }

    private func leastRecentlyUsedLocked(excluding keptID: String) -> String? {
        var victim: (id: String, lastUsed: UInt64)?
        for (id, record) in records where id != keptID {
            if victim == nil || record.lastUsed < victim!.lastUsed {
                victim = (id, record.lastUsed)
            }
        }
        return victim?.id
    }

    // MARK: - Size metric

    /// UTF-8 byte count of the text the conversation's items render (user
    /// and assistant text, activity titles and details, compaction
    /// summaries, error lines, spawn names, clip transcripts). This is the
    /// budget the limits watch; real memory use is higher (the model also
    /// holds records and blocks) and needs profiling.
    static func itemTextByteCount(_ conversation: ConversationModel) -> Int {
        var total = 0
        for item in conversation.items {
            switch item {
            case let .startPrompt(item): total += item.text.utf8.count
            case let .user(item): total += item.text.utf8.count
            case let .assistant(item): total += item.text.utf8.count
            case let .activityGroup(group):
                for entry in group.entries {
                    total += entry.title.utf8.count + entry.detail.utf8.count
                }
            case let .compaction(item): total += (item.summary ?? "").utf8.count
            case let .error(item): total += item.message.utf8.count
            case let .spawnLine(item): total += item.name.utf8.count
            case let .voiceClip(item): total += (item.transcript ?? "").utf8.count
            }
        }
        return total
    }
}
