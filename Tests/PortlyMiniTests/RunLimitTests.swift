import Darwin
import Foundation
import PortlyCore
import XCTest
@testable import PortlyDaemon

final class RunLimitTests: XCTestCase {
    func testDeadlineAndItsWording() {
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(RunLimit.deadline(clockStartedAt: start, maxRunHours: 24), start.addingTimeInterval(86_400))
        XCTAssertNil(RunLimit.deadline(clockStartedAt: start, maxRunHours: 0), "0 turns the rule off")

        XCTAssertEqual(RunLimit.describe(hours: 24), "24h")
        XCTAssertEqual(RunLimit.describe(hours: 1.5), "90m")
        XCTAssertEqual(RunLimit.describe(hours: 0.001), "4s")

        XCTAssertEqual(RunLimit.remaining(3 * 3_600 + 12 * 60 + 59), "3h12")
        XCTAssertEqual(RunLimit.remaining(3_600 + 5 * 60), "1h05")
        XCTAssertEqual(RunLimit.remaining(45 * 60), "45m")
        XCTAssertEqual(RunLimit.remaining(30), "30s")
        XCTAssertEqual(RunLimit.remaining(-5), "0s")
    }

    func testOnlyPlainFolderNamesQualifyForCleanup() {
        XCTAssertTrue(RunLimit.isValidCleanupName(".next"))
        XCTAssertTrue(RunLimit.isValidCleanupName("dist"))
        for bad in ["", ".", "..", "a/b", "/", "../.next"] {
            XCTAssertFalse(RunLimit.isValidCleanupName(bad), bad)
        }
    }
}

final class BuildCacheCleanupTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("portly-cleanup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testARealFolderIsRemovedAndMeasured() throws {
        let cache = directory.appendingPathComponent(".next/cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 100_000).write(to: cache.appendingPathComponent("chunk"))

        let outcome = BuildCacheCleanup.clean(directory: directory.path, names: [".next", ".turbo"], busy: nil)

        XCTAssertEqual(outcome.removed.map(\.name), [".next"])
        XCTAssertGreaterThanOrEqual(outcome.removed.first?.bytes ?? 0, 100_000)
        XCTAssertTrue(outcome.kept.isEmpty, "an absent folder is nothing to report")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".next").path))
    }

    func testASymbolicLinkAndItsTargetAreLeftAlone() throws {
        let target = directory.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: target.appendingPathComponent("file"))
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent(".next"), withDestinationURL: target)

        let outcome = BuildCacheCleanup.clean(directory: directory.path, names: [".next"], busy: nil)

        XCTAssertTrue(outcome.removed.isEmpty)
        XCTAssertEqual(outcome.kept, [BuildCacheCleanup.Kept(name: ".next", reason: "it is a symbolic link")])
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: directory.appendingPathComponent(".next").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.appendingPathComponent("file").path))
    }

    func testAFileOrABadNameOrABusyDirectoryKeepsEverything() throws {
        try Data().write(to: directory.appendingPathComponent(".next"))
        let file = BuildCacheCleanup.clean(directory: directory.path, names: [".next", "../outside"], busy: nil)
        XCTAssertEqual(file.kept.map(\.name), [".next", "../outside"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".next").path))

        try FileManager.default.removeItem(at: directory.appendingPathComponent(".next"))
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(".next"), withIntermediateDirectories: true)
        let busy = BuildCacheCleanup.clean(directory: directory.path, names: [".next"], busy: "web is running there")
        XCTAssertEqual(busy.kept, [BuildCacheCleanup.Kept(name: ".next", reason: "web is running there")])
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".next").path))
    }

    func testDirectoriesCompareThroughSymbolicLinks() throws {
        let link = directory.appendingPathComponent("link")
        let real = directory.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        XCTAssertEqual(BuildCacheCleanup.canonical(link.path), BuildCacheCleanup.canonical(real.path + "/"))
    }
}

/// The rule end to end on real processes, with the supervisor's clock moved
/// by hand instead of waiting a day.
final class RunLimitSupervisorTests: XCTestCase {
    private var sandbox: URL!
    private var root: URL!
    private var now = Date(timeIntervalSince1970: 1_900_000_000)
    private var previousConfigDirectory: String?
    private var supervisor: Supervisor?

    override func setUpWithError() throws {
        TestSupport.useBuiltTrampoline()
        sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("portly-runlimit-\(UUID().uuidString)", isDirectory: true)
        root = sandbox.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Nothing here may reach the real ~/.config/portly.
        previousConfigDirectory = getenv(PortlyPaths.configDirectoryVariable).map { String(cString: $0) }
        setenv(PortlyPaths.configDirectoryVariable, sandbox.appendingPathComponent("cfg").path, 1)
    }

    override func tearDownWithError() throws {
        if let supervisor {
            var done = false
            supervisor.terminateEverything(alsoWaitingFor: []) { done = true }
            waitUntil(timeout: 15) { done }
        }
        supervisor = nil
        if let previousConfigDirectory {
            setenv(PortlyPaths.configDirectoryVariable, previousConfigDirectory, 1)
        } else {
            unsetenv(PortlyPaths.configDirectoryVariable)
        }
        try? FileManager.default.removeItem(at: sandbox)
    }

