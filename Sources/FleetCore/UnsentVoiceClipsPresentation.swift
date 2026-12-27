/// Presentation of the selected session's unsent voice clips in recording order.
public struct UnsentVoiceClipsPresentation {
    public static let badgeText = "Unsent"
    public static let collapsedLimit = 3
    /// Rows the expanded viewport grows to before the list scrolls (issue #474).
    public static let expandedLimit = 8

    public let statusText: String
    public let sendButtonTitle: String
    public let visibleClips: ArraySlice<VoiceClipItem>
    public let disclosureTitle: String?
    /// Rows the viewport shows: the whole visible batch, capped at the
    /// collapsed limit while collapsed and at the expanded limit while
    /// expanded, so Show all N grows the list and longer lists scroll.
    public let viewportRowCount: Int

    public init(clips: [VoiceClipItem], isExpanded: Bool) {
        let total = clips.count
        let readyCount = clips.filter(\.isReadyToSend).count
        let clipNoun = total == 1 ? "clip" : "clips"
        if clips.isEmpty {
            statusText = ""
        } else if clips.contains(where: \.isTranscribing) {
            statusText = "\(total) unsent voice \(clipNoun) · transcribing…"
        } else if readyCount > 0 {
            statusText = "\(readyCount) unsent voice \(readyCount == 1 ? "clip" : "clips") ready"
        } else {
            statusText = "\(total) unsent voice \(clipNoun) · retry failed clip"
        }
        sendButtonTitle = readyCount > 1 ? "Send \(readyCount) clips" : "Send clip"
        visibleClips = isExpanded ? clips[...] : clips.prefix(Self.collapsedLimit)
        viewportRowCount = min(visibleClips.count, isExpanded ? Self.expandedLimit : Self.collapsedLimit)
        disclosureTitle = total > Self.collapsedLimit ? (isExpanded ? "Show less" : "Show all \(total)") : nil
    }
}
