import Darwin
import XCTest
@testable import PortlyDaemon

final class ProcessControlTests: XCTestCase {
    func testDockerInspectFindsContainerPublishingExactHostPort() throws {
        let data = Data(
            """
            [{
              "Id": "abc123",
              "Name": "/lumail-dev-serverless-redis-http-1",
              "Config": {"Labels": {
                "com.docker.compose.project": "lumail-dev",
                "com.docker.compose.service": "serverless-redis-http"
              }},
              "NetworkSettings": {"Ports": {
                "80/tcp": [{"HostIp": "127.0.0.1", "HostPort": "8079"}]
              }}
            }]
            """.utf8
        )

        let container = try DockerPortInspector.parseInspectResponse(data, publishing: 8079)

        XCTAssertEqual(container?.id, "abc123")
        XCTAssertEqual(container?.name, "lumail-dev-serverless-redis-http-1")
        XCTAssertEqual(container?.composeProject, "lumail-dev")
        XCTAssertEqual(container?.composeService, "serverless-redis-http")
        XCTAssertNil(try DockerPortInspector.parseInspectResponse(data, publishing: 8080))
    }

}

/// The PTY a server runs in: a real terminal, controlling its own session,
/// with output and exit code delivered, and a group that dies as one.
final class PTYProcessTests: XCTestCase {
    private final class Capture {
        private let lock = NSLock()
        private var bytes: [UInt8] = []
        private var status: Int32??

        func append(_ slice: ArraySlice<UInt8>) {
            lock.lock()
            bytes.append(contentsOf: slice)
            lock.unlock()
        }

        func finish(_ value: Int32?) {
            lock.lock()
            status = .some(value)
            lock.unlock()
        }

        var text: String {
            lock.lock()
            defer { lock.unlock() }
            return String(decoding: bytes, as: UTF8.self)
        }

        var exitStatus: Int32?? {
            lock.lock()
            defer { lock.unlock() }
            return status
        }
    }

    override func setUp() {
        TestSupport.useBuiltTrampoline()
    }

    private func run(_ script: String, environment: [String] = ["PATH=/usr/bin:/bin"]) throws -> (Capture, PTYProcess) {
        let capture = Capture()
        let process = try PTYProcess.launch(
            executable: "/bin/sh",
            arguments: ["-c", script],
            environment: environment,
            directory: NSTemporaryDirectory(),
            rows: 30,
            columns: 100,
            onOutput: capture.append,
            onExit: { _, status in capture.finish(status) }
        )
        return (capture, process)
    }

    private func waitForExit(_ capture: Capture, timeout: TimeInterval = 10) -> Int32? {
        let deadline = Date().addingTimeInterval(timeout)
        while capture.exitStatus == nil, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard let status = capture.exitStatus else {
            XCTFail("the process did not exit within \(timeout)s")
            return nil
        }
        return status
    }

    func testChildGetsAControllingTerminalOfTheRequestedSize() throws {
        let (capture, _) = try run(
            "test -t 1 && echo stdout-is-a-tty; (exec 3</dev/tty) 2>/dev/null && echo has-controlling-tty; stty size; pwd"
        )
        let status = waitForExit(capture)

        XCTAssertEqual(ServerRuntime.normalizedProcessExitCode(status), 0)
        XCTAssertTrue(capture.text.contains("stdout-is-a-tty"))
        XCTAssertTrue(capture.text.contains("has-controlling-tty"))
        XCTAssertTrue(capture.text.contains("30 100"))
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().path
        XCTAssertTrue(capture.text.contains(directory), capture.text)
    }

    /// zsh opens its terminal with O_NOCTTY, so it never takes one by itself:
    /// a server run through `zsh -l -c` has one only thanks to the trampoline.
    func testZshGetsTheControllingTerminalToo() throws {
        let capture = Capture()
        _ = try PTYProcess.launch(
            executable: "/bin/zsh",
            arguments: ["-f", "-c", "(exec 3</dev/tty) 2>/dev/null && echo has-controlling-tty"],
            environment: ["PATH=/usr/bin:/bin"],
            directory: NSTemporaryDirectory(),
            rows: 30,
            columns: 100,
            onOutput: capture.append,
            onExit: { _, status in capture.finish(status) }
        )
        _ = waitForExit(capture)
        XCTAssertTrue(capture.text.contains("has-controlling-tty"), capture.text)
    }

    func testAMissingExecutableExitsWith127AndSaysWhy() throws {
        let capture = Capture()
        _ = try PTYProcess.launch(
            executable: "/nonexistent/shell",
            arguments: [],
            environment: [],
            directory: NSTemporaryDirectory(),
            rows: 30,
            columns: 100,
            onOutput: capture.append,
            onExit: { _, status in capture.finish(status) }
        )
        let status = waitForExit(capture)
        XCTAssertEqual(ServerRuntime.normalizedProcessExitCode(status), 127)
        XCTAssertTrue(capture.text.contains("cannot run /nonexistent/shell"), capture.text)
    }

    func testExitCodeAndLastOutputArriveTogether() throws {
        let (capture, _) = try run("printf 'last words'; exit 7")
        let status = waitForExit(capture)

        XCTAssertEqual(ServerRuntime.normalizedProcessExitCode(status), 7)
        XCTAssertTrue(capture.text.contains("last words"))
    }

    func testOnlyTheGivenEnvironmentReachesTheChild() throws {
        setenv("PORTLY_TEST_LEAK", "leaked", 1)
        defer { unsetenv("PORTLY_TEST_LEAK") }
        let (capture, _) = try run("echo \"[$PORTLY_TEST_LEAK][$GREETING]\"", environment: ["GREETING=hello"])
        _ = waitForExit(capture)

        XCTAssertTrue(capture.text.contains("[][hello]"), capture.text)
    }

    /// The daemon ignores SIGHUP; a server must not inherit that.
    func testIgnoredSignalsAreResetForTheChild() throws {
        let previous = signal(SIGHUP, SIG_IGN)
        defer { signal(SIGHUP, previous) }
        let (capture, _) = try run("kill -HUP $$; echo survived")
        let status = waitForExit(capture)

        XCTAssertEqual(ServerRuntime.normalizedProcessExitCode(status), 128 + SIGHUP)
        XCTAssertFalse(capture.text.contains("survived"))
    }

    func testTheWholeGroupStopsTogether() throws {
        let (capture, process) = try run("sleep 30 & sleep 30 & wait")
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(ProcessGroup.isAlive(process.pid))

        ProcessGroup.signal(process.pid, SIGTERM)
        _ = waitForExit(capture)
        let deadline = Date().addingTimeInterval(5)
        while ProcessGroup.isAlive(process.pid), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertFalse(ProcessGroup.isAlive(process.pid), "a background child survived its group's SIGTERM")
    }

    func testAMissingDirectoryIsALaunchError() {
        XCTAssertThrowsError(try PTYProcess.launch(
            executable: "/bin/sh",
            arguments: ["-c", "true"],
            environment: [],
            directory: "/nonexistent/portly-test",
            rows: 30,
            columns: 100,
            onOutput: { _ in },
            onExit: { _, _ in }
        ))
    }
}
