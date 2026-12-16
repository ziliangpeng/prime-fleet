import Foundation

/// The four sidebar switcher tabs as one content-free, immutable sample.
struct SidebarInventory: Equatable, Sendable {
    struct Counts: Equatable, Sendable {
        let total: Int
        let visible: Int
        let online: Int
        let running: Int
        let unread: Int
    }

    private let bots: Counts
    private let sessions: Counts
    private let longRunning: Counts
    private let cron: Counts

    init(tally: (SidebarListKind) -> Counts) {
        bots = tally(.bots)
        sessions = tally(.sessions)
        longRunning = tally(.longRunning)
        cron = tally(.cron)
    }

    subscript(tab: SidebarListKind) -> Counts {
        switch tab {
        case .bots: bots
        case .sessions: sessions
        case .longRunning: longRunning
        case .cron: cron
        }
    }

    /// Count only the retained records not represented by visible rows. Retired
    /// bot entities and their old root sessions are intentionally independent.
    static func retainedCounts(
        snapshot: RosterSnapshot,
        archivedKeys: [String],
        visibleBots: [SidebarEntry],
        visibleSessions: [SidebarEntry]
    ) -> [SidebarListKind: Int] {
        var counts: [SidebarListKind: Int] = [:]
        var knownBotNames = Set(snapshot.bots.map(\.key))
        for bot in snapshot.retiredBots where knownBotNames.insert(bot.name).inserted {
            counts[SidebarListKind.botTab(for: bot.labels), default: 0] += 1
        }

        let roots = snapshot.rawSessions.filter { $0.rlmDepth == 0 }
        var durableIDs = Set<String>()
        var aliases: [String: String] = [:]
        var ambiguous = Set<String>()
        for root in roots {
            guard let durableID = root.sessionId else { continue }
            durableIDs.insert(durableID)
            let alias = root.activeSessionId
            if let existing = aliases[alias], existing != durableID {
                ambiguous.insert(alias)
            } else {
                aliases[alias] = durableID
            }
        }
        func canonical(_ key: String) -> String {
            guard !durableIDs.contains(key), !ambiguous.contains(key) else { return key }
            return aliases[key] ?? key
        }

        var represented = Set<String>()
        for row in snapshot.bots + visibleBots + visibleSessions {
            // Fleet records may store an active alias in their sessionId field.
            let durableID = row.kind.isBotList ? canonical(row.sessionId) : row.durableSessionId
            represented.insert(durableID ?? canonical(row.key))
            if let activeID = row.activeSessionId {
                represented.insert(canonical(activeID))
            }
        }

        var archiveOnly = Set(archivedKeys.map(canonical))
        for root in roots where root.lifecycle == "archived" {
            archiveOnly.insert(root.sessionId ?? canonical(root.activeSessionId))
        }
        archiveOnly.subtract(represented)
        counts[.sessions] = archiveOnly.count
        return counts
    }
}
