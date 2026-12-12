import Foundation
import Testing
@testable import FleetCore

// Independent two-level activity trace disclosure (issue #242):
// group open/closed state, per-row expanded ActivityEntry.id sets,
// session-switch reset, streaming ID stability, keyboard focus stepping,
// and accessibility labels. Pure FleetCore tests, fake fixtures only.

private func makeEntry(
    id: String,
    kind: ActivityEntry.Kind = .toolCall(name: "bash"),
    title: String = "bash echo hi",
    detail: String = "hi",
    isError: Bool = false,
    isRunning: Bool = false,
    duration: TimeInterval? = 0.4
) -> ActivityEntry {
    ActivityEntry(
        id: id,
        kind: kind,
        title: title,
        detail: detail,
        isError: isError,
        isRunning: isRunning,
        timestamp: Date(timeIntervalSince1970: 1_700_000_000),
        duration: duration
    )
}

@Test func newGroupsStartClosedAndOpenToCompactRows() {
    var state = ActivityTraceDisclosureState()
    let thinking = makeEntry(id: "e-think", kind: .thinking, title: "thinking about plan", detail: "step 1")
    let errTool = makeEntry(id: "e-err", title: "bash fail", detail: "exit 1", isError: true)
    let running = makeEntry(id: "e-run", title: "bash build", detail: "", isRunning: true, duration: nil)

    #expect(!state.isGroupOpen("g-1"))
    state.toggleGroup("g-1")
    #expect(state.isGroupOpen("g-1"))
    // Opening a group never auto-expands errors, thinking, or running rows.
    #expect(!state.isEntryExpanded(thinking, inGroup: "g-1"))
    #expect(!state.isEntryExpanded(errTool, inGroup: "g-1"))
    #expect(!state.isEntryExpanded(running, inGroup: "g-1"))
}

@Test func rowsToggleIndependentlyAndMultipleCanBeOpenAtOnce() {
    var state = ActivityTraceDisclosureState()
    let e1 = makeEntry(id: "e-1", title: "bash one", detail: "out 1")
    let e2 = makeEntry(id: "e-2", kind: .thinking, title: "thinking", detail: "thought 2")
    let e3 = makeEntry(id: "e-3", title: "bash three", detail: "out 3")

    state.toggleGroup("g-1")
    state.toggleEntry(e1, inGroup: "g-1")
    #expect(state.isEntryExpanded(e1, inGroup: "g-1"))
    #expect(!state.isEntryExpanded(e2, inGroup: "g-1"))
    #expect(!state.isEntryExpanded(e3, inGroup: "g-1"))

    state.toggleEntry(e2, inGroup: "g-1")
    #expect(state.isEntryExpanded(e1, inGroup: "g-1"))
    #expect(state.isEntryExpanded(e2, inGroup: "g-1"))
    #expect(!state.isEntryExpanded(e3, inGroup: "g-1"))

    state.toggleEntry(e1, inGroup: "g-1")
    #expect(!state.isEntryExpanded(e1, inGroup: "g-1"))
    #expect(state.isEntryExpanded(e2, inGroup: "g-1"))
}

@Test func closingAndReopeningGroupRestoresOpenRowsWithoutLeakingAcrossSessions() {
    var state = ActivityTraceDisclosureState()
    let e1 = makeEntry(id: "e-1", detail: "detail 1")
    let e2 = makeEntry(id: "e-2", detail: "detail 2")

    state.toggleGroup("group-1")
    state.toggleEntry(e1, inGroup: "group-1")
    #expect(state.isEntryExpanded(e1, inGroup: "group-1"))

    // Close group: remembered rows stay stored for reopen.
    state.toggleGroup("group-1")
    #expect(!state.isGroupOpen("group-1"))
    state.toggleGroup("group-1")
    #expect(state.isGroupOpen("group-1"))
    #expect(state.isEntryExpanded(e1, inGroup: "group-1"))
    #expect(!state.isEntryExpanded(e2, inGroup: "group-1"))

    // Switching sessions resets all disclosure state even if the new session
    // reuses the same group/entry IDs.
    state.reset()
    #expect(!state.isGroupOpen("group-1"))
    #expect(!state.isEntryExpanded(e1, inGroup: "group-1"))
}

