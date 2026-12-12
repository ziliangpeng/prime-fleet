import AppKit
import FleetCore
import SwiftUI

private struct TranscriptWorkingDirectoryKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var transcriptWorkingDirectory: String? {
        get { self[TranscriptWorkingDirectoryKey.self] }
        set { self[TranscriptWorkingDirectoryKey.self] = newValue }
    }
}

struct InlineMediaStyle {
    let chromeBackground: Color
    let border: Color
    let cornerRadius: CGFloat = 6
    let continuousCorners: Bool
    let labelFont: Font
    let labelColor: Color
    let controlColor: Color
    let captionFont: Font
    let captionColor: Color

    var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: continuousCorners ? .continuous : .circular)
    }

    static func standard(skin: FleetSkin) -> Self {
        Self(chromeBackground: skin.codeBlockBackground, border: Color.primary.opacity(0.10), continuousCorners: false,
             labelFont: .caption2, labelColor: .secondary, controlColor: .primary, captionFont: .caption, captionColor: .secondary)
    }

    static func fieldIndex(skin: FleetSkin) -> Self {
        Self(chromeBackground: FieldIndexInk.codeGround, border: skin.hairlineColor, continuousCorners: true,
             labelFont: .system(size: 9, design: .monospaced), labelColor: FieldIndexInk.hint,
             controlColor: FieldIndexInk.codeText, captionFont: .system(size: 11), captionColor: FieldIndexPalette.mutedSage)
    }
}

@MainActor
private enum InlineMediaCache {
    private final class Entry {
        let image: NSImage?
        init(_ image: NSImage?) { self.image = image }
    }

    private static let images: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 128
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    static func diagram(_ code: String) -> NSImage? {
        // Incomplete streaming fragments change on every update; don't retain them.
        guard InlineSVGSanitizer.looksStructurallyComplete(code) else { return nil }
        let key = "svg:\(code)" as NSString
        if let existing = images.object(forKey: key) { return existing.image }
        let image = decodeSVG(code)
        if image != nil {
            images.setObject(Entry(image), forKey: key, cost: code.utf8.count)
        }
        return image
    }

    static func file(_ url: URL, isSVG: Bool) -> NSImage? {
        let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let stamp = values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
        return cached(key: "file:\(stamp):\(url.path)", cost: values?.fileSize ?? 0) {
            if isSVG {
                guard let rawData = try? Data(contentsOf: url),
                    let sanitized = InlineSVGSanitizer.sanitizedSVGData(from: rawData)
                else { return nil }
                return decodeSanitizedSVG(sanitized)
            }
            // Decode as a bitmap so an SVG renamed to a raster extension cannot
            // bypass sanitization through AppKit's format sniffing.
            guard let data = try? Data(contentsOf: url),
                let bitmap = NSBitmapImageRep(data: data) else { return nil }
            let image = NSImage(size: bitmap.size)
            image.addRepresentation(bitmap)
            return image
        }
    }

    private static func decodeSVG(_ code: String) -> NSImage? {
        guard let data = InlineSVGSanitizer.sanitizedSVGData(from: code) else { return nil }
        return decodeSanitizedSVG(data)
    }

    private static func decodeSanitizedSVG(_ data: Data) -> NSImage? {
        NSImage(data: data)
    }

    private static func cached(key: String, cost: Int, load: () -> NSImage?) -> NSImage? {
        let key = key as NSString
        if let entry = images.object(forKey: key) { return entry.image }
        let loaded = load()
        let image = loaded.flatMap { image in
            image.isValid && image.size.width.isFinite && image.size.height.isFinite
                && image.size.width > 0 && image.size.height > 0 ? image : nil
        }
        let bitmap = image?.representations.first as? NSBitmapImageRep
        images.setObject(Entry(image), forKey: key, cost: cost + (bitmap.map { $0.bytesPerRow * $0.pixelsHigh } ?? 0))
        return image
    }
}

struct InlineDiagramView<SourceView: View>: View {
    let code: String
    let style: InlineMediaStyle
    @ViewBuilder let sourceView: () -> SourceView
    @State private var showsSource = false
    @State private var expanded = false
    @State private var hovered = false
    @State private var copied = false
    @State private var copyReset: Task<Void, Never>?

