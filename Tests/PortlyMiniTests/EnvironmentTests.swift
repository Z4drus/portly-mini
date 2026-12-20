import Foundation
import PortlyCore
import XCTest
@testable import PortlyDaemon

final class ChildEnvironmentTests: XCTestCase {
    func testInheritedAgentMarkersAreDropped() {
        let env = ChildEnvironment.sanitized([
            "PATH": "/usr/bin",
            "CLAUDE_CODE_CHILD_SESSION": "1",
            "CLAUDECODE": "1",
            "CODEX_SANDBOX": "1",
            "TERM_SESSION_ID": "x",
            "HOME": "/Users/x",
        ])
        XCTAssertEqual(Set(env.keys), ["PATH", "HOME"])
    }

    func testBaseHasATerminalTheLoginPathAndNoNoColor() {
        let env = ChildEnvironment.base(from: ["HOME": "/Users/x", "NO_COLOR": "1", "TMUX": "/tmp/tmux"])
        XCTAssertNil(env["NO_COLOR"])
        XCTAssertNil(env["TMUX"])
        XCTAssertEqual(env["TERM"], "xterm-256color")
        XCTAssertEqual(env["PORTLY"], "1")
        XCTAssertEqual(env["LANG"], "en_US.UTF-8")
        XCTAssertTrue(env["PATH"]?.contains("/usr/bin") ?? false)
    }

    /// The daemon keeps only these from whoever started it.
    func testDaemonEnvironmentIsReducedToLoginVariables() {
        let env = DaemonLauncher.environment(
            from: ["HOME": "/Users/x", "PATH": "/bin", "CLAUDECODE": "1", "NODE_OPTIONS": "--inspect", "LANG": "fr_CH.UTF-8"],
            configDirectoryOverride: nil
        )
        XCTAssertEqual(env, ["HOME": "/Users/x", "PATH": "/bin", "LANG": "fr_CH.UTF-8"])

        let isolated = DaemonLauncher.environment(
            from: ["HOME": "/Users/x"],
            configDirectoryOverride: URL(fileURLWithPath: "/tmp/portly-cfg")
        )
        XCTAssertEqual(isolated[PortlyPaths.configDirectoryVariable], "/tmp/portly-cfg")
    }

    func testDaemonIsFoundBesideTheRealCLIOrWherePORTLYDSays() {
        let cli = URL(fileURLWithPath: "/opt/portly/bin/portly")
        XCTAssertEqual(
            DaemonLauncher.daemonExecutable(environment: [:], currentExecutable: cli)?.path,
            "/opt/portly/bin/portlyd"
        )
        XCTAssertEqual(
            DaemonLauncher.daemonExecutable(environment: ["PORTLYD": "/custom/portlyd"], currentExecutable: cli)?.path,
            "/custom/portlyd"
        )
        XCTAssertNotNil(DaemonLauncher.runningExecutable())
    }

    func testConfigDirectoryFollowsTheEnvironment() {
        let previous = getenv(PortlyPaths.configDirectoryVariable).map { String(cString: $0) }
        defer {
            if let previous { setenv(PortlyPaths.configDirectoryVariable, previous, 1) } else { unsetenv(PortlyPaths.configDirectoryVariable) }
        }
        setenv(PortlyPaths.configDirectoryVariable, "/tmp/portly-isolated", 1)
        XCTAssertEqual(PortlyPaths.configFile.path, "/tmp/portly-isolated/config.json")
        XCTAssertEqual(PortlyPaths.daemonLockFile.path, "/tmp/portly-isolated/portlyd.lock")
        XCTAssertEqual(PortlyPaths.daemonLogFile.path, "/tmp/portly-isolated/logs/portlyd.log")

        unsetenv(PortlyPaths.configDirectoryVariable)
        XCTAssertTrue(PortlyPaths.configDirectory.path.hasSuffix("/.config/portly"))
    }
}

final class LoginEnvironmentTests: XCTestCase {
    func testMergedPathKeepsShellOrderAndDeduplicates() {
        let merged = LoginEnvironment.merged(shellPath: "/opt/homebrew/bin:/usr/bin:/custom", home: "/Users/x")
        let parts = merged.split(separator: ":").map(String.init)
        XCTAssertEqual(Array(parts.prefix(3)), ["/opt/homebrew/bin", "/usr/bin", "/custom"])
        XCTAssertEqual(parts.filter { $0 == "/usr/bin" }.count, 1)
        XCTAssertTrue(parts.contains("/Users/x/Library/pnpm"))
        XCTAssertTrue(parts.contains("/sbin"))
    }