@Test func runningEmptyRowIsExpandableAndFinishedEmptyRowIsInert() {
    var state = ActivityTraceDisclosureState()
    let runningEmpty = makeEntry(id: "e-run", detail: "", isRunning: true, duration: nil)
    let finishedEmpty = makeEntry(id: "e-empty", detail: "   \n  ", isRunning: false, duration: 0.1)

    #expect(ActivityTraceDisclosureState.canExpand(runningEmpty))
    #expect(!ActivityTraceDisclosureState.canExpand(finishedEmpty))

    state.toggleGroup("g-1")
    state.toggleEntry(runningEmpty, inGroup: "g-1")
    state.toggleEntry(finishedEmpty, inGroup: "g-1")
    #expect(state.isEntryExpanded(runningEmpty, inGroup: "g-1"))
    #expect(!state.isEntryExpanded(finishedEmpty, inGroup: "g-1"))

    // If the running row finishes with detail, it stays expanded in place.
    let finishedWithDetail = makeEntry(id: "e-run", detail: "done output", isRunning: false, duration: 1.2)
    #expect(state.isEntryExpanded(finishedWithDetail, inGroup: "g-1"))

    // If a running row finishes with still-empty detail, it becomes inert.
    let finishedStillEmpty = makeEntry(id: "e-run", detail: "", isRunning: false, duration: 1.2)
    #expect(!ActivityTraceDisclosureState.canExpand(finishedStillEmpty))
    #expect(!state.isEntryExpanded(finishedStillEmpty, inGroup: "g-1"))

    // If detail arrives later for a previously inert row, it becomes expandable
    // without auto-opening.
    let lateDetail = makeEntry(id: "e-empty", detail: "arrived", isRunning: false, duration: 0.2)
    #expect(ActivityTraceDisclosureState.canExpand(lateDetail))
    #expect(!state.isEntryExpanded(lateDetail, inGroup: "g-1"))
}

private func makeSessionEventFrame(_ event: [String: JSONValue]) -> DaemonEventFrame {
    DaemonEventFrame(
        type: "session_event",
        value: .object([
            "type": .string("session_event"),
            "activeSessionId": .string("fake-session-242"),
            "event": .object(event),
        ])
    )
}

@Test func streamingToolAndThinkingUpdatesKeepStableIDsAndDisclosureState() {
    var model = ConversationModel()
    var disclosure = ActivityTraceDisclosureState()

    // 1. Assistant starts streaming a thinking block.
    _ = model.apply(makeSessionEventFrame([
        "type": .string("message_update"),
        "message": .object([
            "role": .string("assistant"),
            "content": .array([
                .object(["type": .string("thinking"), "thinking": .string("Checking tests...")]),
            ]),
        ]),
    ]))

    guard case let .activityGroup(initialGroup) = model.items.first,
          let initialThinking = initialGroup.entries.first
    else {
        Issue.record("Expected initial streaming activity group")
        return
    }

    disclosure.toggleGroup(initialGroup.id)
    disclosure.toggleEntry(initialThinking, inGroup: initialGroup.id)
    #expect(disclosure.isEntryExpanded(initialThinking, inGroup: initialGroup.id))

    // 2. Thinking finishes and assistant emits a tool call; tool starts running.
    _ = model.apply(makeSessionEventFrame([
        "type": .string("message_end"),
        "message": .object([
            "role": .string("assistant"),
            "content": .array([
                .object(["type": .string("thinking"), "thinking": .string("Checking tests and running build.")]),
                .object([
                    "type": .string("toolCall"),
                    "id": .string("call-42"),
                    "name": .string("bash"),
                    "arguments": .object(["command": .string("swift test")]),
                ]),
            ]),
        ]),
    ]))
    _ = model.apply(makeSessionEventFrame([
        "type": .string("tool_execution_start"),
        "toolCallId": .string("call-42"),
        "toolName": .string("bash"),
    ]))
    _ = model.apply(makeSessionEventFrame([
        "type": .string("tool_execution_update"),
        "toolCallId": .string("call-42"),
        "output": .string("Compiling..."),
    ]))

    guard case let .activityGroup(updatedGroup) = model.items.first,
          updatedGroup.entries.count == 2
    else {
        Issue.record("Expected updated activity group with thinking + tool")
        return
    }
    let updatedThinking = updatedGroup.entries[0]
    let runningTool = updatedGroup.entries[1]

    #expect(updatedGroup.id == initialGroup.id)
    #expect(updatedThinking.id == initialThinking.id)
    // Existing open thinking row stays open; newly arrived tool row stays collapsed.
    #expect(disclosure.isGroupOpen(updatedGroup.id))
    #expect(disclosure.isEntryExpanded(updatedThinking, inGroup: updatedGroup.id))
    #expect(!disclosure.isEntryExpanded(runningTool, inGroup: updatedGroup.id))

    // Expand running tool, then finish it: it remains open with updated detail.
    disclosure.toggleEntry(runningTool, inGroup: updatedGroup.id)
    _ = model.apply(makeSessionEventFrame([
        "type": .string("tool_execution_end"),
        "toolCallId": .string("call-42"),
        "toolName": .string("bash"),
        "result": .string("All tests passed"),
        "isError": .bool(false),
    ]))

    guard case let .activityGroup(finalGroup) = model.items.first else {
        Issue.record("Expected final activity group")
        return
    }
    let finishedTool = finalGroup.entries[1]
    #expect(finishedTool.id == runningTool.id)
    #expect(!finishedTool.isRunning)
    #expect(finishedTool.detail.contains("All tests passed"))
    #expect(disclosure.isEntryExpanded(finishedTool, inGroup: finalGroup.id))
}

