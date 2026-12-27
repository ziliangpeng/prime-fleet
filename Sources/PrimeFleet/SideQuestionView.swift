import FleetCore
import SwiftUI

func isSideQuestionCommand(_ draft: String) -> Bool {
    draft.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "/btw"
        || SideQuestionInput.extractCommand(from: draft) != nil
}

enum SideQuestionPalette {
    private static let lightHex = "#0D9488"
    private static let darkHex = "#2DD4BF"

    static let accent = AdaptiveColor.hexColor(light: lightHex, dark: darkHex)
    static let wash = translucent(light: 0.10, dark: 0.14)
    static let border = translucent(light: 0.35, dark: 0.45)
    static let ink = AdaptiveColor.hexColor(light: "#0B7067", dark: "#2DD4BF")
    static let onAccent = AdaptiveColor.hexColor(light: "#FFFFFF", dark: "#0B2A27")

    private static func translucent(light: CGFloat, dark: CGFloat) -> Color {
        AdaptiveColor.color(
            light: (AdaptiveColor.nsColor(hex: lightHex) ?? .black).withAlphaComponent(light),
            dark: (AdaptiveColor.nsColor(hex: darkHex) ?? .black).withAlphaComponent(dark)
        )
    }
}

struct SideQuestionToggle: View {
    let viewModel: FleetViewModel

    var body: some View {
        Button {
            viewModel.toggleSideQuestionMode()
        } label: {
            Text("/btw ⌘B")
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(viewModel.isSideQuestionModeActive ? SideQuestionPalette.ink : .secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    viewModel.isSideQuestionModeActive ? SideQuestionPalette.wash : .clear,
                    in: RoundedRectangle(cornerRadius: 4)
                )
                .fixedSize()
        }
        .buttonStyle(.plain)
        .help("Side question (⌘B)")
        .accessibilityLabel(viewModel.isSideQuestionModeActive ? "Exit side-question mode" : "Enter side-question mode")
    }
}

struct SideQuestionComposerContext: View {
    let viewModel: FleetViewModel

    var body: some View {
        if case .recording = viewModel.voiceInputState {
            Text(
                viewModel.isRecordingSideQuestion
                    ? "Recording → BTW"
                    : (viewModel.isMultiClipVoiceMode ? "Recording → Multi-clip (unsent)" : "Recording → Main")
            )
                .font(.caption)
                .foregroundStyle(viewModel.isRecordingSideQuestion ? SideQuestionPalette.ink : .secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(viewModel.isRecordingSideQuestion ? SideQuestionPalette.wash : .clear, in: Capsule())
        }
        if viewModel.isInlineSideQuestionComposerActive {
            HStack(spacing: 8) {
                SideQuestionBadge()
                Text("Esc to exit")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if viewModel.inspectorPlacement == .trailing {
                    Button {
                        viewModel.setSideQuestionLayoutMode(.panel)
                    } label: {
                        Image(systemName: "arrow.up.right")
                    }
                    .buttonStyle(.plain)
                    .help("Move side questions to panel")
                    .accessibilityLabel("Move side questions to panel")
                }
            }
            .font(.caption)
            .padding(.vertical, 4)
        }
    }
}

private struct SideQuestionBadge: View {
    var body: some View {
        Text("BTW")
            .font(.system(.caption2, design: .monospaced, weight: .semibold))
            .foregroundStyle(SideQuestionPalette.ink)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(SideQuestionPalette.wash, in: RoundedRectangle(cornerRadius: 4))
    }
}

struct SideQuestionInlineCard: View {
    let viewModel: FleetViewModel

    var body: some View {
        let thread = viewModel.sideQuestions
        if viewModel.isInlineSideQuestionComposerActive && thread.isInlineCardVisible && !thread.turns.isEmpty {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    SideQuestionBadge()
                    Text("Not saved to main context")
                        .foregroundStyle(.secondary)
                        .font(.caption2)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    SideQuestionActions(viewModel: viewModel)
                    if viewModel.inspectorPlacement == .trailing {
                        Button("Promote to panel →") {
                            viewModel.setSideQuestionLayoutMode(.panel)
                        }
                        .fixedSize()
                    }
                    Button {
                        viewModel.dismissSideQuestionInlineCard()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .help("Dismiss side-question card")
                    .accessibilityLabel("Dismiss side-question card")
                }
                .font(.caption)
                .buttonStyle(.plain)
                .padding(8)
                Divider()
                ViewThatFits(in: .vertical) {
                    SideQuestionTurns(turns: thread.turns, stopError: thread.stopRequestError)
                    ScrollView {
                        SideQuestionTurns(turns: thread.turns, stopError: thread.stopRequestError)
                    }
                    .defaultScrollAnchor(.bottom)
                }
                .frame(maxHeight: 168)
            }
            .frame(maxHeight: 245)
            .background(QuietInstrumentPalette.card, in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(SideQuestionPalette.border, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .padding(.bottom, 3)
        }
    }
}

struct SideQuestionInspector<Subagents: View>: View {
    let viewModel: FleetViewModel
    let placement: InspectorPlacement
    @ViewBuilder let subagents: () -> Subagents

    private var showsTabs: Bool {
        viewModel.showsInspectorTabs(for: placement)
    }

