import Darwin
import Foundation
import PortlyCore
import XCTest
@testable import PortlyDaemon

final class DaemonLockTests: XCTestCase {
    func testASecondDaemonFindsTheLockTakenUntilTheFirstLetsGo() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("portlyd-\(UUID().uuidString).lock")
        defer { try? FileManager.default.removeItem(at: url) }

        guard case .acquired(let first) = DaemonLock.acquire(at: url) else {
            return XCTFail("the first daemon should take the lock")
        }
        guard case .heldElsewhere = DaemonLock.acquire(at: url) else {
            return XCTFail("a second daemon must not take the lock")
        }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "\(getpid())\n")
        XCTAssertEqual(fcntl(first.fileDescriptor, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC)

        close(first.fileDescriptor)
        guard case .acquired(let second) = DaemonLock.acquire(at: url) else {
            return XCTFail("the lock should be free once its holder is gone")
        }
        close(second.fileDescriptor)
    }
}

final class ConfigStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("portly-config-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testAMissingFileIsCreatedWithTheDefaults() throws {
        let url = directory.appendingPathComponent("config.json")
        XCTAssertNil(try ConfigStore.load(from: url))

        let store = try ConfigStore(url: url)

        XCTAssertEqual(store.config.maxRunHours, 24)
        XCTAssertEqual(store.config.expiryCleanup, [".next"])
        XCTAssertEqual(try ConfigStore.load(from: url)?.apiPort, PortlyConfig.defaultAPIPort)
    }

    /// Running with an empty config would replace the user's projects at the
    /// first save: the daemon refuses instead, and the file stays as it was.
    func testAnUnreadableFileIsRefusedAndLeftAlone() throws {
        let url = directory.appendingPathComponent("config.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let broken = Data(#"{"projects":[{"name":"Shop"}]}"#.utf8)
        try broken.write(to: url)

        XCTAssertThrowsError(try ConfigStore(url: url)) { error in
            XCTAssertTrue(error.localizedDescription.contains("root"), error.localizedDescription)
        }
        XCTAssertEqual(try Data(contentsOf: url), broken)
        XCTAssertNil(ConfigStore.read(from: url))
    }
}

final class SettingsTests: XCTestCase {
    func testSetParsesEachKindOfValue() throws {
        XCTAssertEqual(try SettingKey.maxRunHours.update(from: ["12"]).maxRunHours, 12)
        XCTAssertEqual(try SettingKey.maxRunHours.update(from: ["0,5"]).maxRunHours, 0.5)
        XCTAssertEqual(try SettingKey.maxRunHours.update(from: ["off"]).maxRunHours, 0)
        XCTAssertEqual(try SettingKey.expiryCleanup.update(from: [".next", ".turbo"]).expiryCleanup, [".next", ".turbo"])
        XCTAssertEqual(try SettingKey.expiryCleanup.update(from: []).expiryCleanup, [])
        XCTAssertEqual(try SettingKey.autoSelectFreePort.update(from: ["off"]).autoSelectFreePort, false)
        XCTAssertEqual(try SettingKey.healthIntervalSeconds.update(from: ["15"]).healthIntervalSeconds, 15)

        XCTAssertThrowsError(try SettingKey.maxRunHours.update(from: ["soon"]))
        XCTAssertThrowsError(try SettingKey.logBufferLines.update(from: ["1", "2"]))
        XCTAssertThrowsError(try SettingKey.apiPort.update(from: ["7800"]))
    }

    func testApplyingChecksRangesAndChangesNothingElse() throws {
        let config = PortlyConfig()
        var update = PortlyAPI.UpdateSettingsRequest()
        update.maxRunHours = 0.001
        update.expiryCleanup = [".next", ".next", "dist"]

        let next = try config.applying(update)
        XCTAssertEqual(next.maxRunHours, 0.001)
        XCTAssertEqual(next.expiryCleanup, [".next", "dist"])
        XCTAssertEqual(next.healthIntervalSeconds, config.healthIntervalSeconds)

        for bad in ["..", ".", "a/b", ""] {
            var refused = PortlyAPI.UpdateSettingsRequest()
            refused.expiryCleanup = [bad]
            XCTAssertThrowsError(try config.applying(refused), "'\(bad)' must be refused")
        }
        var negative = PortlyAPI.UpdateSettingsRequest()
        negative.maxRunHours = -1
        XCTAssertThrowsError(try config.applying(negative))
        var tooFrequent = PortlyAPI.UpdateSettingsRequest()
        tooFrequent.healthIntervalSeconds = 1
        XCTAssertThrowsError(try config.applying(tooFrequent))
    }

    func testValuesPrintTheWayTheyAreSet() {
        var config = PortlyConfig()
        XCTAssertEqual(SettingKey.maxRunHours.value(in: config).display, "24")
        config.maxRunHours = 0.25
        XCTAssertEqual(SettingKey.maxRunHours.value(in: config).display, "0.25")
        XCTAssertEqual(SettingKey.expiryCleanup.value(in: config).display, ".next")
        XCTAssertEqual(SettingKey.autoSelectFreePort.value(in: config).display, "true")
        XCTAssertEqual(SettingKey.apiPort.value(in: config).display, "7737")
    }
}