@Test func focusableControlsAndStepFocusTraverseWithoutTrappingTab() {
    var state = ActivityTraceDisclosureState()
    let expandable = makeEntry(id: "e-1", detail: "detail")
    let inert = makeEntry(id: "e-2", detail: "", isRunning: false)
    let running = makeEntry(id: "e-3", detail: "", isRunning: true, duration: nil)
    let group1 = ActivityGroup(id: "g-1", entries: [expandable, inert, running])
    let group2 = ActivityGroup(id: "g-2", entries: [makeEntry(id: "e-4", detail: "other")])
    let items: [ConversationItem] = [.activityGroup(group1), .activityGroup(group2)]

    // Both closed: only group headers participate.
    let closedControls = state.focusableControls(in: items)
    #expect(closedControls == [.group("g-1"), .group("g-2")])

    // Open group 1: eligible rows appear between g-1 and g-2; inert row is skipped.
    state.toggleGroup("g-1")
    let openControls = state.focusableControls(in: items)
    #expect(openControls == [
        .group("g-1"),
        .entry(groupID: "g-1", entryID: "e-1"),
        .entry(groupID: "g-1", entryID: "e-3"),
        .group("g-2"),
    ])

    // Forward traversal starts at first and returns nil past last (exits trace).
    var cursor: ActivityTraceControlID? = nil
    var visitedForward: [ActivityTraceControlID] = []
    while let next = ActivityTraceDisclosureState.stepFocus(from: cursor, in: openControls, forward: true) {
        visitedForward.append(next)
        cursor = next
    }
    #expect(visitedForward == openControls)

    // Backward traversal starts at last and returns nil past first (exits trace).
    cursor = nil
    var visitedBackward: [ActivityTraceControlID] = []
    while let prev = ActivityTraceDisclosureState.stepFocus(from: cursor, in: openControls, forward: false) {
        visitedBackward.append(prev)
        cursor = prev
    }
    #expect(visitedBackward == openControls.reversed())
}

@Test func accessibilityLabelsIncludeKindTitleDurationAndState() {
    let tool = makeEntry(
        id: "t-1",
        kind: .toolCall(name: "bash"),
        title: "bash swift test",
        detail: "ok",
        isError: false,
        isRunning: false,
        duration: 2.4
    )
    #expect(ActivityTraceAccessibility.entryLabel(for: tool) == "Tool, bash swift test, 2s")

    let thinkingRunning = makeEntry(
        id: "th-1",
        kind: .thinking,
        title: "thinking about focus",
        detail: "",
        isError: false,
        isRunning: true,
        duration: nil
    )
    #expect(ActivityTraceAccessibility.entryLabel(for: thinkingRunning) == "Thinking, thinking about focus, running")

    let errored = makeEntry(
        id: "t-2",
        kind: .toolCall(name: "bash"),
        title: "bash false",
        detail: "failed",
        isError: true,
        isRunning: false,
        duration: 0.2
    )
    #expect(ActivityTraceAccessibility.entryLabel(for: errored) == "Tool, bash false, <1s, error")

    let group = ActivityGroup(id: "g-1", entries: [tool, errored])
    let groupLabel = ActivityTraceAccessibility.groupLabel(for: group)
    #expect(groupLabel.contains("Activity trace"))
    #expect(groupLabel.contains("ran 2 tools"))
    #expect(groupLabel.contains("has errors"))
    #expect(ActivityTraceAccessibility.disclosureValue(isExpanded: true) == "Expanded")
    #expect(ActivityTraceAccessibility.disclosureValue(isExpanded: false) == "Collapsed")
}
