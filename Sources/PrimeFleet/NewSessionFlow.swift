import AppKit
import FleetCore
import Observation
import SwiftUI

/// Shared presentation state for the New Session sheet (issue #27): the
/// sidebar's "+" button and the Sidebar menu's "New Session" (Cmd+N) open the
/// same sheet, hosted on the main window.
@MainActor
@Observable
final class NewSessionFlow {
    var isPresented = false

    func present() {
        isPresented = true
    }

    /// Issue #49: the shared one-click New Session path — create right away
    /// in the home directory with the daemon default model, without the
    /// sheet. A create already in flight does nothing (a double trigger never
    /// creates two sessions and never pops the sheet — only a refused create
    /// opens this sheet so the error shows inline (requirements/ui/sidebar/new-session.md), and the user can retry
    /// with options). Used by the sidebar's "+", the Sidebar menu and the
    /// Cmd+N key monitor.
    func quickCreate(viewModel: FleetViewModel) {
        guard !viewModel.isCreatingSession else { return }
        Task { @MainActor in
            if await viewModel.quickCreateSession() == .failed {
                isPresented = true
            }
        }
    }
}

/// The New Session sheet (requirements/ui/sidebar/new-session.md): working directory (default: the
/// home directory, with a folder picker) and an optional `provider/model`.
/// Create sends the daemon `create` command without a sessionPath; on success
/// the sheet closes, the new session is selected and attached, and the input
/// bar is focused. Errors show inline and the sheet stays open (requirements/ui/sidebar/new-session.md).
struct NewSessionSheetView: View {
    let viewModel: FleetViewModel
    @Bindable var flow: NewSessionFlow

    @State private var cwd: String = FileManager.default.homeDirectoryForCurrentUser.path
    @State private var modelSpec: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Session")
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                Text("Working directory")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    TextField("Working directory", text: $cwd)
                        .disableAutocorrection(true)
                    Button("Choose…") {
                        chooseFolder()
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Model")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(
                    "Model (optional)",
                    text: $modelSpec,
                    prompt: Text("provider/model — daemon default when empty")
                )
                .disableAutocorrection(true)
            }

            if let error = viewModel.createSessionError {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption)
                    Text(error)
                        .font(.caption)
                        .textSelection(.enabled)
                }
                .foregroundStyle(.red)
            }

            HStack(spacing: 10) {
                if viewModel.isCreatingSession {
                    ProgressView()
                        .controlSize(.small)
                    Text("Creating…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button("Cancel") {
                    flow.isPresented = false
                }
                Button("Create") {
                    create()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canCreate)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private var canCreate: Bool {
        !viewModel.isCreatingSession
            && !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func create() {
        guard !viewModel.isCreatingSession else { return }
        let cwd = self.cwd
        let modelSpec = self.modelSpec
        Task { @MainActor in
            if await viewModel.createSession(cwd: cwd, modelSpec: modelSpec) {
                flow.isPresented = false
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: cwd)
        panel.begin { response in
            if response == .OK, let url = panel.url {
                cwd = url.path
            }
        }
    }
}
