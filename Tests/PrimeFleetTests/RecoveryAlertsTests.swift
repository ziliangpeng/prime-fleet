import AppKit
import CryptoKit
import Darwin
import FleetCore
import Foundation
import Observation
import SwiftUI
import Testing
@testable import PrimeFleet

// Tests for the single recovery alert queue. State corruption is admitted
// once per run; voice-index reports are deduplicated by value, because the
// clip store reports the same backup on every load while a corrupt
// `index.json` sits in place. Notices queue in report order and present one
// at a time, and the gate stays blocked until every notice is dismissed.
// No real application support is ever touched.

@MainActor
@Test func bothRecoveriesQueueInReportOrderAndPromoteOneAtATime() {
    let alerts = RecoveryAlerts()
    let stateRecovery: StateStore.CorruptStateRecovery = .backedUp(
        FileManager.default.temporaryDirectory.appendingPathComponent("state.json.corrupt-fake")
    )
    let voiceRecovery: VoiceClipStore.CorruptIndexRecovery = .backedUp(
        FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-clips", isDirectory: true)
            .appendingPathComponent("index.json.corrupt-fake")
    )

    #expect(!alerts.isBlocking)
    alerts.report(stateRecovery)
    alerts.report(voiceRecovery)
    #expect(alerts.isBlocking)
    #expect(alerts.next == .state(stateRecovery))

    alerts.presentNext(hasAttachedSheet: false)
    #expect(alerts.current == .state(stateRecovery))
    // The showing notice stays at the head of the queue until dismissed.
    #expect(alerts.next == .state(stateRecovery))
    alerts.dismiss(alerts.current)
    #expect(alerts.current == nil)
    #expect(alerts.next == .voiceIndex(voiceRecovery))

    alerts.presentNext(hasAttachedSheet: false)
    #expect(alerts.current == .voiceIndex(voiceRecovery))
    alerts.dismiss(alerts.current)
    #expect(!alerts.isBlocking)
    #expect(alerts.next == nil)
}

@MainActor
@Test func voiceReportedFirstPresentsBeforeTheStateNotice() {
    let alerts = RecoveryAlerts()
    let voiceRecovery: VoiceClipStore.CorruptIndexRecovery = .backedUp(
        FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-clips", isDirectory: true)
            .appendingPathComponent("index.json.corrupt-fake")
    )
    let stateRecovery: StateStore.CorruptStateRecovery = .backupFailed(
        FileManager.default.temporaryDirectory.appendingPathComponent("state.json")
    )

    alerts.report(voiceRecovery)
    alerts.report(stateRecovery)
    #expect(alerts.next == .voiceIndex(voiceRecovery))

    alerts.presentNext(hasAttachedSheet: false)
    #expect(alerts.current == .voiceIndex(voiceRecovery))
    alerts.dismiss(alerts.current)
    alerts.presentNext(hasAttachedSheet: false)
    #expect(alerts.current == .state(stateRecovery))
    #expect(alerts.isBlocking)
    alerts.dismiss(alerts.current)
    #expect(!alerts.isBlocking)
}

@MainActor
@Test func dismissedNoticesNeverReenterTheQueue() {
    let alerts = RecoveryAlerts()
    let clips = FileManager.default.temporaryDirectory
        .appendingPathComponent("voice-clips", isDirectory: true)
    let voiceBackup: VoiceClipStore.CorruptIndexRecovery = .backedUp(
        clips.appendingPathComponent("index.json.corrupt-fake")
    )
    let otherVoiceBackup: VoiceClipStore.CorruptIndexRecovery = .backedUp(
        clips.appendingPathComponent("index.json.corrupt-other")
    )
    let stateRecovery: StateStore.CorruptStateRecovery = .backedUp(
        FileManager.default.temporaryDirectory.appendingPathComponent("state.json.corrupt-fake")
    )

    alerts.report(stateRecovery)
    alerts.presentNext(hasAttachedSheet: false)
    alerts.dismiss(alerts.current)
    // The state notice is once per run: the same value after dismissal
    // stays out, and so does a distinct outcome.
    alerts.report(stateRecovery)
    alerts.report(StateStore.CorruptStateRecovery.backupFailed(
        FileManager.default.temporaryDirectory.appendingPathComponent("state.json.other")
    ))
    #expect(alerts.next == nil)
    #expect(!alerts.isBlocking)

    alerts.report(voiceBackup)
    alerts.presentNext(hasAttachedSheet: false)
    alerts.dismiss(alerts.current)
    // A seen voice value never returns...
    alerts.report(voiceBackup)
    #expect(alerts.next == nil)
    #expect(!alerts.isBlocking)
    // ...while a genuinely new outcome still presents.
    alerts.report(otherVoiceBackup)
    #expect(alerts.next == .voiceIndex(otherVoiceBackup))
    #expect(alerts.isBlocking)
}

