import Foundation
import Testing
@testable import FleetCore

// Unit tests for Open in Terminal command building (requirements/product.md P7;
// requirements/architecture.md A6).

@Test func defaultCommandUsesAttachWhenOnlineAndResumeWhenOffline() {
    let onlineBot = SidebarEntry(kind: .bots, key: "bot-alpha", sessionId: "fake-session-alpha", activeSessionId: "live-alpha-42", isOnline: true)
    let offlineBot = SidebarEntry(kind: .bots, key: "bot-gamma", sessionId: "fake-session-gamma", activeSessionId: nil, isOnline: false)

    #expect(
        TerminalCommandBuilder.buildCommand(for: onlineBot, template: nil)
            == "prime-agent attach live-alpha-42"
    )
    #expect(
        TerminalCommandBuilder.buildCommand(for: offlineBot, template: nil)
            == "prime-agent -r fake-session-gamma"
    )
}

@Test func blankTemplateFallsBackToDefault() {
    let onlineBot = SidebarEntry(kind: .bots, key: "bot-alpha", sessionId: "fake-session-alpha", activeSessionId: "live-alpha-1", isOnline: true)
    #expect(
        TerminalCommandBuilder.buildCommand(for: onlineBot, template: "   \n  ")
            == "prime-agent attach live-alpha-1"
    )
}

@Test func customTemplateSubstitutesAllPlaceholders() {
    let onlineBot = SidebarEntry(kind: .bots, key: "bot-alpha", sessionId: "fake-session-alpha", activeSessionId: "live-alpha-7", isOnline: true)
    let cmd = TerminalCommandBuilder.buildCommand(
        for: onlineBot,
        template: "my-tool --name {name} --durable {sessionId} --live {activeSessionId}"
    )
    #expect(cmd == "my-tool --name bot-alpha --durable fake-session-alpha --live live-alpha-7")

    let offlineBot = SidebarEntry(kind: .bots, key: "bot-gamma", sessionId: "fake-session-gamma", activeSessionId: nil, isOnline: false)
    let offlineCmd = TerminalCommandBuilder.buildCommand(
        for: offlineBot,
        template: "my-tool --name {name} --durable {sessionId} --live '{activeSessionId}'"
    )
    #expect(offlineCmd == "my-tool --name bot-gamma --durable fake-session-gamma --live ''")
}

@Test func shellQuotingProtectsSpacesAndMetacharactersWithoutDoubleExpansion() {
    let trickyBot = SidebarEntry(
        kind: .bots,
        key: "bot '{sessionId}' $(evil)",
        sessionId: "session;rm -rf /",
        activeSessionId: "live id with spaces",
        isOnline: true
    )
    let cmd = TerminalCommandBuilder.buildCommand(
        for: trickyBot,
        template: "open-bot {name} {sessionId} {activeSessionId}"
    )
    #expect(
        cmd == #"open-bot 'bot '\''{sessionId}'\'' $(evil)' 'session;rm -rf /' 'live id with spaces'"#
    )
}

@Test func defaultCommandRespectsCustomCliPath() {
    let onlineBot = SidebarEntry(kind: .bots, key: "bot-alpha", sessionId: "fake-session-alpha", activeSessionId: "live-alpha-1", isOnline: true)
    let cmd = TerminalCommandBuilder.buildCommand(
        for: onlineBot,
        template: nil,
        cliPath: "/tmp/my bin/prime-agent"
    )
    #expect(cmd == "'/tmp/my bin/prime-agent' attach live-alpha-1")
}

@Test func sessionsUseTheirDisplayNameForTheNamePlaceholder() {
    let namedSession = SidebarEntry(
        kind: .sessions,
        key: "fake-session-research",
        displayName: "research-notes",
        sessionId: "fake-session-research",
        activeSessionId: "live-research-1",
        isOnline: true,
        savedSessionPath: "/tmp/pf-demo-sessions/fake-session-research.jsonl"
    )
    #expect(
        TerminalCommandBuilder.buildCommand(for: namedSession, template: nil)
            == "prime-agent attach live-research-1"
    )
    #expect(
        TerminalCommandBuilder.buildCommand(
            for: namedSession,
            template: "my-tool {name} {sessionId} {activeSessionId}"
        ) == "my-tool research-notes fake-session-research live-research-1"
    )

    let offlineSession = SidebarEntry(
        kind: .sessions,
        key: "fake-session-saved-notes",
        displayName: "notes-review",
        sessionId: "fake-session-saved_notes"
    )
    #expect(
        TerminalCommandBuilder.buildCommand(for: offlineSession, template: nil)
            == "prime-agent -r fake-session-saved_notes"
    )
}
