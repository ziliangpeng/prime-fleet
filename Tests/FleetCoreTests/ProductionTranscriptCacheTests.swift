import Foundation
import Testing
@testable import FleetCore

@Suite @MainActor struct ProductionTranscriptCacheTests {
    @Test(arguments: [true, false])
    func productionFactoryShowsSavedCopyOnlyWhenEnabled(_ enabled: Bool) async throws {
        let name = "primefleet-cache-test-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        if !enabled { defaults.set(false, forKey: "transcriptCacheEnabled") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let state = directory.appendingPathComponent("state.json")
        let demo = try DemoEnvironment(agentDirectory: directory, stateURL: state, resetFleetFile: true,
                                       enablePeriodicDemoEvents: false)
        defer {
            demo.stop()
            try? FileManager.default.removeItem(at: directory)
        }
        let vm = FleetViewModel.makeProduction(agentDirectory: directory, stateStore: StateStore(url: state),
                                                cliPath: demo.cliPath, socketPath: demo.server.socketPath,
                                                userDefaults: defaults)
        defer { vm.stop() }
        await vm.refreshNow()
        vm.select("bot-alpha")
        await vm.attachTask?.value
        #expect(vm.transcriptSource == .live)
        #expect(!vm.conversation.items.isEmpty)
        vm.select("bot-beta")
        await vm.attachTask?.value
        vm.select("bot-alpha")
        #expect(vm.connectionState == .attaching)
        #expect(vm.transcriptSource == (enabled ? .saved : .none))
        #expect(vm.conversation.items.isEmpty == !enabled)
        await vm.attachTask?.value
        #expect(vm.transcriptSource == .live)
        #expect(demo.server.recordedSends().isEmpty)
    }
}
