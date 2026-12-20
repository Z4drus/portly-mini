import Darwin
import Foundation
import PortlyCore

/// A command running in a pseudo-terminal of its own.
///
/// Dev servers behave differently without a TTY: no colours, no progress
/// output, sometimes no watch mode. So every server, action and temporary job
/// gets a real one, as it had in the Portly app, with no terminal emulator
/// behind it: the output is only logged.
///
/// The child is spawned in a new session whose controlling terminal is the
/// PTY, which also makes it the leader of a new process group: the whole tree
/// a package manager starts can be signalled at once with `kill(-pid, …)`, and
/// if the daemon dies, closing the terminal hangs the session up, so its
/// servers do not outlive it. It gets default signal handling (the daemon
/// ignores SIGHUP and handles SIGTERM itself; ignored signals would otherwise
/// survive `exec`) and none of the daemon's descriptors.
///
/// `posix_spawn` cannot make a terminal the controlling one: that takes an
/// `ioctl` by the new session leader itself, between `setsid` and `exec`. So
/// the daemon spawns itself as a trampoline (`portlyd --pty-exec <command>`),
/// which does that one call and execs the command, rather than run code
/// between `fork` and `exec` in a multithreaded process.
final class PTYProcess {
    struct LaunchError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The argument that makes `portlyd` the trampoline.
    static let trampolineArgument = "--pty-exec"

    /// The executable spawned as the trampoline: the daemon itself. A test,
    /// running inside another executable, points it at the built `portlyd`.
    static var trampolinePath = DaemonLauncher.runningExecutable()?.path ?? CommandLine.arguments[0]

