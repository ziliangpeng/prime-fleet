import FleetCore
import Foundation
import Testing
@testable import PrimeFleet

@MainActor private final class StartupControlFacts: ControlAppFacts {
    let controlBuildCommit: String? = nil
    let controlFrontmost = false
    let controlOpenDialog: String? = nil
}

private struct NoSessions: SessionLister {
    func listSessions() async throws -> [DaemonSessionInfo] { [] }
}

private struct NoAttach: SessionAttacher {
    func attach(activeSessionId: String, resumeCursor: ResumeCursor?,
                onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
                onDisconnect: @escaping @Sendable () -> Void) async throws -> AttachResult {
        Issue.record("startup-policy test unexpectedly attached")
        throw CancellationError()
    }
}

@MainActor struct ControlStartupTests {
    @Test(arguments: [(false, nil as Bool?), (false, false), (false, true), (true, false)])
    func runtimeHonorsIsolatedPreferenceAndDemo(_ fixture: (Bool, Bool?)) async throws {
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
        let vm = FleetViewModel(store: StateStore(url: state),
                                rosterService: RosterService(fleetFile: FleetFile(agentDirectory: dir), lister: NoSessions()),
                                attacher: NoAttach(), isDemoMode: demo)
        let facts = StartupControlFacts()
        let control = AppControlRuntime(viewModel: vm, app: facts, stateURL: state, defaults: defaults, environment: [:])
        let socket = dir.appendingPathComponent("control.sock").path
        if let control {
            defer { control.stop() }
            control.start()
            control.start()
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !FileManager.default.fileExists(atPath: socket) {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(10))
            }
            let json = try await cliStatus(state: state.path)
            #expect(json["mode"] as? String == (demo ? "demo" : "real"))
            #expect(json["buildCommit"] is NSNull)
            #expect((json["permission"] as? [String: Any])?["state"] as? String == (demo ? "demo" : "readOnly"))
            control.stop()
            #expect(!FileManager.default.fileExists(atPath: socket))
            #expect(FileManager.default.fileExists(atPath: socket + ".lock"))
        } else {
            #expect(!FileManager.default.fileExists(atPath: socket))
            #expect(!FileManager.default.fileExists(atPath: socket + ".lock"))
        }
        #expect((control != nil) == (demo || enabled == true))
    }

    @Test func socketPathFollowsActualStateUnlessExplicitlyOverridden() {
        let state = URL(fileURLWithPath: "/tmp/where/state.json")
        #expect(ControlSocketConfiguration.path(stateURL: state, environment: ["PRIME_FLEET_ROOT": "/elsewhere"]) == "/tmp/where/control.sock")
        #expect(ControlSocketConfiguration.path(stateURL: state, environment: ["PRIME_FLEET_CONTROL_SOCKET": "/tmp/other.sock"]) == "/tmp/other.sock")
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
