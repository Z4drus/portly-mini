import Darwin
import Foundation

/// What `portlyd` says about itself, one timestamped line at a time, on
/// standard error. The CLI points that at `logs/portlyd.log` when it starts
/// the daemon; started by hand, the lines land in the terminal.
enum DaemonLog {
    private static let lock = NSLock()
    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        return formatter
    }()

    static func write(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        // `fputs` rather than `FileHandle`: a closed or hung-up descriptor
        // must not take the daemon down with an exception.
        fputs("\(formatter.string(from: Date())) portlyd[\(getpid())] \(message)\n", stderr)
    }
}