    var body: some View {
        let image = InlineMediaCache.diagram(code)
        Group {
            if let image {
                card(image)
                    .transition(.opacity)
            } else {
                sourceView()
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.15), value: image != nil)
    }

    private func card(_ image: NSImage) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("SVG").foregroundStyle(style.labelColor)
                Spacer(minLength: 0)
                toggle("Diagram", source: false)
                toggle("Source", source: true)
                mediaButton(copied ? "checkmark" : "doc.on.doc", label: "Copy SVG Source", action: copySource)
                    .opacity(hovered ? 1 : 0.6)
                mediaButton("arrow.up.left.and.arrow.down.right", label: "Expand") { expanded = true }
                    .opacity(hovered ? 1 : 0.6)
            }
            .font(style.labelFont)
            .padding(.horizontal, 10)
            .frame(minHeight: 24)
            .background(style.chromeBackground)
            if showsSource {
                sourceView()
            } else {
                InlinePaper(image: image, isSVG: true, fillsWidth: true, minWidth: 220)
                    .contentShape(Rectangle())
                    .onTapGesture { expanded = true }
                    .pointingHandOnHover()
                    .accessibilityLabel("SVG diagram")
            }
        }
        .frame(minWidth: 220)
        .clipShape(style.shape)
        .overlay { style.shape.strokeBorder(style.border, lineWidth: 1).allowsHitTesting(false) }
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Copy Image") { copyImage(image) }
            Button("Copy SVG Source", action: copySource)
        }
        .sheet(isPresented: $expanded) { InlineMediaLightbox(image: image, isSVG: true) }
        .onDisappear { copyReset?.cancel() }
    }

    private func toggle(_ label: String, source: Bool) -> some View {
        Button(label) { showsSource = source }
            .buttonStyle(.plain)
            .foregroundStyle(showsSource == source ? style.controlColor : style.controlColor.opacity(0.68))
            .accessibilityAddTraits(showsSource == source ? .isSelected : [])
    }

    private func copySource() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        copied = true
        copyReset?.cancel()
        copyReset = Task {
            try? await Task.sleep(for: .seconds(1.2))
            if !Task.isCancelled { copied = false }
        }
    }
}

struct InlineImageView: View {
    let alt: String
    let source: String
    let baseDirectory: String?
    let style: InlineMediaStyle
    @State private var expanded = false
    @State private var hovered = false

    var body: some View {
        switch LocalImageResolver.resolve(source, relativeTo: baseDirectory) {
        case let .resolved(url, isSVG):
            if let image = InlineMediaCache.file(url, isSVG: isSVG) {
                card(image, url: url, isSVG: isSVG)
            } else {
                fallback(.unreadable)
            }
        case let .failure(reason):
            fallback(reason)
        }
    }

    private func card(_ image: NSImage, url: URL, isSVG: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            InlinePaper(image: image, isSVG: isSVG)
                .clipShape(style.shape)
                .contentShape(Rectangle())
                .onTapGesture { expanded = true }
                .pointingHandOnHover()
                .accessibilityLabel(alt.isEmpty ? "Image" : alt)
                .overlay(alignment: .topTrailing) {
                    if hovered {
                        HStack(spacing: 8) {
                            mediaButton("arrow.up.left.and.arrow.down.right", label: "Expand") { expanded = true }
                            mediaButton("arrow.up.forward.app", label: "Open in Default App") { NSWorkspace.shared.open(url) }
                        }
                        .padding(5)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 5))
                        .padding(6)
                    }
                }
                .onHover { hovered = $0 }
                .contextMenu {
                    Button("Copy Image") { copyImage(image) }
                    Button("Open") { NSWorkspace.shared.open(url) }
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            if !alt.isEmpty {
                Text(alt)
                    .font(style.captionFont)
                    .foregroundStyle(style.captionColor)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .sheet(isPresented: $expanded) { InlineMediaLightbox(image: image, isSVG: isSVG, url: url) }
    }

    private func fallback(_ reason: InlineMediaFailureReason) -> some View {
        InlineMediaFallbackView(alt: alt, source: source, reason: reason, style: style)
    }
}