    var body: some View {
        VStack(spacing: 0) {
            if showsTabs {
                HStack(spacing: 12) {
                    tab("Subagents", selected: viewModel.rightInspectorTab == .subagents) {
                        viewModel.exitSideQuestionMode()
                        viewModel.rightInspectorTab = .subagents
                    }
                    tab("BTW", selected: viewModel.rightInspectorTab == .btw) {
                        if !viewModel.isSideQuestionModeActive {
                            viewModel.toggleSideQuestionMode()
                        }
                        viewModel.rightInspectorTab = .btw
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                Divider()
            }
            if showsTabs && viewModel.rightInspectorTab == .btw {
                SideQuestionPanel(viewModel: viewModel)
            } else {
                subagents()
            }
        }
        .background(QuietInstrumentPalette.inspectorGround)
    }

    private func tab(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(label)
                if label == "BTW" && !viewModel.sideQuestions.turns.isEmpty {
                    Circle()
                        .fill(viewModel.isSideQuestionModeActive ? SideQuestionPalette.accent : Color.secondary)
                        .frame(width: 4, height: 4)
                        .accessibilityHidden(true)
                }
            }
            .font(.caption.weight(selected ? .semibold : .regular))
            .foregroundStyle(selected && label == "BTW" && viewModel.isSideQuestionModeActive
                             ? SideQuestionPalette.ink : (selected ? Color.primary : Color.secondary))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

private struct SideQuestionPanel: View {
    let viewModel: FleetViewModel
    @FocusState private var isDraftFocused: Bool

    private var canSend: Bool {
        !viewModel.sideQuestions.isRunning
            && !viewModel.sideQuestions.panelDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                SideQuestionActions(viewModel: viewModel)
                Spacer(minLength: 2)
                Button("↙ Move inline") {
                    viewModel.setSideQuestionLayoutMode(.inline)
                }
            }
            .font(.caption)
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Text("Side questions · not saved to main context")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
            Divider()
            ScrollView {
                SideQuestionTurns(turns: viewModel.sideQuestions.turns, stopError: viewModel.sideQuestions.stopRequestError)
            }
            .defaultScrollAnchor(.bottom)
            .frame(maxHeight: .infinity)
            Divider()
            HStack(spacing: 6) {
                TextField("Ask a side question…", text: Binding<String>(
                    get: { viewModel.sideQuestions.panelDraft },
                    set: { viewModel.setSideQuestionPanelDraft($0) }
                ))
                .textFieldStyle(.plain)
                .focused($isDraftFocused)
                .padding(6)
                .background(SideQuestionPalette.wash, in: RoundedRectangle(cornerRadius: 5))
                .overlay {
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(SideQuestionPalette.border, lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .onSubmit(submit)
                Button(action: submit) {
                    Image(systemName: "arrow.up")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(SideQuestionPalette.onAccent)
                        .padding(6)
                        .background(SideQuestionPalette.accent, in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .opacity(canSend ? 1 : 0.42)
                .disabled(!canSend)
                .accessibilityLabel("Ask side question")
            }
            .padding(8)
        }
        .onAppear {
            if case .idle = viewModel.voiceInputState {
                isDraftFocused = true
            }
        }
    }

    private func submit() {
        guard canSend else { return }
        Task { await viewModel.submitSideQuestionPanelDraft() }
    }
}

private struct SideQuestionActions: View {
    let viewModel: FleetViewModel

    var body: some View {
        if viewModel.sideQuestions.isRunning {
            Button("Stop") { Task { await viewModel.abortSideQuestion() } }
                .fixedSize()
                .help("Stop the running side question")
        }
        Button("Clear") { Task { await viewModel.clearSideQuestions() } }
            .fixedSize()
            .disabled(viewModel.sideQuestions.turns.isEmpty)
            .help("Clear this session's side questions")
    }
}

private struct SideQuestionTurns: View {
    let turns: [SideQuestionTurn]
    let stopError: String?
    @Environment(\.transcriptWorkingDirectory) private var workingDirectory

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if turns.isEmpty {
                Text("Ask a quick question about this session.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(turns) { turn in
                VStack(alignment: .leading, spacing: 5) {
                    Text(turn.question)
                        .font(.callout.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    if !turn.answer.isEmpty {
                        let linkable = [.complete, .cancelled, .error].contains(turn.status)
                        let parsed: (blocks: [MarkdownBlock], botLinkGuards: MarkdownLinkGuards?) = linkable
                            ? MarkdownParser.parseForBotLinks(turn.answer) : (turn.blocks, nil)
                        AssistantMarkdownView(
                            blocks: parsed.blocks,
                            messageID: turn.id,
                            linkable: linkable,
                            sourceGuards: parsed.botLinkGuards,
                            baseDirectory: workingDirectory
                        )
                        .tint(SideQuestionPalette.ink)
                        .padding(.leading, 8)
                        .overlay(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 1)
                                .fill(SideQuestionPalette.accent)
                                .frame(width: 2)
                        }
                    }
                    if turn.status == .running && turn.answer.isEmpty {
                        Text("Thinking…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if turn.status == .cancelled {
                        Text("Stopped")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if turn.status == .error {
                        Text(turn.errorMessage ?? "Side question failed.")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            if turns.last?.status == .running, let stopError {
                Text("Stop failed: \(stopError). The side question is still running.")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
    }
}