    func testShellPathIsResolvedFromTheLoginShell() {
        let path = LoginEnvironment.queryShellPath(timeout: 10)
        XCTAssertNotNil(path)
        XCTAssertTrue(path?.contains("/usr/bin") ?? false)
    }

    func testAProgramInItsOwnSessionIsReadAndBounded() {
        let environment = ["PATH": "/usr/bin:/bin", "GREETING": "bonjour"]
        let printed = LoginEnvironment.outputInOwnSession(
            executable: "/bin/sh", arguments: ["-c", "printf '%s' \"$GREETING\"; echo ignored >&2"],
            environment: environment, timeout: 5
        )
        XCTAssertEqual(printed.map { String(decoding: $0, as: UTF8.self) }, "bonjour")

        // One that never ends is ended at the deadline, with what it said.
        let started = Date()
        let stuck = LoginEnvironment.outputInOwnSession(
            executable: "/bin/sh", arguments: ["-c", "echo before; sleep 30"], environment: environment, timeout: 0.5
        )
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(stuck.map { String(decoding: $0, as: UTF8.self) }, "before\n")

        XCTAssertNil(LoginEnvironment.outputInOwnSession(executable: "/nonexistent/shell", arguments: [], environment: [:], timeout: 1))
    }

    func testMultishellEntriesResolveToTheirInstallation() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("portly-fnm-\(UUID().uuidString)")
        let installation = base.appendingPathComponent("node-versions/v22/installation/bin")
        let multishell = base.appendingPathComponent("fnm_multishells/123_456")
        try FileManager.default.createDirectory(at: installation, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: multishell.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: multishell, withDestinationURL: installation.deletingLastPathComponent())
        defer { try? FileManager.default.removeItem(at: base) }

        let stable = LoginEnvironment.stabilised(multishell.appendingPathComponent("bin").path)
        XCTAssertEqual(URL(fileURLWithPath: stable).resolvingSymlinksInPath().path, installation.resolvingSymlinksInPath().path)
        XCTAssertFalse(stable.contains("fnm_multishells"))
        XCTAssertEqual(LoginEnvironment.stabilised("/usr/bin"), "/usr/bin")
    }
}

final class PortFallbackTests: XCTestCase {
    func testNextFreePortSkipsListenersAndReservedPorts() {
        let busy: Set<Int> = [3001, 3002]
        let next = ServerRuntime.nextFreePort(after: 3000, reserved: [3003]) { busy.contains($0) }
        XCTAssertEqual(next, 3004)
        XCTAssertNil(ServerRuntime.nextFreePort(after: 65_535, reserved: []) { _ in false })
    }

    func testRewritingPortTouchesOnlyExplicitPortFlags() {
        XCTAssertEqual(ServerRuntime.rewritingPort(in: "next dev -p 3000", from: 3000, to: 3001), "next dev -p 3001")
        XCTAssertEqual(ServerRuntime.rewritingPort(in: "vite --port=3000 --host", from: 3000, to: 3002), "vite --port=3002 --host")
        XCTAssertEqual(ServerRuntime.rewritingPort(in: "PORT=3000 bun run dev", from: 3000, to: 3001), "PORT=3001 bun run dev")
        XCTAssertEqual(ServerRuntime.rewritingPort(in: "pnpm dev", from: 3000, to: 3001), "pnpm dev")
        XCTAssertEqual(ServerRuntime.rewritingPort(in: "serve -p 30000", from: 3000, to: 3001), "serve -p 30000")
        XCTAssertEqual(ServerRuntime.rewritingPort(in: "open http://localhost:3000/admin", from: 3000, to: 3001), "open http://localhost:3001/admin")
    }

    func testConfigDefaultsAutoPortOnForOlderFiles() throws {
        let json = #"{"projects":[]}"#.data(using: .utf8)!
        let config = try JSONDecoder().decode(PortlyConfig.self, from: json)
        XCTAssertTrue(config.autoSelectFreePort)
    }
}