private struct InlineMediaFallbackView: View {
    let alt: String
    let source: String
    let reason: InlineMediaFailureReason
    let style: InlineMediaStyle

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: reason == .remoteNotLoaded ? "globe" : "photo.badge.exclamationmark")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(alt.isEmpty ? "Image" : alt)
            Text(reason.displayText)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            Text(source)
                .fontDesign(.monospaced)
                .foregroundStyle(.secondary)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
        .font(style.captionFont)
        .lineLimit(1)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        .overlay { style.shape.strokeBorder(style.border, style: StrokeStyle(lineWidth: 1, dash: [3, 3])) }
    }
}

private struct InlineMediaLightbox: View {
    @Environment(\.dismiss) private var dismiss
    let image: NSImage
    let isSVG: Bool
    var url: URL? = nil

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Spacer()
                mediaButton("xmark", label: "Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            InlinePaper(image: image, isSVG: isSVG, fillsWidth: true, lightbox: true)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            if let url {
                HStack {
                    Text(url.path)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Open") { NSWorkspace.shared.open(url) }
                }
            }
        }
        .padding(14)
        .frame(minWidth: 480, idealWidth: 760, minHeight: 360, idealHeight: 540)
    }
}

private struct InlinePaper: View {
    @Environment(\.colorScheme) private var colorScheme
    let image: NSImage
    let isSVG: Bool
    var fillsWidth = false
    var minWidth: CGFloat = 0
    var lightbox = false

    var body: some View {
        PaperLayout(natural: image.size, inset: isSVG ? 12 : 0, minWidth: minWidth,
                    fillsWidth: fillsWidth, lightbox: lightbox, canUpscale: lightbox && isSVG) {
            // Keep AppKit's SVG representation intact so it draws at the display's scale.
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
        }
        .background(colorScheme == .dark
            ? Color(red: 232.0 / 255, green: 230.0 / 255, blue: 224.0 / 255)
            : Color(red: 1, green: 1, blue: 1))
    }
}

/// Measure against the proposed transcript width without claiming its height
/// from a vertical scroll view. In a sheet, also consume the available height.
private struct PaperLayout: Layout {
    let natural: CGSize
    let inset: CGFloat
    let minWidth: CGFloat
    let fillsWidth: Bool
    let lightbox: Bool
    let canUpscale: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? natural.width + 2 * inset
        let height = lightbox ? (proposal.height ?? 460) : 420 + 2 * inset
        let fitted = fittedImage(in: CGSize(width: width, height: height))
        return CGSize(
            width: fillsWidth && width.isFinite ? max(minWidth, width) : max(minWidth, fitted.width + 2 * inset),
            height: lightbox && height.isFinite ? height : fitted.height + 2 * inset
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let fitted = fittedImage(in: bounds.size)
        subviews.first?.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: ProposedViewSize(fitted))
    }

    private func fittedImage(in size: CGSize) -> CGSize {
        let scale = min(canUpscale ? .infinity : 1,
                        max(0, size.width - 2 * inset) / natural.width,
                        max(0, size.height - 2 * inset) / natural.height)
        return CGSize(width: natural.width * scale, height: natural.height * scale)
    }
}

@MainActor
private func mediaButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Image(systemName: symbol).font(.system(size: 11))
    }
    .buttonStyle(.plain)
    .foregroundStyle(.secondary)
    .help(label)
    .accessibilityLabel(label)
}

@MainActor
private func copyImage(_ image: NSImage) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.writeObjects([image])
}

private extension View {
    func pointingHandOnHover() -> some View { modifier(InlineMediaPointer()) }
}

private struct InlineMediaPointer: ViewModifier {
    @State private var active = false

    func body(content: Content) -> some View {
        content
            .onHover { hovering in update(hovering) }
            .onDisappear { update(false) }
    }

    private func update(_ hovering: Bool) {
        guard hovering != active else { return }
        active = hovering
        if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
    }
}
