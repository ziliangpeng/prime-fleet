import Darwin
import FleetCore
import Foundation
import Observation
import Testing
@testable import PrimeFleet

@MainActor
@Test func corruptStateAlertAppearsOnceAcrossRepeatedReportsAndDismissal() {
    let alert = StateRecoveryAlert()
    let source = FileManager.default.temporaryDirectory.appendingPathComponent("state.json")
    let backup = source.appendingPathExtension("corrupt-fake")

    #expect(alert.recovery == nil)
    alert.report(.backedUp(backup))
    #expect(alert.recovery == .backedUp(backup))
    alert.report(.backupFailed(source))
    #expect(alert.recovery == .backedUp(backup))

    alert.dismiss()
    alert.report(.backedUp(backup))
    #expect(alert.recovery == nil)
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
    let alert = StateRecoveryAlert()

    let viewModel = AppRuntime.makeStartupViewModel(
        for: .demo(demo),
        stateRecoveryAlert: alert,
        voiceIndexRecoveryAlert: VoiceIndexRecoveryAlert()
    )

    #expect(viewModel.visibleList == .bots)
    let recovery = try #require(await startupRecovery(in: alert))
    guard case .backedUp(let backup) = recovery else {
        Issue.record("Expected a recovery copy, got \(recovery)")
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
    let alert = StateRecoveryAlert()

    let viewModel = try makeProductionViewModel(in: directory, stateURL: source, alert: alert)

    #expect(viewModel.visibleList == .bots)
    #expect(await startupRecovery(in: alert) == .backupFailed(source))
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
    let alert = StateRecoveryAlert()

    let viewModel = try makeProductionViewModel(in: directory, stateURL: source, alert: alert)

    #expect(viewModel.visibleList == .sessions)
    #expect(await startupRecovery(in: alert) == nil)
    #expect(try Data(contentsOf: source) == original)
}

private func makeStartupStateDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("pf-state-alert-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

@MainActor
private func makeProductionViewModel(in directory: URL, stateURL: URL, alert: StateRecoveryAlert) throws -> FleetViewModel {
    let suite = "pf-state-alert-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    return AppRuntime.makeStartupViewModel(
        for: .production(
            stateURL: stateURL,
            agentDirectory: directory,
            cliPath: directory.appendingPathComponent("fake-prime-agent").path,
            userDefaults: defaults
        ),
        stateRecoveryAlert: alert,
        voiceIndexRecoveryAlert: VoiceIndexRecoveryAlert()
    )
}

@MainActor
private func startupRecovery(in alert: StateRecoveryAlert) async -> StateStore.CorruptStateRecovery? {
    let changes = AsyncStream<Void>.makeStream()
    defer { changes.continuation.finish() }
    if let recovery = withObservationTracking({ alert.recovery }, onChange: {
        changes.continuation.yield(())
    }) {
        return recovery
    }
    let deadline = ContinuousClock.now + .seconds(2)
    let timeout = Task {
        try await Task.sleep(until: deadline, clock: .continuous)
        changes.continuation.finish()
    }
    defer { timeout.cancel() }
    var events = changes.stream.makeAsyncIterator()
    _ = await events.next()
    return alert.recovery
}
