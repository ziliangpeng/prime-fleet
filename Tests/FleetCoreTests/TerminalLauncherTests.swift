import Foundation
import Testing
@testable import FleetCore

// Unit tests for Open in Terminal command building (requirements/product.md P7;
// requirements/architecture.md A6).

@Test func defaultCommandUsesAttachWhenOnlineAndResumeWhenOffline() {
    let onlineBot = Bot(
        name: "bot-alpha",
        sessionId: "fake-session-alpha",
        activeSessionId: "live-alpha-42",
        isOnline: true
    )
    let offlineBot = Bot(
        name: "bot-gamma",
        sessionId: "fake-session-gamma",
        activeSessionId: nil,
        isOnline: false
    )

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
    let onlineBot = Bot(
        name: "bot-alpha",
        sessionId: "fake-session-alpha",
        activeSessionId: "live-alpha-1",
        isOnline: true
    )
    #expect(
        TerminalCommandBuilder.buildCommand(for: onlineBot, template: "   \n  ")
            == "prime-agent attach live-alpha-1"
    )
}

@Test func customTemplateSubstitutesAllPlaceholders() {
    let onlineBot = Bot(
        name: "bot-alpha",
        sessionId: "fake-session-alpha",
        activeSessionId: "live-alpha-7",
        isOnline: true
    )
    let cmd = TerminalCommandBuilder.buildCommand(
        for: onlineBot,
        template: "my-tool --name {name} --durable {sessionId} --live {activeSessionId}"
    )
    #expect(cmd == "my-tool --name bot-alpha --durable fake-session-alpha --live live-alpha-7")

    let offlineBot = Bot(
        name: "bot-gamma",
        sessionId: "fake-session-gamma",
        activeSessionId: nil,
        isOnline: false
    )
    let offlineCmd = TerminalCommandBuilder.buildCommand(
        for: offlineBot,
        template: "my-tool --name {name} --durable {sessionId} --live '{activeSessionId}'"
    )
    #expect(offlineCmd == "my-tool --name bot-gamma --durable fake-session-gamma --live ''")
}

@Test func shellQuotingProtectsSpacesAndMetacharactersWithoutDoubleExpansion() {
    let trickyBot = Bot(
        name: "bot '{sessionId}' $(evil)",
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
    let onlineBot = Bot(
        name: "bot-alpha",
        sessionId: "fake-session-alpha",
        activeSessionId: "live-alpha-1",
        isOnline: true
    )
    let cmd = TerminalCommandBuilder.buildCommand(
        for: onlineBot,
        template: nil,
        cliPath: "/tmp/my bin/prime-agent"
    )
    #expect(cmd == "'/tmp/my bin/prime-agent' attach live-alpha-1")
}
