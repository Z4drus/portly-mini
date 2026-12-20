import Darwin
import Foundation
import PortlyCore

/// Supervises one server: its PTY process, health checks, restarts, and the
/// run limit. Main queue only.
final class ServerRuntime {
    private(set) var state: ServerState = .stopped
    private(set) var healthy = false
    private(set) var pid: Int32?
    private(set) var startedAt: Date?
    private(set) var restartCount = 0
    private(set) var lastExitCode: Int32?
    private(set) var lastError: String?
    private(set) var processMetrics: ProcessMetrics?
    /// Set when the configured port was busy and the server started elsewhere.
    private(set) var portFallback: PortFallback?
    /// Every TCP port the process tree listens on (Turbopack, Bun and friends
    /// often open a second one for the backend or HMR).
    private(set) var listeningPorts: [Int] = []
    /// When the run-limit clock started: the last explicit start, restart or
    /// take-over. Restarts Portly does on its own leave it where it is.
    private(set) var runClockStartedAt: Date?
    /// Why the run limit stopped this server, until it is started again.
    private(set) var stopReason: String?
    /// True while the build cache is removed after the run limit stopped the
    /// server; a start asked for meanwhile waits for it.
    private(set) var isCleaningBuildCache = false

    let id: String
    private(set) var config: ServerConfig
    private(set) var projectID: String
    private(set) var projectName: String
    private(set) var projectRoot: String

    private var settings: PortlyConfig
    private let logs: LogStore
    private let clock: () -> Date
    private var process: PTYProcess?
    /// The group of the last process spawned. A stop is over only once it is empty.
    private var processGroup: pid_t?
    private var actionProcess: PTYProcess?
    private var listeningPortsInFlight = false
    /// Ports other configured servers own, so a fallback never collides with a
    /// sibling that is merely stopped. Wired by the supervisor.
    var reservedPorts: () -> Set<Int> = { [] }

    struct PortFallback: Equatable {
        let requestedPort: Int
        let usedPort: Int
        let occupantPID: Int32
        let occupantCommand: String
    }

    /// Set while a stop was requested by the user, an agent or the run limit,
    /// so the exit is not treated as a crash.
    private var manualStop = false
    /// From the SIGTERM until the whole process group has exited.
    private var stopping = false
    private var stopCompletions: [() -> Void] = []
    private var healthTimer: DispatchSourceTimer?
    private var healthTimerInterval: TimeInterval = 0
    private var restartWork: DispatchWorkItem?
    private var killWork: DispatchWorkItem?
    private var takeoverPending = false
    private var consecutiveHealthFailures = 0
    private var lastHealthyAt: Date?
    private var startAfterCleanup = false

    init(
        config: ServerConfig,
        project: Project,
        settings: PortlyConfig,
        clock: @escaping () -> Date = Date.init,
        logDirectory: URL = PortlyPaths.logsDirectory
    ) {
        self.id = config.id
        self.config = config
        self.projectID = project.id
        self.projectName = project.name
        self.projectRoot = project.root
        self.settings = settings
        self.clock = clock
        self.logs = LogStore(
            serverID: config.id,
            maxLines: settings.logBufferLines,
            maxMB: settings.logFileMaxMB,
            directory: logDirectory
        )
    }

    // MARK: - Derived

    var isRunning: Bool {
        switch state {
        case .starting, .running, .unhealthy, .restarting: return true
        case .stopped, .failed: return false
        }
    }

    var workingDirectory: String {
        guard let dir = config.directory, !dir.isEmpty else { return expand(projectRoot) }
        if dir.hasPrefix("/") || dir.hasPrefix("~") { return expand(dir) }
        return URL(fileURLWithPath: expand(projectRoot)).appendingPathComponent(dir).path
    }

    /// The port the server is really on: the fallback while it applies,
    /// otherwise the configured one.
    var effectivePort: Int? {
        portFallback?.usedPort ?? config.port
    }

