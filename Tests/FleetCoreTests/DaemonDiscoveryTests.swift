import Foundation
import Testing
@testable import FleetCore

// DaemonDiscovery's CLI resolution for GUI launches (#34): an app launched
// from Finder or the Dock inherits PATH=/usr/bin:/bin:/usr/sbin:/sbin, which
// never contains the CLI, so discovery must also find it in the fallback
// install directories, hand the extended PATH to the child process, and fail
// with a clear error instead of an empty roster. All CLIs here are fake bash
// scripts in temp directories; no real CLI or daemon is ever contacted.

private func makeTempHome() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("pf-disc-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Write a fake `prime-agent` into `<home>/.local/bin`. `statusLine` is the
/// shell line it runs for any arguments, so tests can report a fixed socket
/// path or the child process's `$PATH`.
private func makeFakeCLI(home: URL, statusLine: String) throws -> URL {
    let bin = home.appendingPathComponent(".local/bin", isDirectory: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    let cli = bin.appendingPathComponent("prime-agent")
    let script = """
    #!/bin/bash
    \(statusLine)
    """
    try Data(script.utf8).write(to: cli)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
    return cli
}

/// The environment a Finder/Dock launch inherits (minimal GUI PATH).
private func guiEnvironment(home: URL) -> [String: String] {
    ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home.path]
}

@Test func discoveryFindsCLIInUsersLocalBinUnderGUIPath() throws {
    let home = makeTempHome()
    let socketPath = "/tmp/pf-disc-\(UUID().uuidString.prefix(8)).sock"
    _ = try makeFakeCLI(home: home, statusLine: "echo '[{\"isDefault\": true, \"socketPath\": \"\(socketPath)\"}]'")

    let found = try DaemonDiscovery.socketPath(
        cliPath: "prime-agent",
        homeDirectory: home,
        environment: guiEnvironment(home: home)
    )
    #expect(found == socketPath)
}

@Test func discoveryFindsCLIOnTheProcessPath() throws {
    let home = makeTempHome()
    let bin = home.appendingPathComponent("custom-bin", isDirectory: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    let cli = bin.appendingPathComponent("prime-agent")
    try Data("#!/bin/bash\necho '{\"socketPath\": \"/tmp/pf-disc-path.sock\"}'\n".utf8).write(to: cli)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)

    let found = try DaemonDiscovery.socketPath(
        cliPath: "prime-agent",
        homeDirectory: home,
        environment: ["PATH": "/usr/bin:\(bin.path)", "HOME": home.path]
    )
    #expect(found == "/tmp/pf-disc-path.sock")
}

@Test func explicitCLIPathIsRunVerbatimUnderGUIPath() throws {
    // A `$PRIME_FLEET_CLI`-style absolute path works even though it is on no PATH.
    let home = makeTempHome()
    let cli = try makeFakeCLI(home: home, statusLine: "echo '{\"socketPath\": \"/tmp/pf-disc-explicit.sock\"}'")

    let found = try DaemonDiscovery.socketPath(
        cliPath: cli.path,
        homeDirectory: home,
        environment: guiEnvironment(home: home)
    )
    #expect(found == "/tmp/pf-disc-explicit.sock")
}

@Test func childProcessReceivesTheExtendedPath() throws {
    // The fake CLI reports the PATH it was spawned with as its "socket path".
    let home = makeTempHome()
    _ = try makeFakeCLI(home: home, statusLine: #"echo '[{"isDefault": true, "socketPath": "'"$PATH"'"}]'"#)

    let childPath = try DaemonDiscovery.socketPath(
        cliPath: "prime-agent",
        homeDirectory: home,
        environment: guiEnvironment(home: home)
    )
    // Process PATH first, then the fallback directories.
    #expect(childPath.hasPrefix("/usr/bin:/bin:/usr/sbin:/sbin:"))
    #expect(childPath.contains(home.appendingPathComponent(".local/bin").path))
    #expect(childPath.contains("/opt/homebrew/bin"))
    #expect(childPath.contains("/usr/local/bin"))
}

@Test func searchDirectoriesAppendFallbacksAndDeduplicate() {
    let home = URL(fileURLWithPath: "/tmp/pf-disc-fake-home")
    let localBin = home.appendingPathComponent(".local/bin").path
    let directories = DaemonDiscovery.searchDirectories(
        homeDirectory: home,
        environment: ["PATH": "/usr/bin:\(localBin)"]
    )
    #expect(directories == ["/usr/bin", localBin, "/opt/homebrew/bin", "/usr/local/bin"])
}

@Test func discoveryThrowsClearErrorWhenCLIMissingEverywhere() throws {
    // Use a unique bare name so a host's installed CLI is never run.
    let home = makeTempHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let missing = "fake-agent-missing-\(UUID().uuidString)"
    do {
        _ = try DaemonDiscovery.statusReport(
            cliPath: missing,
            homeDirectory: home,
            environment: guiEnvironment(home: home)
        )
        Issue.record("expected cliNotFound error")
    } catch let error as DaemonDiscovery.DiscoveryError {
        guard case let .cliNotFound(requested) = error else {
            Issue.record("unexpected error: \(error)")
            return
        }
        #expect(requested == missing)
        #expect(String(describing: error).contains("prime-agent CLI not found"))
        #expect(String(describing: error).contains("PRIME_FLEET_CLI"))
    } catch {
        Issue.record("unexpected error: \(error)")
    }
}

@Test func relativeCLIOverrideResolvesAgainstTheHomeDirectory() throws {
    // A `$PRIME_FLEET_CLI` value with a separator but no leading slash must
    // not resolve against the process working directory (arbitrary for an
    // app launched from Finder); it resolves against the home directory.
    let home = makeTempHome()
    let bin = home.appendingPathComponent("tools", isDirectory: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    let cli = bin.appendingPathComponent("fake-agent")
    try Data("#!/bin/bash\necho '[]'\n".utf8).write(to: cli)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)

    let resolved = DaemonDiscovery.resolveCLI(
        cliPath: "tools/fake-agent",
        homeDirectory: home,
        environment: guiEnvironment(home: home)
    )
    #expect(resolved == cli.path)

    // Nothing at that home-relative path: not found.
    #expect(
        DaemonDiscovery.resolveCLI(
            cliPath: "nowhere/fake-agent",
            homeDirectory: home,
            environment: guiEnvironment(home: home)
        ) == nil
    )
}

@Test func nonExecutableCLIPathIsReportedAsNotFound() throws {
    let home = makeTempHome()
    let missing = home.appendingPathComponent("nowhere/prime-agent").path
    #expect(DaemonDiscovery.resolveCLI(cliPath: missing, homeDirectory: home, environment: guiEnvironment(home: home)) == nil)
    do {
        _ = try DaemonDiscovery.statusReport(cliPath: missing, homeDirectory: home, environment: guiEnvironment(home: home))
        Issue.record("expected cliNotFound error")
    } catch let error as DaemonDiscovery.DiscoveryError {
        guard case .cliNotFound = error else {
            Issue.record("unexpected error: \(error)")
            return
        }
    } catch {
        Issue.record("unexpected error: \(error)")
    }
}


@Test func discoveryReportsTheTimeoutAndUsesTheTimeoutMetricOutcome() throws {
    let home = makeTempHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let executable = try makeFakeCLI(home: home, statusLine: "exit 99")
    var runner = ChildProcessRunner()
    // Deliver the deadline before the owner starts, without running even the
    // fake CLI or waiting ten seconds of wall time.
    runner.clock.schedule = { _, expire in expire() }
    runner.calls.spawn = { _, _, _ in
        Issue.record("must not spawn after the deadline")
        return .failure(.system(EIO))
    }

    do {
        _ = try DaemonDiscovery.runStatusReport(
            cliPath: executable.path, homeDirectory: home,
            environment: guiEnvironment(home: home), runner: runner
        )
        Issue.record("expected timedOut error")
    } catch let error as DaemonDiscovery.DiscoveryError {
        guard case .timedOut = error else {
            Issue.record("unexpected error: \(error)")
            return
        }
        #expect(error.description == "prime-agent status --json did not finish within 10 s")
        #expect(DaemonDiscovery.outcome(for: error) == .timeout)
    }
}

@Test func discoveryRejectsOversizedOutputBeforeParsing() throws {
    let home = makeTempHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let executable = try makeFakeCLI(home: home, statusLine: """
        /bin/dd if=/dev/zero bs=1024 count=768 2>/dev/null
        exec /bin/dd if=/dev/zero bs=1024 count=768 >&2
        """)

    do {
        _ = try DaemonDiscovery.statusReport(
            cliPath: executable.path, homeDirectory: home, environment: guiEnvironment(home: home)
        )
        Issue.record("expected oversized output error")
    } catch let error as DaemonDiscovery.DiscoveryError {
        guard case let .badReport(reason) = error else {
            Issue.record("unexpected error: \(error)")
            return
        }
        #expect(reason.contains("combined output"))
        #expect(DaemonDiscovery.outcome(for: error) == .badReport)
    }
}

@Test(arguments: ["printf 'fake status error\\n' >&2; exit 7", "kill -TERM $$"])
func discoveryMapsNonzeroOrSignalExitToCLIFailure(statusLine: String) throws {
    let home = makeTempHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let executable = try makeFakeCLI(home: home, statusLine: statusLine)
    do {
        _ = try DaemonDiscovery.statusReport(
            cliPath: executable.path, homeDirectory: home, environment: guiEnvironment(home: home)
        )
        Issue.record("expected cliFailed error")
    } catch let error as DaemonDiscovery.DiscoveryError {
        guard case .cliFailed = error else {
            Issue.record("unexpected error: \(error)")
            return
        }
        #expect(DaemonDiscovery.outcome(for: error) == .cliFailed)
    }
}
