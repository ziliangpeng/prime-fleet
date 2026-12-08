import FleetCore
import SwiftUI

/// Shared unfinished-clip caption. The caller supplies the skin's font and colors.
struct VoiceClipTranscriptionStatus: View {
    let clip: VoiceClipItem
    let retryColor: Color
    let onRetry: (VoiceClipItem) -> Void

    var body: some View {
        if clip.isTranscribing {
            Text("Transcribing…")
                .lineLimit(1)
        } else if clip.canRetryTranscription {
            HStack(spacing: 6) {
                Text(clip.transcriptionError == nil ? "Not transcribed" : "Failed")
                    .lineLimit(1)
                Button {
                    onRetry(clip)
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .fixedSize()
                }
                .buttonStyle(.borderless)
                .foregroundStyle(retryColor)
                .accessibilityLabel("Retry voice clip")
            }
            .help(clip.transcriptionError ?? "This clip has not been transcribed.")
        }
    }
}