    var url: String? {
        guard let port = effectivePort else { return nil }
        return "http://localhost:\(port)"
    }

    /// Listening ports beyond the primary one, for the API.
    var extraPorts: [Int] {
        listeningPorts.filter { $0 != effectivePort }
    }

    /// When the run limit will stop this server, while it runs.
    var stopsAt: Date? {
        guard isRunning, let runClockStartedAt else { return nil }
        return RunLimit.deadline(clockStartedAt: runClockStartedAt, maxRunHours: settings.maxRunHours)
    }

    /// The process group to kill when the daemon cannot wait any longer: only
    /// one that is running or being stopped, never a stale id.
    var liveProcessGroups: [pid_t] {
        var groups: [pid_t] = []
        if process != nil || stopping, let processGroup { groups.append(processGroup) }
        if let actionProcess { groups.append(actionProcess.pid) }
        return groups
    }

    /// The configuration with the port the server is really using.
    private var effectiveConfig: ServerConfig {
        var effective = config
        effective.port = effectivePort
        return effective
    }

    var status: ServerStatus {
        ServerStatus(
            id: id,
            name: config.name,
            projectID: projectID,
            projectName: projectName,
            command: config.command,
            port: effectivePort,
            directory: workingDirectory,
            state: state,
            pid: pid,
            startedAt: startedAt,
            restartCount: restartCount,
            lastExitCode: lastExitCode,
            lastError: lastError,
            healthy: healthy,
            url: url,
            cpuPercent: processMetrics?.cpuPercent,
            memoryBytes: processMetrics?.memoryBytes,
            residentMemoryBytes: processMetrics?.residentMemoryBytes,
            processCount: processMetrics?.processCount,
            configuredPort: portFallback == nil ? nil : config.port,
            extraPorts: extraPorts.isEmpty ? nil : extraPorts,
            stopsAt: stopsAt,
            stopReason: stopReason
        )
    }

    func updateProcessMetrics(_ metrics: ProcessMetrics?) {
        processMetrics = metrics
    }

    private func expand(_ path: String) -> String {
        NSString(string: path).expandingTildeInPath
    }

    // MARK: - Logs

    func logTail(_ count: Int) -> [String] { logs.tail(count) }

    /// A line of Portly's own in this server's log.
    func note(_ message: String) { logs.note(message) }

    // MARK: - Actions

    /// Runs a maintenance action beside the server, in its working directory
    /// and with its environment, into the same log. The server itself is never
    /// stopped or restarted. One action at a time, so their output does not
    /// interleave. False when another one is still running.
    func runAction(_ action: ServerAction) throws -> Bool {
        guard actionProcess == nil else { return false }
        logs.note("action \(action.name): \(action.command)  (cwd: \(workingDirectory))")
        actionProcess = try PTYProcess.launch(
            executable: "/bin/zsh",
            arguments: ["-l", "-c", action.command],
            environment: environment(),
            directory: workingDirectory,
            rows: 30,
            columns: 100,
            onOutput: { [logs] in logs.append(bytes: $0) },
            onExit: { [weak self] _, status in
                DispatchQueue.main.async { self?.actionExited(action, rawStatus: status) }
            }
        )
        return true
    }

    private func actionExited(_ action: ServerAction, rawStatus: Int32?) {
        actionProcess = nil
        let label = Self.normalizedProcessExitCode(rawStatus).map(String.init) ?? "signal"
        logs.note("action \(action.name) exited (\(label))")
    }

    /// At daemon shutdown: an action must not outlive its supervisor.
    func terminateAction() {
        guard let actionProcess else { return }
        ProcessGroup.signal(actionProcess.pid, SIGTERM)
    }

    // MARK: - Lifecycle

    func apply(config: ServerConfig, project: Project, settings: PortlyConfig) {
        let healthIntervalChanged = self.settings.healthIntervalSeconds != settings.healthIntervalSeconds
        self.config = config
        self.projectID = project.id
        self.projectName = project.name
        self.projectRoot = project.root
        self.settings = settings
        logs.updateLimits(maxLines: settings.logBufferLines, maxMB: settings.logFileMaxMB)
        if healthIntervalChanged, isRunning, healthTimer != nil { startHealthTimer() }
    }

