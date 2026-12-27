import CryptoKit
import Darwin
import FleetCore
import Foundation
import Observation
import Testing
@testable import PrimeFleet

// Tests for the voice clip index recovery alert (issue #340): unlike the
// state recovery alert, reports are deduplicated by value, because the clip
// store reports the same backup on every load while a corrupt `index.json`
// sits in place. Each distinct outcome is presented once; a seen value never
// returns after dismissal. No real application support is ever touched.

@MainActor
@Test func corruptIndexAlertPresentsEachDistinctOutcomeOnce() {
    let alert = VoiceIndexRecoveryAlert()
    let clips = FileManager.default.temporaryDirectory
        .appendingPathComponent("voice-clips", isDirectory: true)
    let backup = clips.appendingPathComponent("index.json.corrupt-fake")

    #expect(alert.recovery == nil)
    // Repeated reports of the same backup while the corrupt file is in
    // place keep the single presentation.
    alert.report(.backedUp(backup))
    alert.report(.backedUp(backup))
    #expect(alert.recovery == .backedUp(backup))

    // A distinct outcome presents even while the first is showing.
    alert.report(.backupFailed(clips.appendingPathComponent("index.json")))
    #expect(alert.recovery == .backupFailed(clips.appendingPathComponent("index.json")))
}

@MainActor
@Test func corruptIndexAlertShowsABackupFailureAfterADismissedBackup() {
    let alert = VoiceIndexRecoveryAlert()
    let clips = FileManager.default.temporaryDirectory
        .appendingPathComponent("voice-clips", isDirectory: true)
    let backup = clips.appendingPathComponent("index.json.corrupt-fake")
    let source = clips.appendingPathComponent("index.json")

    alert.report(.backedUp(backup))
    alert.dismiss()
    #expect(alert.recovery == nil)

    // The earlier outcome never re-presents, but a later backup failure is
    // a new value and still surfaces.
    alert.report(.backedUp(backup))
    #expect(alert.recovery == nil)
    alert.report(.backupFailed(source))
    #expect(alert.recovery == .backupFailed(source))
}

@MainActor
@Test func corruptIndexAlertNeverRepresentsASeenValueAfterDismissal() {
    let alert = VoiceIndexRecoveryAlert()
    let clips = FileManager.default.temporaryDirectory
        .appendingPathComponent("voice-clips", isDirectory: true)
    let backup = clips.appendingPathComponent("index.json.corrupt-fake")
    let otherBackup = clips.appendingPathComponent("index.json.corrupt-other")
    let source = clips.appendingPathComponent("index.json")

    alert.report(.backedUp(backup))
    alert.report(.backupFailed(source))
    alert.dismiss()

    // Every seen value stays dismissed...
    alert.report(.backedUp(backup))
    alert.report(.backupFailed(source))
    #expect(alert.recovery == nil)

    // ...while a genuinely new outcome (a different corrupt file's backup)
    // still presents.
    alert.report(.backedUp(otherBackup))
    #expect(alert.recovery == .backedUp(otherBackup))
    alert.dismiss()
    #expect(alert.recovery == nil)
}

@MainActor
@Test func productionStartupWiringReportsACorruptClipIndex() async throws {
    // The shell wiring is load-bearing (issue #340): the production startup
    // path must pass the alert's reporting closure into the view model's
    // internally built clip store. Reading the store's index once (here,
    // through the view model's own store) recovers the corrupt file and
    // reports the backup — dropping the passthrough anywhere between
    // makeStartupViewModel, makeProduction, and the store init fails this.
    let fm = FileManager.default
    let directory = fm.temporaryDirectory
        .appendingPathComponent("pf-voice-index-alert-\(UUID())", isDirectory: true)
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: directory) }
    let clipsDir = directory.appendingPathComponent("voice-clips", isDirectory: true)
    try fm.createDirectory(at: clipsDir, withIntermediateDirectories: true)
    let corrupt = Data("definitely not json".utf8)
    try corrupt.write(to: clipsDir.appendingPathComponent("index.json"))
    let state = Data(
        #"{"version":2,"sidebarList":"bots","voiceClipsDirectory":"\#(clipsDir.path)"}"#.utf8
    )
    let stateURL = directory.appendingPathComponent("state.json")
    try state.write(to: stateURL)
    let alert = VoiceIndexRecoveryAlert()

    let suite = "pf-voice-index-alert-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let viewModel = AppRuntime.makeStartupViewModel(
        for: .production(
            stateURL: stateURL,
            agentDirectory: directory,
            cliPath: directory.appendingPathComponent("fake-prime-agent").path,
            userDefaults: defaults
        ),
        stateRecoveryAlert: StateRecoveryAlert(),
        voiceIndexRecoveryAlert: alert
    )

    // One index read through the view model's own store triggers the
    // recovery; the report hops to the main actor through a Task, so wait
    // for it briefly instead of asserting synchronously.
    _ = viewModel.voiceClipStore.clips(forKey: "bot-alpha")
    let digest = SHA256.hash(data: corrupt).map { String(format: "%02x", $0) }.joined()
    let backup = clipsDir.appendingPathComponent("index.json.corrupt-\(digest)")
    let deadline = ContinuousClock.now + .seconds(2)
    var reported = alert.recovery
    while reported == nil && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(15))
        reported = alert.recovery
    }
    #expect(reported == .backedUp(backup))
    #expect(fm.fileExists(atPath: backup.path))
}
