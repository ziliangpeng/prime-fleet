import AppKit
import FleetCore
import Foundation
import Testing
@testable import PrimeFleet

private struct NoSessions: SessionLister {
    func listSessions() async throws -> [DaemonSessionInfo] { [] }
}

private struct RefusingDaemon: SessionAttacher, SessionSender, SessionCreator {
    func attach(activeSessionId: String, resumeCursor: ResumeCursor?,
                onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
                onDisconnect: @escaping @Sendable () -> Void) async throws -> AttachResult {
        Issue.record("startup test unexpectedly attached")
        throw CancellationError()
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        Issue.record("startup test unexpectedly sent")
        throw CancellationError()
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        Issue.record("startup test unexpectedly woke a session")
        throw CancellationError()
    }

    func createSession(config: NewSessionConfig) async throws -> CreatedSession {
        Issue.record("startup test unexpectedly created a session")
        throw CancellationError()
    }
}

@MainActor private struct RefusingVoice: VoiceRecording, VoiceTranscribing {
    func startRecording() throws -> URL {
        Issue.record("startup test unexpectedly began recording")
        throw CancellationError()
    }
    func stopRecording() throws -> URL {
        Issue.record("startup test unexpectedly stopped recording")
        throw CancellationError()
    }
    func cancelRecording() { Issue.record("startup test unexpectedly cancelled a recording") }
    func transcribe(audioURL: URL, config: VoiceInputConfig) async throws -> String {
        Issue.record("startup test unexpectedly transcribed")
        throw CancellationError()
    }
}

@MainActor struct ControlStartupTests {
    @Test(arguments: [(false, nil as Bool?), (false, false), (false, true), (true, false)])
    func appRuntimeHonorsPreferenceAndTerminates(_ fixture: (Bool, Bool?)) async throws {
        var template = Array("/tmp/pf-control-app.XXXXXX".utf8CString)
        let path = try #require(template.withUnsafeMutableBufferPointer { buffer in
            mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
        })
        let dir = URL(fileURLWithPath: path, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "PrimeFleetTests.Control.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (demo, enabled) = fixture
        if let enabled { defaults.set(enabled, forKey: ControlSocketConfiguration.enabledKey) }
        let state = dir.appendingPathComponent("state.json")
        let center = NotificationCenter()
        let daemon = RefusingDaemon()
        let voice = RefusingVoice()
        let runtime = AppRuntime(arguments: demo ? ["--fixtures"] : [], environment: [:], stateURL: state,
                                 defaults: defaults, notificationCenter: center, makeDemo: { _ in
            try DemoEnvironment(agentDirectory: dir, stateURL: state, sessions: [], enablePeriodicDemoEvents: false)
        }, makeViewModel: { input, _ in
            let stateURL: URL
            switch input {
            case .production(let url, _, _, _):
                stateURL = url
                #expect(!demo)
            case .demo(let environment):
                stateURL = environment.stateURL
                #expect(demo)
            }
            return FleetViewModel(store: StateStore(url: stateURL),
                                  rosterService: RosterService(fleetFile: FleetFile(agentDirectory: dir), lister: NoSessions()),
                                  attacher: daemon, sender: daemon, voiceRecorder: voice, voiceTranscriber: voice,
                                  creator: daemon, killer: nil, isDemoMode: demo)
        })
        defer { center.post(name: NSApplication.willTerminateNotification, object: nil) }
        #expect(runtime.startupError == nil)
        let startup = runtime.start()
        let socket = dir.appendingPathComponent("control.sock").path
        let expectsSocket = demo || enabled == true
        #expect((startup != nil) == expectsSocket)
        await startup?.value
        if expectsSocket {
            let json = try await cliStatus(state: state.path)
            #expect(json["mode"] as? String == (demo ? "demo" : "real"))
            #expect((json["permission"] as? [String: Any])?["state"] as? String == (demo ? "demo" : "readOnly"))
        }
        center.post(name: NSApplication.willTerminateNotification, object: nil)
        #expect(!FileManager.default.fileExists(atPath: socket))
        #expect(FileManager.default.fileExists(atPath: socket + ".lock") == expectsSocket)
    }

    @Test func socketPathFollowsActualStateUnlessExplicitlyOverridden() {
        let state = URL(fileURLWithPath: "/tmp/where/state.json")
        #expect(ControlSocketConfiguration.path(stateURL: state, environment: ["PRIME_FLEET_ROOT": "/elsewhere"]) == "/tmp/where/control.sock")
        #expect(ControlSocketConfiguration.path(stateURL: state, environment: ["PRIME_FLEET_STATE": "/a/%00/s.json"]) == "/a/%00/control.sock")
        #expect(ControlSocketConfiguration.path(stateURL: state, environment: ["PRIME_FLEET_STATE": "~/bad", "PRIME_FLEET_CONTROL_SOCKET": "/tmp/other.sock"]) == "/tmp/other.sock")
        for invalid in ["relative/sock", "~/sock", "/tmp/../sock", "/tmp/./sock", "/tmp//sock", "/tmp/sock/", "/tmp/raw\u{0000}sock"] {
            #expect(ControlSocketConfiguration.path(stateURL: state, environment: ["PRIME_FLEET_CONTROL_SOCKET": invalid]) == nil)
            #expect(ControlSocketConfiguration.path(stateURL: state, environment: ["PRIME_FLEET_STATE": invalid]) == nil)
        }
    }

    private func cliStatus(state: String) async throws -> [String: Any] {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/fleetctl")
        let data = try await Task.detached {
            let pipe = Pipe()
            let cli = Process()
            cli.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            cli.arguments = [script.path, "status"]
            // No inherited real app socket overrides may enter this test.
            cli.environment = ["PRIME_FLEET_STATE": state]
            cli.standardOutput = pipe
            try cli.run()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            cli.waitUntilExit()
            try #require(cli.terminationStatus == 0)
            return output
        }.value
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