@MainActor
@Test func distinctVoiceOutcomesBothPresentInReportOrder() {
    let alerts = RecoveryAlerts()
    let clips = FileManager.default.temporaryDirectory
        .appendingPathComponent("voice-clips", isDirectory: true)
    let backup: VoiceClipStore.CorruptIndexRecovery = .backedUp(
        clips.appendingPathComponent("index.json.corrupt-fake")
    )
    let failure: VoiceClipStore.CorruptIndexRecovery = .backupFailed(
        clips.appendingPathComponent("index.json")
    )

    // Repeated reports of the same value keep the single queue entry.
    alerts.report(backup)
    alerts.report(backup)
    #expect(alerts.isBlocking)

    // A distinct outcome queues even while the first is showing.
    alerts.presentNext(hasAttachedSheet: false)
    alerts.report(failure)
    #expect(alerts.current == .voiceIndex(backup))
    alerts.dismiss(alerts.current)
    alerts.presentNext(hasAttachedSheet: false)
    #expect(alerts.current == .voiceIndex(failure))
    #expect(alerts.isBlocking)
    alerts.dismiss(alerts.current)
    #expect(!alerts.isBlocking)
}

@MainActor
@Test func staleDismissalsLeaveTheCurrentNoticeInPlace() {
    let alerts = RecoveryAlerts()
    let clips = FileManager.default.temporaryDirectory
        .appendingPathComponent("voice-clips", isDirectory: true)
    let first: VoiceClipStore.CorruptIndexRecovery = .backedUp(
        clips.appendingPathComponent("index.json.corrupt-fake")
    )
    let second: VoiceClipStore.CorruptIndexRecovery = .backupFailed(
        clips.appendingPathComponent("index.json")
    )

    alerts.report(first)
    alerts.report(second)
    alerts.presentNext(hasAttachedSheet: false)
    alerts.dismiss(alerts.current)
    alerts.presentNext(hasAttachedSheet: false)
    #expect(alerts.current == .voiceIndex(second))

    // SwiftUI can send extra set(false) calls capturing a stale or nil
    // notice; neither may dismiss the current one.
    alerts.dismiss(.voiceIndex(first))
    #expect(alerts.current == .voiceIndex(second))
    #expect(alerts.isBlocking)
    alerts.dismiss(nil)
    #expect(alerts.current == .voiceIndex(second))
    #expect(alerts.isBlocking)

    alerts.dismiss(alerts.current)
    #expect(!alerts.isBlocking)
}

@MainActor
@Test func anAttachedSheetDefersPromotion() {
    let alerts = RecoveryAlerts()
    let voiceRecovery: VoiceClipStore.CorruptIndexRecovery = .backedUp(
        FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-clips", isDirectory: true)
            .appendingPathComponent("index.json.corrupt-fake")
    )

    alerts.report(voiceRecovery)
    alerts.presentNext(hasAttachedSheet: true)
    #expect(alerts.current == nil)
    #expect(alerts.isBlocking)

    alerts.presentNext(hasAttachedSheet: false)
    #expect(alerts.current == .voiceIndex(voiceRecovery))
}

@MainActor
@Test func reportsBetweenDismissalAndPromotionKeepFifoOrder() {
    let alerts = RecoveryAlerts()
    let clips = FileManager.default.temporaryDirectory
        .appendingPathComponent("voice-clips", isDirectory: true)
    let first: VoiceClipStore.CorruptIndexRecovery = .backedUp(
        clips.appendingPathComponent("index.json.corrupt-fake")
    )
    let second: VoiceClipStore.CorruptIndexRecovery = .backupFailed(
        clips.appendingPathComponent("index.json")
    )
    let third: VoiceClipStore.CorruptIndexRecovery = .backedUp(
        clips.appendingPathComponent("index.json.corrupt-other")
    )

    alerts.report(first)
    alerts.report(second)
    alerts.presentNext(hasAttachedSheet: false)
    alerts.dismiss(alerts.current)
    // A report landing in the gap between dismissal and promotion keeps
    // its place behind the already queued notice.
    alerts.report(third)
    alerts.presentNext(hasAttachedSheet: false)
    #expect(alerts.current == .voiceIndex(second))
    // Repeated promotion attempts while a notice shows never skip ahead.
    alerts.presentNext(hasAttachedSheet: false)
    #expect(alerts.current == .voiceIndex(second))
    alerts.dismiss(alerts.current)
    alerts.presentNext(hasAttachedSheet: false)
    #expect(alerts.current == .voiceIndex(third))
    alerts.dismiss(alerts.current)
    #expect(!alerts.isBlocking)
}

@MainActor
@Test func corruptStateNoticeIsAdmittedOncePerRun() {
    let alerts = RecoveryAlerts()
    let source = FileManager.default.temporaryDirectory.appendingPathComponent("state.json")
    let backup = source.appendingPathExtension("corrupt-fake")

    #expect(alerts.next == nil)
    let first: StateStore.CorruptStateRecovery = .backedUp(backup)
    alerts.report(first)
    let second: StateStore.CorruptStateRecovery = .backupFailed(source)
    alerts.report(second)
    #expect(alerts.next == .state(first))
    alerts.presentNext(hasAttachedSheet: false)
    #expect(alerts.current == .state(first))

    alerts.dismiss(alerts.current)
    alerts.report(first)
    #expect(alerts.next == nil)
    #expect(!alerts.isBlocking)
}

