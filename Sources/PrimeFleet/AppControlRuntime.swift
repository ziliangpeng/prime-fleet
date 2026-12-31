import FleetCore
import Foundation
import os

@MainActor final class AppControlRuntime {
    private let server: ControlSocketServer
    private var started = false

    init?(viewModel: FleetViewModel, app: any ControlAppFacts, stateURL: URL, defaults: UserDefaults,
          environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard ControlSocketConfiguration.isEnabled(isDemo: viewModel.isDemoMode, defaults: defaults) else { return nil }
        let path = ControlSocketConfiguration.path(stateURL: stateURL, environment: environment)
        server = ControlSocketServer(path: path, reads: ControlReads(viewModel: viewModel, app: app))
    }

    func start() {
        guard !started else { return }
        started = true
        Task {
            do { try await server.start() }
            catch {
                Logger(subsystem: "PrimeFleet", category: "AgentControl").error("Agent control server could not start: \(String(describing: error), privacy: .private)")
            }
        }
    }

    func stop() { server.stop() }
}
