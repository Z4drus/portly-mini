@testable import PortlyDaemon
import PortlyCore
import XCTest

final class CoreModelTests: XCTestCase {
    func testServerConfigDecodesOlderPayloadWithoutActions() throws {
        let payload = Data(#"{"name":"web","command":"pnpm dev"}"#.utf8)

        let server = try PortlyAPI.decoder().decode(ServerConfig.self, from: payload)

        XCTAssertTrue(server.actions.isEmpty)
    }

    func testServerActionsRoundTripThroughConfig() throws {
        let server = ServerConfig(
            name: "web",
            command: "pnpm dev",
            actions: [ServerAction(name: "clear-cache", command: "trash .next/cache")]
        )

        let data = try PortlyAPI.encoder().encode(server)
        let decoded = try PortlyAPI.decoder().decode(ServerConfig.self, from: data)

        XCTAssertEqual(decoded.actions, server.actions)
    }

    /// Older Portly apps answer without `temporaryJobs` (and some with a
    /// retired `temporaryServers` array); the CLI keeps decoding their status.
    func testPortlyStatusDecodesOlderPayloads() throws {
        let payload = Data(#"{"version":"0.1.10","apiPort":7737,"projects":[],"temporaryServers":[]}"#.utf8)

        let status = try PortlyAPI.decoder().decode(PortlyStatus.self, from: payload)

        XCTAssertTrue(status.projects.isEmpty)
        XCTAssertTrue(status.temporaryJobs.isEmpty)
        XCTAssertEqual(status.apiPort, 7737)
    }

    func testTemporaryTimeoutParsesFriendlyDurations() {
        XCTAssertEqual(TemporaryTimeout.parse("45"), 45)
        XCTAssertEqual(TemporaryTimeout.parse("30s"), 30)
        XCTAssertEqual(TemporaryTimeout.parse("1.5m"), 90)
        XCTAssertEqual(TemporaryTimeout.parse("2h"), 7_200)
        XCTAssertNil(TemporaryTimeout.parse("0"))
        XCTAssertNil(TemporaryTimeout.parse("forever"))
        XCTAssertNil(TemporaryTimeout.parse("8d"))
        XCTAssertEqual(TemporaryTimeout.display(90), "90s")
        XCTAssertEqual(TemporaryTimeout.display(1_800), "30m")
        XCTAssertEqual(TemporaryTimeout.display(7_200), "2h")
    }

    func testTemporaryJobMapsItsOutcomeToAShellExitCode() throws {
        // Whole seconds: the wire format is ISO 8601 without fractions.
        let moment = Date(timeIntervalSince1970: 1_800_000_000)
        let base = TemporaryJobStatus(
            id: "tmp_test", name: "build", command: "pnpm run build", directory: "/tmp",
            state: .succeeded, pid: nil, startedAt: moment, finishedAt: moment.addingTimeInterval(12),
            timeoutSeconds: 60, deadline: moment.addingTimeInterval(60), exitCode: 0, error: nil
        )
        XCTAssertEqual(base.elapsedSeconds, 12)
        XCTAssertEqual(base.processExitCode, 0)

        var failed = base
        failed.state = .failed
        failed.exitCode = 7
        XCTAssertEqual(failed.processExitCode, 7)

        var timedOut = base
        timedOut.state = .timedOut
        timedOut.exitCode = nil
        XCTAssertEqual(timedOut.processExitCode, 124)

        var stopped = base
        stopped.state = .stopped
        XCTAssertEqual(stopped.processExitCode, 130)
        XCTAssertTrue(stopped.state.isFinished)
        XCTAssertFalse(TemporaryJobState.running.isFinished)

        // The wire format round-trips, port and URL included.
        var preview = base
        preview.port = 4173
        preview.url = "http://localhost:4173"
        let decoded = try PortlyAPI.decoder().decode(TemporaryJobStatus.self, from: PortlyAPI.encoder().encode(preview))
        XCTAssertEqual(decoded, preview)
    }

    func testRawWaitStatusIsNormalizedBeforeExposingExitCode() {
        XCTAssertEqual(ServerRuntime.normalizedProcessExitCode(0), 0)
        XCTAssertEqual(ServerRuntime.normalizedProcessExitCode(7 << 8), 7)
        XCTAssertEqual(ServerRuntime.normalizedProcessExitCode(15), 143)
        XCTAssertNil(ServerRuntime.normalizedProcessExitCode(nil))
    }

    /// A config written by the Portly app, with the keys only its interface
    /// used, loads with every project and server intact.
    func testLegacyAppConfigLoadsWithoutLoss() throws {
        let payload = Data(#"""
        {
          "apiPort": 7737, "version": 1, "healthIntervalSeconds": 15,
          "projects": [{
            "id": "prj_1", "name": "Shop", "root": "/tmp/shop",
            "icon": "shopping/box-2", "color": "#0A84FF",
            "memoryLimitMode": "custom", "memoryLimitBytes": 4294967296,
            "servers": [{
              "id": "srv_1", "name": "web", "command": "pnpm run dev", "port": 3000,
              "directory": "apps/web", "env": {"NODE_ENV": "development"},
              "healthURL": "/api/health", "autoRestart": false,
              "actions": [{"name": "clear-cache", "command": "rm -rf .next/cache"}]
            }]
          }]
        }
        """#.utf8)

        let config = try PortlyAPI.decoder().decode(PortlyConfig.self, from: payload)

        XCTAssertEqual(config.healthIntervalSeconds, 15)
        XCTAssertEqual(config.maxRunHours, 24)
        XCTAssertEqual(config.expiryCleanup, [".next"])
        let project = try XCTUnwrap(config.projects.first)
        XCTAssertEqual(project.id, "prj_1")
        XCTAssertEqual(project.memoryLimitMode, .custom)
        XCTAssertEqual(project.memoryLimitBytes, 4_294_967_296)
        let server = try XCTUnwrap(project.servers.first)
        XCTAssertEqual(server.id, "srv_1")
        XCTAssertEqual(server.port, 3000)
        XCTAssertEqual(server.directory, "apps/web")
        XCTAssertEqual(server.env, ["NODE_ENV": "development"])
        XCTAssertEqual(server.healthURL, "/api/health")
        XCTAssertFalse(server.autoRestart)
        XCTAssertEqual(server.actions, [ServerAction(name: "clear-cache", command: "rm -rf .next/cache")])
    }

    func testRunLimitKeysRoundTrip() throws {
        var config = PortlyConfig()
        config.maxRunHours = 0.5
        config.expiryCleanup = [".next", ".turbo"]

        let decoded = try PortlyAPI.decoder().decode(PortlyConfig.self, from: PortlyAPI.encoder().encode(config))

        XCTAssertEqual(decoded.maxRunHours, 0.5)
        XCTAssertEqual(decoded.expiryCleanup, [".next", ".turbo"])
    }

    /// The new status fields are optional both ways: an older daemon's
    /// answer decodes, and so does a project status from the Portly app.
    func testStatusDecodesWithAndWithoutRunLimitFields() throws {
        let older = Data(#"""
        {"id":"srv_1","name":"web","projectID":"prj_1","projectName":"Shop","command":"pnpm dev",
         "directory":"/tmp","state":"running","restartCount":0,"healthy":true}
        """#.utf8)
        let server = try PortlyAPI.decoder().decode(ServerStatus.self, from: older)
        XCTAssertNil(server.stopsAt)
        XCTAssertNil(server.stopReason)

        let project = Data(#"""
        {"id":"prj_1","name":"Shop","icon":"shopping/box-2","color":"#0A84FF","root":"/tmp","servers":[]}
        """#.utf8)
        XCTAssertEqual(try PortlyAPI.decoder().decode(ProjectStatus.self, from: project).name, "Shop")

        var stopped = server
        stopped.state = .stopped
        stopped.stopsAt = Date(timeIntervalSince1970: 1_800_000_000)
        stopped.stopReason = "stopped after 24h, .next removed"
        let roundTrip = try PortlyAPI.decoder().decode(ServerStatus.self, from: PortlyAPI.encoder().encode(stopped))
        XCTAssertEqual(roundTrip, stopped)
    }
}
