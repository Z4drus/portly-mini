import Foundation
import XCTest
@testable import PortlyDaemon

/// Test processes are spawned as the daemon spawns them, through `portlyd`
/// as the trampoline that gives them their controlling terminal. The test
/// runner is another executable, so point at the `portlyd` built beside it.
enum TestSupport {
    private final class Marker {}

    static func useBuiltTrampoline(file: StaticString = #filePath, line: UInt = #line) {
        let products = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent()
        let daemon = products.appendingPathComponent("portlyd")
        guard FileManager.default.isExecutableFile(atPath: daemon.path) else {
            XCTFail("portlyd is not built at \(daemon.path)", file: file, line: line)
            return
        }
        PTYProcess.trampolinePath = daemon.path
    }
}