    private func makeSupervisor(_ servers: [ServerConfig], cleanup: [String] = [".next"]) throws -> Supervisor {
        var config = PortlyConfig(projects: [Project(name: "app", root: root.path, servers: servers)])
        config.expiryCleanup = cleanup
        let url = sandbox.appendingPathComponent("cfg/config.json")
        try ConfigStore.write(config, to: url)
        let made = Supervisor(
            store: try ConfigStore(url: url),
            clock: { [unowned self] in self.now },
            logDirectory: sandbox.appendingPathComponent("logs")
        )
        supervisor = made
        return made
    }

    /// Spins the main run loop, where the supervisor does its work.
    private func waitUntil(timeout: TimeInterval = 20, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    func testAServerStopsAtTheLimitItsCacheGoesAndItStartsAgain() throws {
        let next = root.appendingPathComponent(".next/cache", isDirectory: true)
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 4_096).write(to: next.appendingPathComponent("chunk"))
        let elsewhere = sandbox.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: elsewhere)

        let supervisor = try makeSupervisor(
            [ServerConfig(id: "srv_web", name: "web", command: "sleep 60")],
            cleanup: [".next", "linked"]
        )
        let web = try XCTUnwrap(supervisor.resolveServer("web"))
        let started = now
        web.start()
        waitUntil { web.state == .running }
        XCTAssertEqual(web.state, .running)
        XCTAssertEqual(web.runClockStartedAt, started)
        XCTAssertEqual(web.status.stopsAt, started.addingTimeInterval(24 * 3_600))
        let group = try XCTUnwrap(web.pid)

        now = started.addingTimeInterval(23 * 3_600)
        supervisor.enforceRunLimit(now: now)
        XCTAssertTrue(web.isRunning, "a day is not over after 23 hours")

        now = started.addingTimeInterval(24 * 3_600 + 60)
        supervisor.enforceRunLimit(now: now)
        waitUntil { web.state == .stopped && !web.isCleaningBuildCache }

        XCTAssertEqual(web.state, .stopped)
        XCTAssertEqual(web.stopReason, "stopped after 24h, .next removed")
        XCTAssertEqual(web.status.stopReason, "stopped after 24h, .next removed")
        XCTAssertNil(web.status.stopsAt)
        XCTAssertFalse(ProcessGroup.isAlive(group), "the whole group is gone before the cache is touched")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".next").path))
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: root.appendingPathComponent("linked").path))
        let log = web.logTail(50).joined(separator: "\n")
        XCTAssertTrue(log.contains("ran 24h since its last start"), log)
        XCTAssertTrue(log.contains("removed .next"), log)
        XCTAssertTrue(log.contains("kept linked: it is a symbolic link"), log)

        // It does not come back on its own, and comes back when asked.
        waitUntil(timeout: 2) { web.isRunning }
        XCTAssertEqual(web.state, .stopped)
        web.start()
        waitUntil { web.state == .running }
        XCTAssertEqual(web.state, .running)
        XCTAssertNil(web.stopReason)
        XCTAssertEqual(web.runClockStartedAt, now)
    }

    func testOnlyAnExplicitStartOrRestartMovesTheClock() throws {
        // Fails once, then runs: the first exit is a crash Portly restarts.
        let command = "if [ -e crashed-once ]; then sleep 60; else touch crashed-once; exit 3; fi"
        let supervisor = try makeSupervisor([ServerConfig(id: "srv_api", name: "api", command: command)])
        let api = try XCTUnwrap(supervisor.resolveServer("api"))
        let started = now
        api.start()
        now = started.addingTimeInterval(3_600)
        waitUntil { api.restartCount == 1 && api.state == .running }
        XCTAssertEqual(api.restartCount, 1, "the crash was restarted")
        XCTAssertEqual(api.runClockStartedAt, started, "a crash restart keeps the clock")

        let crashedOnce = api.pid
        api.restartForMemoryLimit(projectFootprintBytes: 2, limitBytes: 1)
        waitUntil { api.state == .running && api.pid != crashedOnce }
        XCTAssertNotEqual(api.pid, crashedOnce, "the memory guard restarted it")
        XCTAssertEqual(api.runClockStartedAt, started, "the memory guard's restart keeps the clock")

        let guarded = api.pid
        api.restart()
        waitUntil { api.state == .running && api.pid != guarded }
        XCTAssertNotEqual(api.pid, guarded, "the explicit restart happened")
        XCTAssertEqual(api.runClockStartedAt, now, "an explicit restart starts the clock over")
    }

    func testTheCacheStaysWhileAnotherServerUsesTheDirectory() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".next"), withIntermediateDirectories: true)
        let supervisor = try makeSupervisor([
            ServerConfig(id: "srv_old", name: "old", command: "sleep 60"),
            ServerConfig(id: "srv_new", name: "new", command: "sleep 60"),
        ])
        let old = try XCTUnwrap(supervisor.resolveServer("old"))
        let new = try XCTUnwrap(supervisor.resolveServer("new"))
        let started = now
        old.start()
        now = started.addingTimeInterval(10 * 3_600)
        new.start()
        waitUntil { old.state == .running && new.state == .running }

        now = started.addingTimeInterval(25 * 3_600)
        supervisor.enforceRunLimit(now: now)
        waitUntil { old.state == .stopped && !old.isCleaningBuildCache }

        XCTAssertEqual(old.stopReason, "stopped after 24h")
        XCTAssertTrue(new.isRunning, "the other server has hours left")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".next").path))
        XCTAssertTrue(old.logTail(20).joined(separator: "\n").contains("kept .next: app/new is running in the same directory"))
    }
}