    /// An explicit start, by an agent or a person: a fresh attempt, and the
    /// run-limit clock starts over.
    func start() {
        guard !isRunning else { return }
        if isCleaningBuildCache {
            startAfterCleanup = true
            logs.note("start requested: waiting for the build cache cleanup to finish")
            return
        }
        stopReason = nil
        runClockStartedAt = clock()
        beginFreshRun()
    }

    /// Restart requested by a human or an agent: the counter is reset, this is
    /// not a crash loop, and the run-limit clock starts over.
    func restart() {
        restartCount = 0
        if isRunning {
            stop(then: { [weak self] in self?.start() })
        } else {
            start()
        }
    }

    /// The memory guard's restart is Portly's own decision, like a crash
    /// restart: the run-limit clock keeps counting from the last explicit start.
    func restartForMemoryLimit(projectFootprintBytes: UInt64, limitBytes: UInt64) {
        let usage = MemorySize.display(projectFootprintBytes)
        let limit = MemorySize.display(limitBytes)
        logs.note("memory guard: project footprint \(usage) exceeded \(limit); restarting")
        restartCount = 0
        stop(then: { [weak self] in
            guard let self, !self.isRunning else { return }
            if self.runClockStartedAt == nil { self.runClockStartedAt = self.clock() }
            self.beginFreshRun()
        })
    }

    /// A fresh attempt: in particular, someone may retry after the automatic
    /// restart budget has been exhausted.
    private func beginFreshRun() {
        takeoverPending = false
        restartWork?.cancel()
        restartWork = nil
        manualStop = false
        restartCount = 0
        lastHealthyAt = nil
        consecutiveHealthFailures = 0
        spawn()
    }

    /// Stops the server: SIGTERM to its whole process group, SIGKILL to
    /// whatever is left five seconds later. `completion` runs once the group
    /// is empty, so the port is free when it does.
    func stop(then completion: (() -> Void)? = nil) {
        if let completion { stopCompletions.append(completion) }
        guard !stopping else { return }
        guard let process else {
            // Nothing alive to signal: a restart waiting out its delay, a
            // take-over waiting for the port, a start that failed.
            takeoverPending = false
            restartWork?.cancel()
            restartWork = nil
            stopHealthTimer()
            setState(.stopped)
            finishStop()
            return
        }
        stopping = true
        manualStop = true
        stopHealthTimer()
        restartWork?.cancel()
        restartWork = nil

        let group = process.pid
        logs.note("stopping (SIGTERM to process group \(group))")
        // The whole group, otherwise dev servers leave orphans holding the port.
        ProcessGroup.signal(group, SIGTERM)

        let work = DispatchWorkItem { [weak self] in
            guard ProcessGroup.isAlive(group) else { return }
            self?.logs.note("did not exit in 5s, sending SIGKILL")
            ProcessGroup.signal(group, SIGKILL)
        }
        killWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    private func finishStop() {
        let completions = stopCompletions
        stopCompletions = []
        completions.forEach { $0() }
    }

    private func spawn() {
        setState(.starting)
        lastError = nil
        healthy = false
        consecutiveHealthFailures = 0
        LoginEnvironment.ensureResolved()

        portFallback = nil
        if let port = config.port, let occupant = PortInspector.occupant(of: port) {
            if settings.autoSelectFreePort, let free = Self.nextFreePort(after: port, reserved: reservedPorts()) {
                portFallback = PortFallback(
                    requestedPort: port,
                    usedPort: free,
                    occupantPID: occupant.pid,
                    occupantCommand: occupant.command
                )
                logs.note("port \(port) is used by \(occupant.command) (pid \(occupant.pid)), starting on \(free)")
            } else {
                lastError = "Port \(port) is already used by \(occupant.command) (pid \(occupant.pid))"
                logs.note("cannot start, \(lastError!)")
                setState(.failed)
                return
            }
        }

        let dir = workingDirectory
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
            lastError = "Directory not found: \(dir)"
            logs.note("cannot start, directory not found: \(dir)")
            setState(.failed)
            return
        }

        let configured = portFallback.map {
            Self.rewritingPort(in: config.command, from: $0.requestedPort, to: $0.usedPort)
        } ?? config.command
        // `PORT` is exported below; tools that ignore it get the flag instead.
        let command = PortArgument.launchCommand(for: configured, port: effectivePort, directory: dir)
        logs.note("starting: \(command)  (cwd: \(dir))")
        do {
            let launched = try PTYProcess.launch(
                executable: "/bin/zsh",
                arguments: ["-l", "-c", command],
                environment: environment(),
                directory: dir,
                rows: 30,
                columns: 100,
                onOutput: { [logs] in logs.append(bytes: $0) },
                onExit: { [weak self] pid, status in
                    DispatchQueue.main.async { self?.processExited(pid: pid, rawStatus: status) }
                }
            )
            process = launched
            processGroup = launched.pid
            pid = launched.pid
            startedAt = Date()
            startHealthTimer()
        } catch {
            lastError = error.localizedDescription
            logs.note("cannot start, \(error.localizedDescription)")
            setState(.failed)
        }
    }