    /// What `portlyd --pty-exec <executable> <arguments…>` does: makes the
    /// terminal on its standard input the controlling terminal of the session
    /// it leads, then becomes the command, environment unchanged.
    static func runTrampoline(_ command: [String]) -> Never {
        _ = ioctl(STDIN_FILENO, TIOCSCTTY, 0)
        let argv: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) } + [nil]
        execv(command[0], argv)
        fputs("portly: cannot run \(command[0]): \(String(cString: strerror(errno)))\n", stderr)
        exit(127)
    }

    /// The child's pid, which is also its process group and session id.
    let pid: pid_t

    private let queue: DispatchQueue
    private let master: Int32
    private var reading = true
    private var exited = false
    private var readSource: DispatchSourceRead?
    private var exitSource: DispatchSourceProcess?
    private let onOutput: (ArraySlice<UInt8>) -> Void
    private let onExit: (pid_t, Int32?) -> Void

    /// Starts `executable` with `arguments` in `directory`. `onOutput` and
    /// `onExit` are called on a private serial queue; `onExit` gets the pid and
    /// the raw `waitpid` status (nil if it could not be read), after the output
    /// that was waiting in the terminal has been delivered.
    static func launch(
        executable: String,
        arguments: [String],
        environment: [String],
        directory: String,
        rows: UInt16,
        columns: UInt16,
        onOutput: @escaping (ArraySlice<UInt8>) -> Void,
        onExit: @escaping (pid_t, Int32?) -> Void
    ) throws -> PTYProcess {
        let master = posix_openpt(O_RDWR | O_NOCTTY)
        guard master >= 0 else { throw LaunchError(message: "no pseudo-terminal available: \(lastError())") }
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        var name = [CChar](repeating: 0, count: 128)
        guard grantpt(master) == 0, unlockpt(master) == 0, ptsname_r(master, &name, name.count) == 0 else {
            let message = lastError()
            close(master)
            throw LaunchError(message: "cannot prepare the pseudo-terminal: \(message)")
        }
        let slavePath = String(cString: name)

        // The window size lives on the terminal only while it is open, so
        // hold the slave side until the child has opened it for itself.
        let slave = open(slavePath, O_RDWR | O_NOCTTY | O_CLOEXEC)
        guard slave >= 0 else {
            let message = lastError()
            close(master)
            throw LaunchError(message: "cannot open \(slavePath): \(message)")
        }
        defer { close(slave) }
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(slave, TIOCSWINSZ, &size)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, slavePath, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDERR_FILENO)
        posix_spawn_file_actions_addchdir_np(&actions, directory)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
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

        let trampoline = trampolinePath
        let command = [trampoline, trampolineArgument, executable] + arguments
        let argv: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup($0) } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let result = posix_spawn(&pid, trampoline, &actions, &attributes, argv, envp)
        guard result == 0 else {
            close(master)
            throw LaunchError(message: "cannot start \(executable) in \(directory): \(String(cString: strerror(result)))")
        }
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)

        let process = PTYProcess(pid: pid, master: master, onOutput: onOutput, onExit: onExit)
        process.startMonitoring()
        return process
    }

    private init(
        pid: pid_t,
        master: Int32,
        onOutput: @escaping (ArraySlice<UInt8>) -> Void,
        onExit: @escaping (pid_t, Int32?) -> Void
    ) {
        self.pid = pid
        self.master = master
        self.onOutput = onOutput
        self.onExit = onExit
        self.queue = DispatchQueue(label: "dev.portly.pty.\(pid)")
    }

    /// The sources keep this object alive until the child is reaped.
    private func startMonitoring() {
        let read = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        read.setEventHandler { [self] in drain() }
        read.setCancelHandler { [master] in close(master) }
        readSource = read
        read.resume()

        let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        exit.setEventHandler { [self] in reap(retries: 50) }
        exitSource = exit
        exit.resume()
        // A child that exited before the source was armed is reaped here.
        queue.async { [self] in reap(retries: 0) }
    }

    /// Reads whatever the terminal holds right now.
    private func drain() {
        guard reading else { return }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(master, $0.baseAddress, $0.count) }
            if count > 0 {
                onOutput(buffer[0..<count])
                continue
            }
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN { return }
            // End of file, or EIO once no process holds the terminal any more.
            stopReading()
            return
        }
    }

    private func stopReading() {
        guard reading else { return }
        reading = false
        readSource?.cancel()
        readSource = nil
    }

    /// The exit event can arrive a moment before the child is reapable:
    /// `retries` polls again shortly rather than miss it for good.
    private func reap(retries: Int) {
        guard !exited else { return }
        var status: Int32 = 0
        var result: pid_t
        repeat {
            result = waitpid(pid, &status, WNOHANG)
        } while result == -1 && errno == EINTR
        if result == 0 {
            if retries > 0 {
                queue.asyncAfter(deadline: .now() + 0.02) { [self] in reap(retries: retries - 1) }
            }
            return
        }
        exited = true
        drain()
        stopReading()
        exitSource?.cancel()
        exitSource = nil
        onExit(pid, result == pid ? status : nil)
    }

    private static func lastError() -> String {
        String(cString: strerror(errno))
    }
}

/// Signals and liveness of a whole process group: the tree a server's shell
/// started, including children that outlive it.
enum ProcessGroup {
    /// True while any process of the group is alive.
    static func isAlive(_ group: pid_t) -> Bool {
        guard group > 0 else { return false }
        if kill(-group, 0) == 0 { return true }
        // A member owned by another user cannot be signalled, but exists.
        return errno == EPERM
    }

    /// The group, and its leader in case it already left it.
    static func signal(_ group: pid_t, _ signal: Int32) {
        guard group > 0 else { return }
        kill(-group, signal)
        kill(group, signal)
    }

    /// Calls `completion` on the main queue once the group is gone, polling
    /// every 100 ms, or with `false` at the deadline.
    static func waitUntilGone(_ group: pid_t, timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        let deadline = Date().addingTimeInterval(timeout)
        func poll() {
            if !isAlive(group) {
                completion(true)
            } else if Date() >= deadline {
                completion(false)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: poll)
            }
        }
        poll()
    }
}