@MainActor
@Test func demoStartupReportsBackedUpState() async throws {
    let directory = try makeStartupStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("state.json")
    let original = Data(#"{"version":0,"sidebarList":"sessions"}"#.utf8)
    try original.write(to: source)
    let demo = try DemoEnvironment(
        agentDirectory: directory,
        stateURL: source,
        enablePeriodicDemoEvents: false,
        includeRebirthFixture: true
    )
    defer { demo.stop() }
    let alerts = RecoveryAlerts()

    let viewModel = AppRuntime.makeStartupViewModel(for: .demo(demo), recoveryAlerts: alerts)

    #expect(viewModel.visibleList == .bots)
    let notice = try #require(await startupNotice(in: alerts))
    guard case .state(.backedUp(let backup)) = notice else {
        Issue.record("Expected a recovery copy, got \(notice)")
        return
    }
    #expect(backup != source)
    #expect(backup.deletingLastPathComponent() == directory)
    #expect(try Data(contentsOf: backup) == original)
    #expect(try Data(contentsOf: source) == original)
}

@MainActor
@Test(.enabled(if: geteuid() != 0))
func productionStartupReportsUnreadableState() async throws {
    let fm = FileManager.default
    let directory = try makeStartupStateDirectory()
    defer { try? fm.removeItem(at: directory) }
    let source = directory.appendingPathComponent("state.json")
    let original = Data(#"{"version":2,"sidebarList":"sessions"}"#.utf8)
    try original.write(to: source)
    try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: source.path)
    let alerts = RecoveryAlerts()

    let viewModel = try makeProductionViewModel(in: directory, stateURL: source, alerts: alerts)

    #expect(viewModel.visibleList == .bots)
    #expect(await startupNotice(in: alerts) == .state(.backupFailed(source)))
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source.path)
    #expect(try Data(contentsOf: source) == original)
}

@MainActor
@Test func productionStartupDoesNotReportValidState() async throws {
    let directory = try makeStartupStateDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("state.json")
    let original = Data(#"{"version":2,"sidebarList":"sessions"}"#.utf8)
    try original.write(to: source)
    let alerts = RecoveryAlerts()

    let viewModel = try makeProductionViewModel(in: directory, stateURL: source, alerts: alerts)

    #expect(viewModel.visibleList == .sessions)
    #expect(await startupNotice(in: alerts) == nil)
    #expect(try Data(contentsOf: source) == original)
}

@MainActor
@Test func productionStartupWiringReportsACorruptClipIndex() async throws {
    // The shell wiring is load-bearing: the production startup path must
    // pass the queue's reporting closure into the view model's internally
    // built clip store. Reading the store's index once (here, through the
    // view model's own store) recovers the corrupt file and reports the
    // backup — dropping the passthrough anywhere between
    // makeStartupViewModel, makeProduction, and the store init fails this.
    let fm = FileManager.default
    let directory = fm.temporaryDirectory
        .appendingPathComponent("pf-recovery-alerts-\(UUID())", isDirectory: true)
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
    let alerts = RecoveryAlerts()

    let viewModel = try makeProductionViewModel(in: directory, stateURL: stateURL, alerts: alerts)

    // One index read through the view model's own store triggers the
    // recovery; the report hops to the main actor through a Task, so wait
    // for it briefly instead of asserting synchronously.
    _ = viewModel.voiceClipStore.clips(forKey: "bot-alpha")
    let digest = SHA256.hash(data: corrupt).map { String(format: "%02x", $0) }.joined()
    let backup = clipsDir.appendingPathComponent("index.json.corrupt-\(digest)")
    let deadline = ContinuousClock.now + .seconds(2)
    var notice = alerts.next
    while notice == nil && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(15))
        notice = alerts.next
    }
    #expect(notice == .voiceIndex(.backedUp(backup)))
    #expect(fm.fileExists(atPath: backup.path))
}

private func makeStartupStateDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("pf-recovery-alerts-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

@MainActor
private func makeProductionViewModel(in directory: URL, stateURL: URL, alerts: RecoveryAlerts) throws -> FleetViewModel {
    let suite = "pf-recovery-alerts-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    return AppRuntime.makeStartupViewModel(
        for: .production(
            stateURL: stateURL,
            agentDirectory: directory,
            cliPath: directory.appendingPathComponent("fake-prime-agent").path,
            userDefaults: defaults
        ),
        recoveryAlerts: alerts
    )
}

@MainActor
private func startupNotice(in alerts: RecoveryAlerts) async -> RecoveryNotice? {
    let changes = AsyncStream<Void>.makeStream()
    defer { changes.continuation.finish() }
    if let notice = withObservationTracking({ alerts.next }, onChange: {
        changes.continuation.yield(())
    }) {
        return notice
    }
    let deadline = ContinuousClock.now + .seconds(2)
    let timeout = Task {
        try await Task.sleep(until: deadline, clock: .continuous)
        changes.continuation.finish()
    }
    defer { timeout.cancel() }
    var events = changes.stream.makeAsyncIterator()
    _ = await events.next()
    return alerts.next
}