    /// A login shell gives us the user's real PATH (nvm, mise, homebrew), which
    /// a bare exec would not have.
    private func environment() -> [String] {
        var env = ChildEnvironment.base()
        env["FORCE_COLOR"] = "1"
        env["CLICOLOR"] = "1"
        env["CLICOLOR_FORCE"] = "1"
        env["PORTLY_SERVER"] = config.name
        if let port = effectivePort {
            env["PORT"] = String(port)
        }
        for (key, value) in config.env { env[key] = value }
        return ChildEnvironment.entries(env)
    }

    /// First free port after `port`, skipping listeners and the ports other
    /// configured servers own.
    static func nextFreePort(after port: Int, reserved: Set<Int>, isListening: (Int) -> Bool = PortInspector.isListening) -> Int? {
        guard port < 65_535 else { return nil }
        for candidate in (port + 1)...min(port + 100, 65_535) where !reserved.contains(candidate) && !isListening(candidate) {
            return candidate
        }
        return nil
    }

    /// Rewrites an explicit port (`-p 3000`, `--port=3000`, `PORT=3000 …`,
    /// `localhost:3000`) so tools that ignore `$PORT` still follow the fallback.
    static func rewritingPort(in command: String, from requested: Int, to used: Int) -> String {
        let patterns = [
            "((?:^|\\s)(?:-p|--port|-P|--listen|--host-port)(?:\\s+|=))\(requested)(?=\\s|$)",
            "((?:^|\\s)PORT=)\(requested)(?=\\s|$)",
            "(localhost:)\(requested)(?=\\s|/|$)",
        ]
        var result = command
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "$1\(used)")
        }
        return result
    }

    // MARK: - Run limit

    /// Stops a server that reached the run limit, with a line in its log. It
    /// does not restart on its own; `completion` runs once its process group
    /// is gone.
    func stopForRunLimit(limit: String, then completion: @escaping () -> Void) {
        guard isRunning, !stopping else { return }
        logs.note("ran \(limit) since its last start: stopping; it will not restart on its own, 'portly start \(projectName)/\(config.name)' brings it back")
        stopReason = "stopped after \(limit)"
        stop(then: completion)
    }

    func beginBuildCacheCleanup() {
        isCleaningBuildCache = true
    }

    /// Records what the cleanup removed in the stop reason, then performs a
    /// start that was asked for while it ran.
    func finishBuildCacheCleanup(removed names: [String]) {
        isCleaningBuildCache = false
        if let reason = stopReason, !names.isEmpty {
            stopReason = "\(reason), \(names.joined(separator: ", ")) removed"
        }
        if startAfterCleanup {
            startAfterCleanup = false
            start()
        }
    }

    // MARK: - Listening ports

    /// Ports owned by this server's whole process tree, via one `lsof`.
    func refreshListeningPorts(listenerPortsByPID: [Int32: Set<Int>]? = nil) {
        guard isRunning, let root = pid else {
            listeningPorts = []
            return
        }
        var tree: Set<Int32> = [root]
        for snapshot in processMetrics?.processes ?? [] { tree.insert(snapshot.pid) }
        if let listenerPortsByPID {
            apply(listenerPortsByPID: listenerPortsByPID, tree: tree)
            return
        }
        guard !listeningPortsInFlight else { return }
        listeningPortsInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let byPID = PortInspector.listenerPortsByPID()
            DispatchQueue.main.async {
                guard let self else { return }
                self.listeningPortsInFlight = false
                self.apply(listenerPortsByPID: byPID, tree: tree)
            }
        }
    }

    private func apply(listenerPortsByPID: [Int32: Set<Int>], tree: Set<Int32>) {
        var ports = Set<Int>()
        for pid in tree { ports.formUnion(listenerPortsByPID[pid] ?? []) }
        listeningPorts = ports.sorted()
    }

    /// Stop a listener launched outside Portly, then start this configured
    /// server as soon as the port is released. The explicit CLI action is the
    /// authority boundary; Portly never takes over automatically. An explicit
    /// start, so the run-limit clock starts over.
    @discardableResult
    func takeOverPort() -> Bool {
        guard !isRunning, let port = config.port, let occupant = PortInspector.occupant(of: port) else {
            return false
        }
        logs.note("preparing to take over port \(port) from \(occupant.command) (pid \(occupant.pid))")
        stopReason = nil
        runClockStartedAt = clock()
        takeoverPending = true
        lastError = "Stopping the current owner of port \(port)"
        setState(.starting)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = PortInspector.stopOccupant(of: port, expectedPID: occupant.pid)
            DispatchQueue.main.async {
                guard let self, self.takeoverPending else { return }
                switch result {
                case .success(let outcome):
                    self.logs.note("stopped \(outcome.description); waiting for port \(port)")
                    self.lastError = "Waiting for port \(port) to be released"
                    self.waitForPortRelease(port: port, attemptsRemaining: 50)
                case .failure(let error):
                    self.takeoverPending = false
                    self.lastError = error.localizedDescription
                    self.logs.note("takeover failed: \(error.localizedDescription)")
                    self.setState(.failed)
                }
            }
        }
        return true
    }

    private func waitForPortRelease(port: Int, attemptsRemaining: Int) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            let occupied = PortInspector.isListening(port: port)
            DispatchQueue.main.async {
                guard self.takeoverPending else { return }
                if !occupied {
                    self.takeoverPending = false
                    self.lastError = nil
                    self.spawn()
                } else if attemptsRemaining > 1 {
                    self.waitForPortRelease(port: port, attemptsRemaining: attemptsRemaining - 1)
                } else {
                    self.takeoverPending = false
                    self.lastError = "Port \(port) was not released after 5 seconds"
                    self.logs.note(self.lastError!)
                    self.setState(.failed)
                }
            }
        }
    }

    // MARK: - Health

    /// Probes every second at first, so a server that binds fast turns green
    /// fast, then at the configured interval.
    private func startHealthTimer() {
        scheduleHealthTimer(every: 1)
    }

    private func scheduleHealthTimer(every interval: TimeInterval) {
        stopHealthTimer()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in self?.healthTick() }
        healthTimer = timer
        healthTimerInterval = interval
        timer.resume()
    }

    private func healthTick() {
        let steady = TimeInterval(max(2, settings.healthIntervalSeconds))
        if state == .running || state == .unhealthy, healthTimerInterval != steady {
            scheduleHealthTimer(every: steady)
            return
        }
        runHealthCheck()
    }

    private func stopHealthTimer() {
        healthTimer?.cancel()
        healthTimer = nil
    }

    private func runHealthCheck() {
        guard isRunning, process != nil else { return }
        HealthChecker.check(server: effectiveConfig) { [weak self] ok in
            DispatchQueue.main.async { self?.handleHealthResult(ok) }
        }
    }

    private func handleHealthResult(_ ok: Bool) {
        guard isRunning, !stopping else { return }
        healthy = ok

        if ok {
            consecutiveHealthFailures = 0
            lastHealthyAt = Date()
            if state != .running {
                setState(.running)
                refreshListeningPorts()
            }
            return
        }

        // Grace period: a starting server has not bound its port yet.
        if state == .starting { return }

        consecutiveHealthFailures += 1
        if state == .running { setState(.unhealthy) }
        // Three misses in a row is a hung server, not a blip.
        if consecutiveHealthFailures >= 3, config.autoRestart {
            logs.note("health check failed \(consecutiveHealthFailures)x, restarting")
            consecutiveHealthFailures = 0
            stop(then: { [weak self] in self?.handleCrashRestart(reason: "unhealthy") })
        }
    }

    // MARK: - Restart policy

    private func handleCrashRestart(reason: String) {
        guard config.autoRestart else {
            setState(.stopped)
            return
        }
        // A server that stayed healthy for a while gets a clean slate.
        if let last = lastHealthyAt, Date().timeIntervalSince(last) > 30 {
            restartCount = 0
        }
        guard restartCount < settings.maxRestartAttempts else {
            lastError = "Gave up after \(restartCount) restart attempts (\(reason))"
            logs.note("giving up after \(restartCount) restart attempts")
            setState(.failed)
            return
        }

        restartCount += 1
        let delay = min(30.0, pow(2.0, Double(restartCount - 1)))
        setState(.restarting)
        logs.note("restart \(restartCount)/\(settings.maxRestartAttempts) in \(Int(delay))s (\(reason))")

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.state == .restarting else { return }
            self.manualStop = false
            self.spawn()
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func setState(_ new: ServerState) {
        guard state != new else { return }
        state = new
        if new == .stopped || new == .failed {
            portFallback = nil
            listeningPorts = []
            healthy = false
            pid = nil
            processMetrics = nil
            if new == .stopped { startedAt = nil }
        }
    }

    // MARK: - Process exit

    /// `waitpid` reports a raw status. Convert normal exits from `code << 8`
    /// and signals to the shell convention `128 + signal` before exposing them
    /// through the API or using them as the CLI exit status.
    static func normalizedProcessExitCode(_ rawStatus: Int32?) -> Int32? {
        guard let rawStatus else { return nil }
        let signal = rawStatus & 0x7F
        if signal == 0 { return (rawStatus >> 8) & 0xFF }
        if signal != 0x7F { return 128 + signal }
        return rawStatus
    }

    private func processExited(pid exitedPID: pid_t, rawStatus: Int32?) {
        guard let exited = process, exited.pid == exitedPID else { return }
        stopHealthTimer()
        let normalizedExitCode = Self.normalizedProcessExitCode(rawStatus)
        lastExitCode = normalizedExitCode
        pid = nil
        healthy = false
        processMetrics = nil
        process = nil

        let code = normalizedExitCode.map(String.init) ?? "signal"
        logs.note("process exited (\(code))")

        guard manualStop else {
            killWork?.cancel()
            killWork = nil
            handleCrashRestart(reason: "exit \(code)")
            return
        }
        manualStop = false
        // The shell is gone; what it started may still be closing. The stop
        // is over when the whole group is, SIGKILL included if it comes to that.
        ProcessGroup.waitUntilGone(exitedPID, timeout: 10) { [weak self] gone in
            guard let self else { return }
            if !gone { self.logs.note("process group \(exitedPID) is still alive 10s after its shell exited") }
            self.killWork?.cancel()
            self.killWork = nil
            self.stopping = false
            self.setState(.stopped)
            self.finishStop()
        }
    }
}
