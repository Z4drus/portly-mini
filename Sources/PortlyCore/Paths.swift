import Foundation

/// Every on-disk location Portly uses. Deliberately outside any sandbox so the
/// config stays hand-editable and an agent can read it without the daemon running.
///
/// `PORTLY_CONFIG_DIR` replaces `~/.config/portly` for the daemon and the CLI
/// alike. That is how an isolated Portly runs beside the real one: a test, or
/// a trial on a machine whose own Portly must not be disturbed. The control
/// port still comes from the `config.json` of that folder.
public enum PortlyPaths {
    /// The environment variable that moves the whole configuration folder.
    public static let configDirectoryVariable = "PORTLY_CONFIG_DIR"

    /// The folder chosen by `PORTLY_CONFIG_DIR`, as an absolute path, or nil.
    /// Read from the live environment, so it follows `setenv`; a relative
    /// value resolves against the current directory.
    public static var configDirectoryOverride: URL? {
        guard let raw = getenv(configDirectoryVariable) else { return nil }
        let value = String(cString: raw)
        guard !value.isEmpty else { return nil }
        let expanded = NSString(string: value).expandingTildeInPath
        return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
    }

    public static var configDirectory: URL {
        configDirectoryOverride ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("portly", isDirectory: true)
    }

    public static var configFile: URL {
        configDirectory.appendingPathComponent("config.json")
    }

    public static var logsDirectory: URL {
        configDirectory.appendingPathComponent("logs", isDirectory: true)
    }

    public static func logFile(forServer id: String) -> URL {
        logsDirectory.appendingPathComponent("\(id).log")
    }

    /// Where `portlyd` writes about itself: the CLI points the daemon's
    /// standard output and error here when it starts it.
    public static var daemonLogFile: URL {
        logsDirectory.appendingPathComponent("portlyd.log")
    }

    /// Held with an exclusive `flock` for the whole life of a daemon, so a
    /// configuration folder never has two supervisors.
    public static var daemonLockFile: URL {
        configDirectory.appendingPathComponent("portlyd.lock")
    }

    public static func ensureDirectories() {
        let fm = FileManager.default
        try? fm.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: logsDirectory, withIntermediateDirectories: true)
    }
}
