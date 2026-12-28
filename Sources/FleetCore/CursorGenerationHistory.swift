import Foundation

/// Snapshot-committed cursor generations, newest last. The lifecycle commits
/// this value only after admission; ingress computes a candidate under its lock.
struct CursorGenerationHistory: Sendable {
    enum Relation: Equatable {
        case legacy, current, earlier, unknown
    }

    let generations: [String]
    var current: String? { generations.last }

    init(committing generation: String? = nil, prior: [String] = []) {
        guard let generation, !generation.isEmpty else {
            generations = []
            return
        }
        var newestFirst = [generation]
        for earlier in prior.reversed() where !earlier.isEmpty && !newestFirst.contains(earlier) {
            newestFirst.append(earlier)
            if newestFirst.count == 4 { break }
        }
        generations = newestFirst.reversed()
    }

    func classify(_ generation: String?) -> Relation {
        guard let current, let generation else { return .legacy }
        if generation == current { return .current }
        return generations.contains(generation) ? .earlier : .unknown
    }
}
