import Foundation
import Testing

// The microphone permission text (issue #334, `requirements/system/voice.md`
// "Microphone permission text"): the `NSMicrophoneUsageDescription` shipped
// in `Info.plist` must state the voice clip retention facts the requirements
// page states — clips and transcripts are kept locally as clip history,
// unsent drafts stay until sent or discarded, only side-question audio is
// temporary — and must not claim recordings are deleted right after
// transcription. The agreement test reads the two real repository files; the
// negative controls run the same checker over fake texts (the pre-fix
// wording and hand-made variants), so a checker that approves anything fails
// them. No real recordings, paths, or session data are involved.

/// One retention fact: the phrase the shipped permission text must contain,
/// and the anchor phrase that must remain in `requirements/system/voice.md`,
/// the page that owns the fact.
private struct RetentionFact {
    let name: String
    let plistPhrase: String
    let requirementsAnchor: String
}

private let retentionFacts: [RetentionFact] = [
    RetentionFact(
        name: "clips and transcripts are kept locally as clip history",
        plistPhrase: "kept locally",
        requirementsAnchor: "kept locally in the clip store as clip history"
    ),
    RetentionFact(
        name: "unsent drafts stay until sent or discarded",
        plistPhrase: "send or discard",
        requirementsAnchor: "until they are sent or discarded"
    ),
    RetentionFact(
        name: "only side-question audio is temporary",
        plistPhrase: "side-question",
        requirementsAnchor: "only side-question (BTW) audio is temporary"
    ),
]

/// Claims the permission text must not make, with the anchor that keeps the
/// ban documented on the owning page.
private let forbiddenClaims: [(phrase: String, requirementsAnchor: String)] = [
    (
        "deleted right after transcription",
        "must not claim that recordings are deleted right after transcription"
    ),
]

/// One violation message per missing fact, dropped page anchor, or forbidden
/// claim. Empty means the permission text and the requirements page agree.
private func permissionTextViolations(plistText: String, requirements: String) -> [String] {
    var violations: [String] = []
    for fact in retentionFacts {
        if !plistText.localizedCaseInsensitiveContains(fact.plistPhrase) {
            violations.append("permission text does not state that \(fact.name)")
        }
        if !requirements.contains(fact.requirementsAnchor) {
            violations.append("requirements page drops the anchor for: \(fact.name)")
        }
    }
    for claim in forbiddenClaims {
        if plistText.localizedCaseInsensitiveContains(claim.phrase) {
            violations.append("permission text makes the forbidden claim: \(claim.phrase)")
        }
        if !requirements.contains(claim.requirementsAnchor) {
            violations.append("requirements page drops the anchor for the ban on: \(claim.phrase)")
        }
    }
    return violations
}

/// The repository root, derived from this file's compiled location so the
/// test works from any checkout path.
private func repositoryRoot() -> URL {
    URL(fileURLWithPath: #filePath)  // Tests/FleetCoreTests/VoicePermissionTextTests.swift
        .deletingLastPathComponent()  // Tests/FleetCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // repository root
}

private func readMicrophoneUsageDescription() throws -> String {
    let data = try Data(contentsOf: repositoryRoot().appendingPathComponent("Info.plist"))
    let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
    guard let dict = plist as? [String: Any],
          let text = dict["NSMicrophoneUsageDescription"] as? String else {
        throw CocoaError(.fileReadCorruptFile)
    }
    return text
}

private func readVoiceRequirements() throws -> String {
    try String(
        contentsOf: repositoryRoot().appendingPathComponent("requirements/system/voice.md"),
        encoding: .utf8
    )
}

@Suite struct VoicePermissionTextTests {
    @Test func shippedTextAgreesWithRetentionFacts() throws {
        let violations = permissionTextViolations(
            plistText: try readMicrophoneUsageDescription(),
            requirements: try readVoiceRequirements()
        )
        if !violations.isEmpty {
            Issue.record("Info.plist and requirements/system/voice.md disagree: \(violations.joined(separator: "; "))")
        }
    }

    // Negative control: the pre-fix wording (a fake copy) states no retention
    // fact and claims every recording is deleted right after transcription.
    @Test func preFixWordingIsRejected() {
        let text = "Prime Fleet records short voice clips to transcribe them into messages "
            + "for your sessions. Recordings are temporary and deleted right after transcription."
        let violations = permissionTextViolations(plistText: text, requirements: try! readVoiceRequirements())
        #expect(violations.contains("permission text does not state that clips and transcripts are kept locally as clip history"))
        #expect(violations.contains("permission text does not state that unsent drafts stay until sent or discarded"))
        #expect(violations.contains("permission text does not state that only side-question audio is temporary"))
        #expect(violations.contains("permission text makes the forbidden claim: deleted right after transcription"))
    }

    // Negative control: stating every fact does not excuse the false
    // deletion claim (a hand-made variant, fake).
    @Test func falseDeletionClaimAloneIsRejected() {
        let text = "Voice clips are kept locally; unsent clips stay until you send or discard "
            + "them; side-question audio is temporary. Recordings are deleted right after transcription."
        let violations = permissionTextViolations(plistText: text, requirements: try! readVoiceRequirements())
        #expect(violations == ["permission text makes the forbidden claim: deleted right after transcription"])
    }

    // Negative control: the correct permission text still fails against a
    // requirements page that no longer states the retention facts (a fake
    // page holding unrelated text).
    @Test func pageWithoutAnchorsIsRejected() throws {
        let violations = permissionTextViolations(
            plistText: try readMicrophoneUsageDescription(),
            requirements: "# Voice\n\nAudio capture and normalization.\n"
        )
        #expect(violations.count == retentionFacts.count + forbiddenClaims.count)
        #expect(violations.allSatisfy { $0.hasPrefix("requirements page drops the anchor") })
    }
}
