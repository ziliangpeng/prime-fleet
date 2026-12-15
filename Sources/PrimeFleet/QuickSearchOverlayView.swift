import AppKit
import FleetCore
import Observation
import SwiftUI

/// Menu-to-window bridge for opening the cross-tab quick-search overlay
/// (`Sidebar > Find Bot or Session...`, `requirements/ui/sidebar/quick-search.md`).
@MainActor
@Observable
final class QuickSearchFlow {
    private(set) var openRequestCount = 0
    /// Live presentation flag mirrored by `MainWindowView` so app-lifetime key
    /// monitors (`AppRuntime`) do not steal focus or mutate state behind the
    /// open overlay.
    var isPresented = false

    func requestOpen() {
        openRequestCount += 1
    }
}

/// Compact floating overlay for searching and jumping to any active bot or
/// root session across `B`, `S`, `L`, and `C` (`requirements/ui/sidebar/quick-search.md`).
struct QuickSearchOverlayView: View {
    let viewModel: FleetViewModel
    @Binding var state: QuickSearchState
    let onSelect: (SidebarEntry, SidebarListKind) -> Void
    let onDismiss: () -> Void

    @State private var focusRequestID: UInt64 = 1
    @State private var highlightedEntryID: SidebarEntryID?

    private var allEntries: [SidebarEntry] {
        viewModel.allSearchableEntries
    }

    private var results: [SidebarEntry] {
        state.results(in: allEntries)
    }

    private var highlightedIndex: Int {
        guard !results.isEmpty else { return 0 }
        return min(max(state.selectedIndex, 0), results.count - 1)
    }

    private var queryBinding: Binding<String> {
        Binding(
            get: { state.query },
            set: { state.setQuery($0) }
        )
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.10)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    onDismiss()
                }

            VStack(spacing: 0) {
                searchFieldRow
                QuietHairline()
                resultsBody
                QuietHairline()
                footerHint
            }
            .frame(maxWidth: 380)
            .background {
                // Consume clicks on non-interactive card regions (footer hints,
                // empty/no-match copy, icon padding) behind the card's controls
                // so they never fall through to the backdrop's dismiss gesture
                // or interfere with TextField/Button/row hit testing.
                QuietInstrumentPalette.chrome
                    .contentShape(Rectangle())
                    .onTapGesture {}
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(QuietInstrumentPalette.cardLine, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.18), radius: 16, x: 0, y: 8)
            .padding(.top, 52)
            .padding(.horizontal, 16)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Quick search bots and sessions")
        .onAppear {
            highlightedEntryID = results.indices.contains(highlightedIndex)
                ? results[highlightedIndex].listID
                : nil
        }
        .onChange(of: state.query) { _, _ in
            highlightedEntryID = results.first?.listID
        }
        .onChange(of: highlightedIndex) { _, newIndex in
            highlightedEntryID = results.indices.contains(newIndex)
                ? results[newIndex].listID
                : nil
        }
        .onChange(of: allEntries.map(\.listID)) { _, _ in
            state.reconcileSelection(previousSelectedID: highlightedEntryID, in: results)
            highlightedEntryID = results.indices.contains(highlightedIndex)
                ? results[highlightedIndex].listID
                : nil
        }
    }

    private var searchFieldRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(QuietInstrumentPalette.ink3)

            QuickSearchTextField(
                text: queryBinding,
                placeholder: "Find bot or session…",
                textColor: NSColor(QuietInstrumentPalette.ink),
                accessibilityLabel: "Search bots and sessions by name",
                isActive: state.isPresented,
                focusRequestID: focusRequestID
            )

            if !state.query.isEmpty {
                Button {
                    state.setQuery("")
                    focusRequestID &+= 1
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(QuietInstrumentPalette.ink3)
                }
                .buttonStyle(.plain)
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    @ViewBuilder
    private var resultsBody: some View {
        if allEntries.isEmpty {
            emptyMessage("No active bots or sessions.")
        } else if results.isEmpty {
            emptyMessage("No matching bots or sessions.")
        } else {
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(results.enumerated()), id: \.element.listID) { index, entry in
                            let tab = viewModel.quickSearchTab(for: entry)
                            QuickSearchResultRow(
                                entry: entry,
                                tab: tab,
                                tint: viewModel.rowStatusTint(for: entry),
                                isHighlighted: index == highlightedIndex
                            )
                            .id(entry.listID)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                onSelect(entry, tab)
                            }
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 260)
                .onChange(of: highlightedIndex) { _, newIndex in
                    guard results.indices.contains(newIndex) else { return }
                    proxy.scrollTo(results[newIndex].listID, anchor: .center)
                }
            }
        }
    }

    private func emptyMessage(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(QuietInstrumentPalette.ink3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 14)
    }

    private var footerHint: some View {
        HStack(spacing: 12) {
            Text("↑↓ select")
            Text("↵ open")
            Text("esc close")
            Spacer(minLength: 0)
            if !results.isEmpty {
                Text("\(results.count)")
                    .monospacedDigit()
            }
        }
        .font(.system(size: 10.5))
        .foregroundStyle(QuietInstrumentPalette.ink3)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

private struct QuickSearchResultRow: View {
    let entry: SidebarEntry
    let tab: SidebarListKind
    let tint: SidebarRowStatusTint
    let isHighlighted: Bool

    private var statusDotColor: Color {
        switch tint {
        case .running:
            return QuietInstrumentPalette.green
        case .needsAttention:
            return QuietInstrumentPalette.amber
        case .idle:
            return entry.isOnline ? QuietInstrumentPalette.ink3 : QuietInstrumentPalette.ink4
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(entry.isOnline || tint != .idle ? statusDotColor : .clear)
                .overlay(
                    Circle()
                        .stroke(statusDotColor, lineWidth: entry.isOnline || tint != .idle ? 0 : 1)
                )
                .frame(width: 6, height: 6)

            Group {
                if entry.isDisplayNameDerived {
                    Text(entry.displayName)
                        .italic()
                } else {
                    Text(entry.displayName)
                }
            }
            .font(.system(size: 12.5, weight: isHighlighted ? .medium : .regular))
            .foregroundStyle(QuietInstrumentPalette.ink)
            .lineLimit(1)
            .truncationMode(.tail)

            Spacer(minLength: 8)

            Text(tab.shortLabel)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(isHighlighted ? QuietInstrumentPalette.accent : QuietInstrumentPalette.ink2)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(isHighlighted ? QuietInstrumentPalette.accentSoft : QuietInstrumentPalette.chip)
                )
                .help(tab.title)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHighlighted ? QuietInstrumentPalette.selection : .clear)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(entry.displayName), \(tab.title)")
    }
}
