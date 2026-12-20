import Darwin
import Foundation

/// Starts `portlyd` for the CLI when nothing answers on the control port.
///
/// The daemon is spawned as an ordinary child of the `portly` that needed it,
/// then detached: a session of its own, stdin from `/dev/null`, output
/// appended to `logs/portlyd.log`, working directory `/`. Nothing in between
/// (no `open`, `launchctl` or AppleScript) and no disclaimed responsibility:
/// macOS judges a process's access to protected folders such as `~/Documents`
/// by the process responsible for it, so the daemon, and every server it
/// starts, keeps the standing of the SSH or tmux session the agent works in.
/// Started by launchd or LaunchServices instead, it would be a new
/// responsible process, and macOS would ask for that access in a dialog that
/// nobody on a headless Mac can answer.
public enum DaemonLauncher {
    /// Overrides where the CLI looks for the daemon executable.
    public static let executableVariable = "PORTLYD"

    /// The only variables the daemon gets from the CLI's environment. The
    /// daemon reduces its own environment to these as well, so the servers it
    /// starts see the user's login environment and never whatever the agent
    /// that happened to start it had exported.
    public static let inheritedVariables = ["HOME", "USER", "LOGNAME", "SHELL", "PATH", "LANG", "TMPDIR"]

    public enum LaunchError: LocalizedError {
        case executableMissing(String)
        case spawnFailed(String, Int32)

        public var errorDescription: String? {
            switch self {
            case .executableMissing(let path):
                return "Cannot find portlyd at \(path). Install it next to portly, or set PORTLYD to its path."
            case .spawnFailed(let path, let code):
                return "Cannot start \(path): \(String(cString: strerror(code)))."
            }
        }
    }

    /// `$PORTLYD` when set, otherwise `portlyd` beside the real path of the
    /// running `portly`, symlinks resolved, so a `portly` linked into a bin
    /// folder still finds the daemon installed with it.
    public static func daemonExecutable(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        currentExecutable: URL? = runningExecutable()
    ) -> URL? {
        if let custom = environment[executableVariable], !custom.isEmpty {
            return URL(fileURLWithPath: NSString(string: custom).expandingTildeInPath)
        }
        return currentExecutable?.deletingLastPathComponent().appendingPathComponent("portlyd")
    }

    /// The executable of this process, symlinks resolved.
    public static func runningExecutable() -> URL? {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
        guard let resolved = realpath(buffer, nil) else { return nil }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved))
    }

    /// The daemon's environment: the inherited variables that are set, and
    /// the configuration folder as an absolute path when it was overridden,
    /// since the daemon runs from `/`.
    public static func environment(
        from environment: [String: String],
        configDirectoryOverride: URL? = PortlyPaths.configDirectoryOverride
    ) -> [String: String] {
        var result = environment.filter { inheritedVariables.contains($0.key) }
        if let configDirectoryOverride {
            result[PortlyPaths.configDirectoryVariable] = configDirectoryOverride.path
        }
        return result
    }

    /// Spawns the daemon detached and returns its pid. The caller waits for
    /// the control API, and may reap the pid if the daemon exits early.
    public static func spawn() throws -> pid_t {
        guard let executable = daemonExecutable(), FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw LaunchError.executableMissing(daemonExecutable()?.path ?? "portlyd")
        }
        PortlyPaths.ensureDirectories()
        let log = PortlyPaths.daemonLogFile
        rotateIfLarge(log)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, log.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO)
        posix_spawn_file_actions_addchdir_np(&actions, "/")

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // A session of its own, so the terminal the agent closes takes nothing
        // with it; no descriptor of the CLI; default signal handling and mask.
        var defaults = sigset_t()
        sigfillset(&defaults)
        var unblocked = sigset_t()
        sigemptyset(&unblocked)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        posix_spawnattr_setsigmask(&attributes, &unblocked)
        posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
        )

        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(executable.path), nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment(from: ProcessInfo.processInfo.environment)
            .map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable.path, &actions, &attributes, argv, envp)
        guard result == 0 else { throw LaunchError.spawnFailed(executable.path, result) }
        return pid
    }

    /// The last lines of the daemon log, to explain a daemon that would not start.
    public static func logTail(lines: Int = 8) -> String {
        guard let data = try? Data(contentsOf: PortlyPaths.daemonLogFile) else { return "" }
        let text = String(decoding: data.suffix(16_384), as: UTF8.self)
        return text.split(separator: "\n").suffix(lines).joined(separator: "\n")
    }

    /// The daemon writes little, but nothing trims an append-only file: keep
    /// one previous copy once it passes a few megabytes.
    private static func rotateIfLarge(_ log: URL) {
        let size = (try? FileManager.default.attributesOfItem(atPath: log.path)[.size] as? Int) ?? 0
        guard size > 5_000_000 else { return }
        let previous = log.deletingPathExtension().appendingPathExtension("1.log")
        try? FileManager.default.removeItem(at: previous)
        try? FileManager.default.moveItem(at: log, to: previous)
    }
}
