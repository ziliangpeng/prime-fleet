import FleetCore
import Foundation
import os

@MainActor final class AppControlRuntime {
    private let server: ControlSocketServer
    private var startup: Task<Void, Never>?

    init?(viewModel: FleetViewModel, app: any ControlAppFacts, stateURL: URL, defaults: UserDefaults,
          environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard ControlSocketConfiguration.isEnabled(isDemo: viewModel.isDemoMode, defaults: defaults) else { return nil }
        guard let path = ControlSocketConfiguration.path(stateURL: stateURL, environment: environment) else {
            Logger(subsystem: "PrimeFleet", category: "AgentControl").error("Invalid agent control socket path")
            return nil
        }
        server = ControlSocketServer(path: path, reads: ControlReads(viewModel: viewModel, app: app))
    }

    func start() -> Task<Void, Never> {
        if let startup { return startup }
        let task = Task { [server] in
            do { try await server.start() }
            catch {
                Logger(subsystem: "PrimeFleet", category: "AgentControl").error("Agent control server could not start: \(String(describing: error), privacy: .private)")
            }
        }
        startup = task
        return task
    }

    func stop() { server.stop() }
}
