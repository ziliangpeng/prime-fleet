import FleetCore
import Foundation
import Testing

@Suite struct UnsentVoiceClipsPresentationTests {
    @Test func emptyBatchHasNoStatusRowsOrDisclosure() {
        let empty = present([])
        #expect(empty.statusText.isEmpty)
        #expect(empty.sendButtonTitle == "Send clip")
        #expect(empty.visibleClips.isEmpty)
        #expect(empty.disclosureTitle == nil)
    }

    @Test func badgeIsUnsentAcrossClipStates() {
        let ready = clip("clip-01", transcript: "Fake clip transcript")
        let transcribing = clip("clip-02", isTranscribing: true)
        let failed = clip("clip-03", error: "Fake transcription failure")
        for batch in [[ready], [transcribing], [failed], [ready, transcribing, failed]] {
            #expect(present(batch).visibleClips.elementsEqual(batch))
        }
        #expect(UnsentVoiceClipsPresentation.badgeText == "Unsent")
    }

    @Test func statusAndSendTitleUseOnlyReadyClipsEvenBeyondTheFold() {
        let failed = clip("clip-01", transcript: "Fake saved text", error: "Fake transcription failure")
        let interrupted = clip("clip-02", transcript: " \t\n")
        let ready = clip("clip-03", transcript: "Fake first transcript")
        let hiddenReady = clip("clip-04", transcript: "Fake second transcript")

        let failedOnly = present([failed])
        #expect(failedOnly.statusText == "1 unsent voice clip · retry failed clip")
        #expect(present([failed, interrupted]).statusText == "2 unsent voice clips · retry failed clip")
        let firstThree = present([failed, interrupted, ready])
        #expect(firstThree.statusText == "1 unsent voice clip ready")
        #expect(firstThree.sendButtonTitle == "Send clip")
        #expect(firstThree.disclosureTitle == nil)
        let four = present([failed, interrupted, ready, hiddenReady])
        #expect(four.statusText == "2 unsent voice clips ready")
        #expect(four.sendButtonTitle == "Send 2 clips")
        #expect(!four.visibleClips.contains(hiddenReady))
        #expect(four.disclosureTitle == "Show all 4")
    }

    @Test func transcribingStatusWinsEvenWhenTheClipIsHidden() {
        let pending = clip("clip-04", transcript: "Fake old transcript", isTranscribing: true)
        let pendingOnly = present([pending])
        #expect(pendingOnly.statusText == "1 unsent voice clip · transcribing…")
        #expect(pendingOnly.sendButtonTitle == "Send clip")
        let batch = present([
            clip("clip-01", transcript: "Fake first transcript"),
            clip("clip-02", error: "Fake transcription failure"),
            clip("clip-03", transcript: "Fake second transcript"),
            pending,
        ])
        #expect(batch.statusText == "4 unsent voice clips · transcribing…")
        #expect(batch.sendButtonTitle == "Send 2 clips")
        #expect(!batch.visibleClips.contains(pending))
    }

    @Test func viewportRowCountGrowsWhenExpandedThenCapsForScrolling() {
        let four = (0..<4).map { clip("clip-0\($0 + 1)", seconds: Double($0), transcript: "Fake clip \($0)") }
        let collapsedFour = present(four)
        #expect(collapsedFour.visibleClips.count == UnsentVoiceClipsPresentation.collapsedLimit)
        #expect(collapsedFour.viewportRowCount == UnsentVoiceClipsPresentation.collapsedLimit)
        let expandedFour = present(four, expanded: true)
        #expect(expandedFour.viewportRowCount == 4)

        let eight = (0..<8).map { clip("clip-e\($0)", seconds: Double($0), transcript: "Fake clip \($0)") }
        #expect(present(eight, expanded: true).viewportRowCount == UnsentVoiceClipsPresentation.expandedLimit)
        #expect(present(eight, expanded: true).visibleClips.elementsEqual(eight))

        let ten = (0..<10).map { clip("clip-\(String(format: "%02d", $0 + 1))", seconds: Double($0), transcript: "Fake clip \($0)") }
        let collapsedTen = present(ten)
        #expect(collapsedTen.viewportRowCount == UnsentVoiceClipsPresentation.collapsedLimit)
        let expandedTen = present(ten, expanded: true)
        #expect(expandedTen.viewportRowCount == UnsentVoiceClipsPresentation.expandedLimit)
        #expect(expandedTen.visibleClips.elementsEqual(ten))
    }

    @Test func disclosureKeepsRecordingOrderIncludingTies() {
        let clips = [
            clip("clip-01", seconds: 0), clip("clip-03", seconds: 1),
            clip("clip-02", seconds: 1), clip("clip-04", seconds: 1),
            clip("clip-05", seconds: 2),
        ]
        let collapsed = present(clips)
        #expect(collapsed.disclosureTitle == "Show all 5")
        #expect(collapsed.visibleClips.map(\.id) == ["clip-01", "clip-03", "clip-02"])
        let expanded = present(clips, expanded: true)
        #expect(expanded.disclosureTitle == "Show less")
        #expect(expanded.visibleClips.elementsEqual(clips))
        #expect(present(clips, expanded: false).visibleClips == collapsed.visibleClips)
        #expect(present(Array(clips.prefix(3)), expanded: true).disclosureTitle == nil)
    }

    private func present(_ clips: [VoiceClipItem], expanded: Bool = false) -> UnsentVoiceClipsPresentation {
        UnsentVoiceClipsPresentation(clips: clips, isExpanded: expanded)
    }

    private func clip(
        _ id: String,
        seconds: Double = 0,
        transcript: String? = nil,
        error: String? = nil,
        isTranscribing: Bool = false
    ) -> VoiceClipItem {
        VoiceClipItem(
            id: id,
            audioURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(id).wav"),
            duration: 8.4,
            waveform: [],
            timestamp: Date(timeIntervalSince1970: 1_700_000_000 + seconds),
            sessionId: "fake-session-alpha",
            transcriptionError: error,
            transcript: transcript,
            deliveryState: .unsent,
            isTranscribing: isTranscribing
        )
    }
}
