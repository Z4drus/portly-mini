import Foundation

/// The run limit: a managed server that has run `maxRunHours` since its last
/// explicit start or restart is stopped, and the build caches listed in
/// `expiryCleanup` are removed from its working directory.
///
/// A dev server left running for days holds memory and lets its build cache
/// grow without bound; on a headless machine nobody is there to notice. The
/// clock starts at `portly start`, `restart` or `take-over`; a restart Portly
/// does on its own (crash, failed health checks, memory guard) does not move it.
public enum RunLimit {
    /// A year. More than that is a typo, not a policy.
    public static let maximumHours: Double = 8_760

    /// The limit in seconds, or nil when the rule is off.
    public static func seconds(forHours hours: Double) -> TimeInterval? {
        guard hours.isFinite, hours > 0 else { return nil }
        return hours * 3_600
    }

    /// When a server whose clock started at `clockStartedAt` must stop.
    public static func deadline(clockStartedAt: Date, maxRunHours: Double) -> Date? {
        seconds(forHours: maxRunHours).map { clockStartedAt.addingTimeInterval($0) }
    }

    /// The limit as the stop reason says it: `24h`, `90m`, `4s`.
    public static func describe(hours: Double) -> String {
        let seconds = Int((max(0, hours) * 3_600).rounded())
        if seconds >= 3_600, seconds.isMultiple(of: 3_600) { return "\(seconds / 3_600)h" }
        if seconds >= 60, seconds.isMultiple(of: 60) { return "\(seconds / 60)m" }
        return "\(max(1, seconds))s"
    }

    /// What is left before the stop, for `stops in …`: `3h12`, `45m`, `30s`.
    public static func remaining(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded(.down)))
        if seconds >= 3_600 {
            return "\(seconds / 3_600)h" + String(format: "%02d", (seconds % 3_600) / 60)
        }
        if seconds >= 60 { return "\(seconds / 60)m" }
        return "\(seconds)s"
    }

    /// An `expiryCleanup` entry must name a folder directly inside the
    /// working directory: no path separator, no `.` or `..`.
    public static func isValidCleanupName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }
}
