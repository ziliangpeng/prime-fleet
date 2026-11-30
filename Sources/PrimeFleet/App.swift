import AppKit
import FleetCore
import SwiftUI

/// Owns the app-wide `FleetViewModel`, optional `--fixtures` demo server, and
/// foreground/background notification hooks.
@MainActor
final class AppRuntime {
    let viewModel: FleetViewModel
    private let demoEnvironment: DemoEnvironment?
    private var observers: [NSObjectProtocol] = []

    init() {
        let args = ProcessInfo.processInfo.arguments
        let env = ProcessInfo.processInfo.environment
        let useDemo = args.contains("--fixtures")
            || args.contains("--demo")
            || env["PRIME_FLEET_DEMO"] == "1"

        if useDemo {
            do {
                let demo = try DemoEnvironment(
                    resetFleetFile: args.contains("--reset-demo")
                )
                self.demoEnvironment = demo
                self.viewModel = demo.makeViewModel()
            } catch {
                self.demoEnvironment = nil
                self.viewModel = FleetViewModel.makeProduction(isDemoMode: true)
            }
        } else {
            self.demoEnvironment = nil
            self.viewModel = FleetViewModel.makeProduction(isDemoMode: false)
        }

        let center = NotificationCenter.default
        let vm = self.viewModel
        let demo = self.demoEnvironment
        observers.append(
            center.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in vm.setAppActive(true) }
            }
        )
        observers.append(
            center.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in vm.setAppActive(false) }
            }
        )
        observers.append(
            center.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    vm.stop()
                    demo?.stop()
                }
            }
        )
    }

    func start() {
        viewModel.setAppActive(NSApp?.isActive ?? true)
        viewModel.start()
    }
}

@main
struct PrimeFleetApp: App {
    @State private var runtime = AppRuntime()

    var body: some Scene {
        WindowGroup("Prime Fleet") {
            MainWindowView(viewModel: runtime.viewModel)
                .onAppear {
                    runtime.start()
                }
        }
        .defaultSize(width: 1020, height: 680)
    }
}
