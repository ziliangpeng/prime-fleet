import AppKit
import FleetCore
import SwiftUI

/// Owns the app-wide `FleetViewModel`, optional `--fixtures` demo server, and
/// foreground/background notification hooks.
@MainActor
final class AppRuntime {
    let viewModel: FleetViewModel?
    let startupError: String?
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
                self.startupError = nil
            } catch {
                // Never fall back to the real daemon when demo mode fails to start.
                self.demoEnvironment = nil
                self.viewModel = nil
                self.startupError = "Demo mode failed to start: \(error)"
            }
        } else {
            self.demoEnvironment = nil
            self.viewModel = FleetViewModel.makeProduction(isDemoMode: false)
            self.startupError = nil
        }

        guard let vm = self.viewModel else { return }
        let center = NotificationCenter.default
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
        guard let viewModel else { return }
        viewModel.setAppActive(NSApp?.isActive ?? true)
        viewModel.start()
    }
}

@main
struct PrimeFleetApp: App {
    @State private var runtime = AppRuntime()

    var body: some Scene {
        WindowGroup("Prime Fleet") {
            if let viewModel = runtime.viewModel {
                MainWindowView(viewModel: viewModel)
                    .onAppear {
                        runtime.start()
                    }
            } else {
                ContentUnavailableView(
                    "Unable to start Prime Fleet",
                    systemImage: "exclamationmark.triangle",
                    description: Text(runtime.startupError ?? "Unknown startup error.")
                )
                .frame(minWidth: 520, minHeight: 320)
            }
        }
        .defaultSize(width: 1020, height: 680)
        .commands {
            BotCommands(viewModel: runtime.viewModel)
        }
    }
}

private struct BotCommands: Commands {
    let viewModel: FleetViewModel?

    var body: some Commands {
        CommandMenu("Bot") {
            BotMenuItems(viewModel: viewModel)
        }
    }
}

private struct BotMenuItems: View {
    private static let sidebarSlots: [(position: Int, key: KeyEquivalent)] = [
        (1, "1"), (2, "2"), (3, "3"),
        (4, "4"), (5, "5"), (6, "6"),
        (7, "7"), (8, "8"), (9, "9"),
    ]

    let viewModel: FleetViewModel?

    var body: some View {
        Button(viewModel?.isSelectedBotPinned == true ? "Unpin" : "Pin") {
            viewModel?.togglePinSelectedBot()
        }
        .keyboardShortcut("x", modifiers: [.command, .shift])
        .disabled(viewModel?.selectedBot == nil)

        Divider()

        ForEach(Self.sidebarSlots, id: \.position) { slot in
            Button("Go to Bot \(slot.position)") {
                viewModel?.selectBot(atSidebarIndex: slot.position - 1)
            }
            .keyboardShortcut(slot.key, modifiers: .command)
            .disabled(viewModel?.bot(atSidebarIndex: slot.position - 1) == nil)
        }
    }
}
