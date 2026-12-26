import CoreFoundation
import FleetCore
import Foundation
import SwiftUI

struct BuildStamp {
    enum Provenance {
        case git(commit: String, isDirty: Bool)
        case local
    }

    let provenance: Provenance
    let builtAt: Date?

    private static let localBuild = "local build"

    init?(info: [String: Any]) {
        guard let commit = info["PrimeFleetBuildCommit"] as? String else { return nil }
        let dirty = info["PrimeFleetBuildDirty"]
        if commit == Self.localBuild {
            guard dirty == nil else { return nil }
            provenance = .local
        } else {
            let bytes = commit.utf8
            guard bytes.count == 40 || bytes.count == 64,
                bytes.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                let boolean = dirty as? NSNumber,
                CFGetTypeID(boolean) == CFBooleanGetTypeID()
            else { return nil }
            provenance = .git(commit: commit, isDirty: boolean.boolValue)
        }

        if let date = info["PrimeFleetBuildDate"] as? Date,
            (0..<253_402_300_800).contains(date.timeIntervalSince1970)
        {
            builtAt = date
        } else {
            builtAt = nil
        }
    }

    var showsAge: Bool {
        if case .git = provenance { return builtAt != nil }
        return false
    }

    static func label(for stamp: Self?, now: Date) -> String {
        guard let stamp else { return "dev" }
        switch stamp.provenance {
        case let .git(commit, isDirty):
            let age = stamp.age(relativeTo: now).map { " - \($0)" } ?? ""
            return String(commit.prefix(7)) + age + (isDirty ? " (dirty)" : "")
        case .local:
            return localBuild
        }
    }

    static func help(for stamp: Self?) -> String {
        guard let stamp else { return "Build stamp unavailable" }
        let built = stamp.builtAt?.ISO8601Format() ?? "unavailable"
        switch stamp.provenance {
        case let .git(commit, isDirty):
            return "Commit: \(commit)\nBuilt: \(built)\nWorktree: \(isDirty ? "dirty" : "clean")"
        case .local:
            return "Commit: unavailable (local build)\nBuilt: \(built)"
        }
    }

    private func age(relativeTo now: Date) -> String? {
        guard let builtAt else { return nil }
        let elapsed = now.timeIntervalSince(builtAt)
        guard elapsed.isFinite else { return nil }
        if elapsed < 0 { return "now" }
        // RelativeTime converts elapsed to Int; Double(Int.max) rounds up on 64-bit.
        guard elapsed < Double(Int.max) else { return nil }
        return RelativeTime.format(builtAt, relativeTo: now)
    }
}

private struct BuildStampKey: EnvironmentKey {
    static let defaultValue: BuildStamp? = nil
}

extension EnvironmentValues {
    var buildStamp: BuildStamp? {
        get { self[BuildStampKey.self] }
        set { self[BuildStampKey.self] = newValue }
    }
}
