import AppKit
import FleetCore
import SwiftUI

/// Owns the app-wide `FleetViewModel`, optional `--fixtures` demo server, and
/// foreground/background notification hooks.
@MainActor
final class AppRuntime {
    let viewModel: FleetViewModel?
    let newSessionFlow = NewSessionFlow()
    let startupError: String?
    private let demoEnvironment: DemoEnvironment?
    private var observers: [NSObjectProtocol] = []
    private var listToggleMonitor: ListToggleKeyMonitor?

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
        // Ctrl+Tab toggles the sidebar list (issue #24); installed here so it
        // works no matter which view has focus, the composer included.
        self.listToggleMonitor = ListToggleKeyMonitor {
            vm.toggleVisibleList()
        }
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
                    self.listToggleMonitor?.stop()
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
                MainWindowView(viewModel: viewModel, newSessionFlow: runtime.newSessionFlow)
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
            SidebarCommands(
                viewModel: runtime.viewModel,
                newSessionFlow: runtime.newSessionFlow
            )
        }
    }
}

private struct SidebarCommands: Commands {
    let viewModel: FleetViewModel?
    let newSessionFlow: NewSessionFlow

    var body: some Commands {
        CommandMenu("Sidebar") {
            SidebarMenuItems(viewModel: viewModel, newSessionFlow: newSessionFlow)
        }
    }
}

private struct SidebarMenuItems: View {
    private static let sidebarSlots: [(position: Int, key: KeyEquivalent)] = [
        (1, "1"), (2, "2"), (3, "3"),
        (4, "4"), (5, "5"), (6, "6"),
        (7, "7"), (8, "8"), (9, "9"),
    ]

    let viewModel: FleetViewModel?
    let newSessionFlow: NewSessionFlow

    private var rowNoun: String {
        (viewModel?.visibleList ?? .bots).rowNoun
    }

    var body: some View {
        // Issue #26: explicit list selectors next to the Ctrl+Tab toggle. Setting
        // the already-visible list is a no-op in `setVisibleList`.
        Button("Show Bots") {
            viewModel?.setVisibleList(.bots)
        }
        .keyboardShortcut("[", modifiers: [.command, .shift])

        Button("Show Sessions") {
            viewModel?.setVisibleList(.sessions)
        }
        .keyboardShortcut("]", modifiers: [.command, .shift])

        Divider()

        // Issue #27: new root session via the daemon; the sheet closes over
        // whatever list is visible and switches to Sessions on success.
        Button("New Session") {
            newSessionFlow.present()
        }
        .keyboardShortcut("n", modifiers: .command)

        Divider()

        Button(viewModel?.isSelectedEntryPinned == true ? "Unpin" : "Pin") {
            viewModel?.togglePinSelected()
        }
        .keyboardShortcut("x", modifiers: [.command, .shift])
        .disabled(viewModel?.selectedEntry == nil)

        Divider()

        ForEach(Self.sidebarSlots, id: \.position) { slot in
            Button("Go to \(rowNoun) \(slot.position)") {
                viewModel?.select(atSidebarIndex: slot.position - 1)
            }
            .keyboardShortcut(slot.key, modifiers: .command)
            .disabled(viewModel?.entry(atSidebarIndex: slot.position - 1) == nil)
        }
    }
}
