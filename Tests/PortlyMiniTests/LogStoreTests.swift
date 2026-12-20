import Foundation
import XCTest
@testable import PortlyDaemon

final class LogStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("portly-logs-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testTerminalOutputBecomesPlainLines() {
        let logs = LogStore(serverID: "srv_test", maxLines: 100, maxMB: 1, directory: directory)

        logs.append(bytes: ArraySlice(Array("\u{1B}[32mready\u{1B}[0m in 120ms\r\nhalf a ".utf8)))
        logs.append(bytes: ArraySlice(Array("line\r\n".utf8)))
        logs.append(bytes: ArraySlice(Array("10%\r50%\r100%\r\n\u{1B}]0;title\u{07}done\r\n".utf8)))
        logs.note("process exited (0)")

        XCTAssertEqual(logs.tail(10), ["ready in 120ms", "half a line", "100%", "done", "[portly] process exited (0)"])
        XCTAssertEqual(logs.tail(2), ["done", "[portly] process exited (0)"])
    }

    func testLinesAreWrittenToTheFileWithATimestamp() throws {
        let logs = LogStore(serverID: "srv_file", maxLines: 100, maxMB: 1, directory: directory)
        logs.note("starting")
        _ = logs.tail(1) // Waits for the queue, so the line is on disk.

        let text = try String(contentsOf: logs.fileURL, encoding: .utf8)
        XCTAssertEqual(logs.fileURL.lastPathComponent, "srv_file.log")
        XCTAssertNotNil(text.range(of: #"^\d{2}:\d{2}:\d{2} \[portly\] starting\n$"#, options: .regularExpression), text)
    }

    func testTheBufferKeepsOnlyTheNewestLines() {
        let logs = LogStore(serverID: "srv_ring", maxLines: 100, maxMB: 1, directory: directory)
        for index in 1...150 { logs.note("line \(index)") }

        let kept = logs.tail(1_000)
        XCTAssertEqual(kept.count, 100)
        XCTAssertEqual(kept.first, "[portly] line 51")
        XCTAssertEqual(kept.last, "[portly] line 150")
    }
}
