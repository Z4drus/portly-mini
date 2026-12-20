import Darwin
import Foundation
import PortlyCore

/// Owns the config and one `ServerRuntime` per configured server. Single
/// source of truth for the control API and the config file. Main queue only.
final class Supervisor {
    private let store: ConfigStore
    private let clock: () -> Date
    private let logDirectory: URL
    private(set) var runtimes: [String: ServerRuntime] = [:]
    private var memoryLimitRestarts: [String: MemoryLimitRestartEvent] = [:]
    private let metricsQueue = DispatchQueue(label: "dev.portly.process-metrics", qos: .utility)
    private var metricsTimer: DispatchSourceTimer?
    private var runLimitTimer: DispatchSourceTimer?
    private var metricsSampleInFlight = false
    private var metricsSampleSequence = 0
    private var memoryLimitGuard = MemoryLimitGuard()

    var settings: PortlyConfig { store.config }

    /// `clock` drives the run limit, so a test can move time forward.
    init(
        store: ConfigStore,
        clock: @escaping () -> Date = Date.init,
        logDirectory: URL = PortlyPaths.logsDirectory
    ) {
        self.store = store
        self.clock = clock
        self.logDirectory = logDirectory
        syncRuntimes()
        store.onExternalChange = { [weak self] _ in
            self?.syncRuntimes()
        }
    }

    /// Watching the file and the timers: what the daemon needs, and a test
    /// driving the supervisor by hand does not.
    func startBackgroundWork() {
        store.startWatching()
        metricsTimer = repeatingTimer(every: 2) { [weak self] in self?.refreshProcessMetrics() }
        // Once a minute is precise enough for a limit counted in hours.
        runLimitTimer = repeatingTimer(every: 60) { [weak self] in
            guard let self else { return }
            self.enforceRunLimit(now: self.clock())
        }
    }

    private func repeatingTimer(every interval: TimeInterval, _ handler: @escaping () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler(handler: handler)
        timer.resume()
        return timer
    }

    // MARK: - Runtime bookkeeping

    private func syncRuntimes() {
        var seen = Set<String>()
        for project in store.config.projects {
            for server in project.servers {
                seen.insert(server.id)
                if let existing = runtimes[server.id] {
                    existing.apply(config: server, project: project, settings: store.config)
                } else {
                    let runtime = ServerRuntime(
                        config: server,
                        project: project,
                        settings: store.config,
                        clock: clock,
                        logDirectory: logDirectory
                    )
                    runtime.reservedPorts = { [weak self, weak runtime] in
                        guard let self else { return [] }
                        let others = self.store.config.projects.flatMap(\.servers).filter { $0.id != runtime?.id }
                        return Set(others.compactMap(\.port))
                    }
                    runtimes[server.id] = runtime
                }
            }
        }
        // A server removed from the config must not keep running.
        for (id, runtime) in runtimes where !seen.contains(id) {
            runtime.stop()
            runtimes.removeValue(forKey: id)
        }
    }

    private func refreshProcessMetrics() {
        guard !metricsSampleInFlight else { return }

        let targets = runtimes.compactMapValues { runtime in
            runtime.isRunning ? runtime.pid : nil
        }
        for runtime in runtimes.values where !runtime.isRunning {
            runtime.updateProcessMetrics(nil)
        }
        // Nothing running, nothing to sample: an idle daemon runs no `ps`.
        guard !targets.isEmpty else { return }

        metricsSampleInFlight = true
        metricsSampleSequence &+= 1
        // `ps` every two seconds; the listener ports, one `lsof`, every ten.
        let includeListeningPorts = metricsSampleSequence.isMultiple(of: 5)
        let rootProcessIDs = Set(targets.values)
        metricsQueue.async { [weak self] in
            let sample = ProcessMetricsSampler.sample(rootProcessIDs: rootProcessIDs)
            let listeners = includeListeningPorts ? PortInspector.listenerPortsByPID() : nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.metricsSampleInFlight = false
                for (serverID, sampledPID) in targets {
                    guard let runtime = self.runtimes[serverID], runtime.pid == sampledPID else { continue }
                    runtime.updateProcessMetrics(sample[sampledPID])
                    if let listeners { runtime.refreshListeningPorts(listenerPortsByPID: listeners) }
                }
                self.evaluateMemoryLimits(samples: sample, targets: targets)
            }
        }
    }

    private func evaluateMemoryLimits(
        samples: [Int32: ProcessMetrics],
        targets: [String: Int32],
        now: Date = Date()
    ) {
        let projectIDs = Set(store.config.projects.map(\.id))
        memoryLimitGuard.removeProjects(except: projectIDs)
        memoryLimitRestarts = memoryLimitRestarts.filter { projectIDs.contains($0.key) }

        for project in store.config.projects {
            let running = runtimes(inProject: project.id).filter(\.isRunning)
            let footprint = running.reduce(UInt64(0)) { total, runtime in
                guard let rootPID = targets[runtime.id], let metrics = samples[rootPID] else { return total }
                return total + metrics.memoryBytes
            }
            let limit = project.effectiveMemoryLimit(global: store.config.globalMemoryLimitBytes)
            guard memoryLimitGuard.shouldRestart(
                projectID: project.id,
                footprintBytes: footprint,
                limitBytes: limit,
                hasRunningServers: !running.isEmpty
            ), let limit else { continue }

            memoryLimitRestarts[project.id] = MemoryLimitRestartEvent(timestamp: now, footprintBytes: footprint)
            for runtime in running {
                runtime.restartForMemoryLimit(projectFootprintBytes: footprint, limitBytes: limit)
            }
        }
    }

    func runtimes(inProject id: String) -> [ServerRuntime] {
        guard let project = store.config.project(id: id) else { return [] }
        return project.servers.compactMap { runtimes[$0.id] }
    }

    // MARK: - Run limit

    /// Stops every server whose run limit has passed at `now`, then removes
    /// its build cache once its process group is gone. Called once a minute.
    func enforceRunLimit(now: Date) {
        let hours = store.config.maxRunHours
        guard RunLimit.seconds(forHours: hours) != nil else { return }
        let limit = RunLimit.describe(hours: hours)
        for runtime in runtimes.values {
            guard let deadline = runtime.stopsAt, now >= deadline else { continue }
            runtime.stopForRunLimit(limit: limit) { [weak self, weak runtime] in
                guard let self, let runtime else { return }
                self.removeBuildCache(of: runtime)
            }
        }
    }

    private func removeBuildCache(of runtime: ServerRuntime) {
        let names = store.config.expiryCleanup
        guard !names.isEmpty else { return }
        let directory = runtime.workingDirectory
        let busy = directoryUser(of: BuildCacheCleanup.canonical(directory), excluding: runtime)
        runtime.beginBuildCacheCleanup()
        DispatchQueue.global(qos: .utility).async {
            let outcome = BuildCacheCleanup.clean(directory: directory, names: names, busy: busy)
            DispatchQueue.main.async {
                for removal in outcome.removed {
                    runtime.note("removed \(BuildCacheCleanup.describe(removal)) from \(directory)")
                }
                for kept in outcome.kept {
                    runtime.note("kept \(kept.name): \(kept.reason)")
                }
                runtime.finishBuildCacheCleanup(removed: outcome.removed.map(\.name))
            }
        }
    }

    /// Who else works in `directory` right now, worded for the log, or nil.
    private func directoryUser(of directory: String, excluding runtime: ServerRuntime) -> String? {
        if let other = runtimes.values.first(where: {
            $0 !== runtime && $0.isRunning && BuildCacheCleanup.canonical($0.workingDirectory) == directory
        }) {
            return "\(other.projectName)/\(other.config.name) is running in the same directory"
        }
        if let job = TemporaryJobCenter.shared.jobs.values.first(where: {
            $0.isRunning && BuildCacheCleanup.canonical($0.directory) == directory
        }) {
            return "temporary job \(job.id) is running in the same directory"
        }
        return nil
    }

    // MARK: - Status

    var status: PortlyStatus {
        PortlyStatus(
            version: portlyVersion,
            apiPort: store.config.apiPort,
            globalMemoryLimitBytes: store.config.globalMemoryLimitBytes,
            projects: store.config.projects.map { project in
                let memoryRestart = memoryLimitRestarts[project.id]
                return ProjectStatus(
                    id: project.id,
                    name: project.name,
                    root: project.root,
                    servers: project.servers.compactMap { runtimes[$0.id]?.status },
                    memoryLimitMode: project.memoryLimitMode,
                    memoryLimitBytes: project.memoryLimitBytes,
                    effectiveMemoryLimitBytes: project.effectiveMemoryLimit(global: store.config.globalMemoryLimitBytes),
                    lastMemoryRestartAt: memoryRestart?.timestamp,
                    lastMemoryRestartBytes: memoryRestart?.footprintBytes
                )
            },
            temporaryJobs: TemporaryJobCenter.shared.statuses
        )
    }

    // MARK: - Startup and shutdown

    /// A daemon that crashed leaves its servers running: they sit in their
    /// own sessions, and nothing tells them their supervisor is gone. The next
    /// daemon does not adopt them on its own, as Portly never takes over a
    /// listener automatically; it says, in the log of each configured server
    /// whose port is held, how to move it back under Portly.
    func reportForeignListeners() {
        let configured = store.config.projects.flatMap { project in
            project.servers.compactMap { server in server.port.map { (port: $0, project: project, server: server) } }
        }
        guard !configured.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let listeners = Dictionary(PortInspector.listeners().map { ($0.port, $0) }, uniquingKeysWith: { first, _ in first })
            DispatchQueue.main.async {
                guard let self else { return }
                for entry in configured {
                    guard let listener = listeners[entry.port], let runtime = self.runtimes[entry.server.id],
                          !runtime.isRunning else { continue }
                    let name = "\(entry.project.name)/\(entry.server.name)"
                    let message = "port \(entry.port) is held by \(listener.command) (pid \(listener.pid)) outside Portly, "
                        + "perhaps left by an earlier portlyd; 'portly take-over \(name)' moves it under Portly"
                    runtime.note(message)
                    DaemonLog.write("\(name): \(message)")
                }
            }
        }
    }

    /// Stops every server and its action, then calls `completion` once their
    /// process groups and `otherGroups` (the temporary jobs being stopped) are
    /// gone, or after `timeout` with whatever is left killed.
    func terminateEverything(
        alsoWaitingFor otherGroups: [pid_t],
        timeout: TimeInterval = 8,
        completion: @escaping () -> Void
    ) {
        for runtime in runtimes.values {
            runtime.terminateAction()
            if runtime.isRunning { runtime.stop() }
        }
        let deadline = Date().addingTimeInterval(timeout)
        func poll() {
            let pending = (runtimes.values.flatMap(\.liveProcessGroups) + otherGroups).filter(ProcessGroup.isAlive)
            if pending.isEmpty, !runtimes.values.contains(where: \.isRunning) {
                completion()
            } else if Date() >= deadline {
                // Anything still alive gets a hard kill so no port stays held.
                pending.forEach { ProcessGroup.signal($0, SIGKILL) }
                completion()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: poll)
            }
        }
        poll()
    }

    // MARK: - Config mutations

    func addProject(
        name: String,
        root: String,
        memoryLimitMode: MemoryLimitMode = .inherit,
        memoryLimitBytes: UInt64? = nil
    ) -> Project {
        let project = Project(
            name: name,
            root: NSString(string: root).expandingTildeInPath,
            memoryLimitMode: memoryLimitMode,
            memoryLimitBytes: memoryLimitBytes
        )
        store.mutate { $0.projects.append(project) }
        syncRuntimes()
        return project
    }

    func updateGlobalMemoryLimit(_ bytes: UInt64?) {
        memoryLimitGuard.resetAll()
        store.mutate { $0.globalMemoryLimitBytes = bytes }
        syncRuntimes()
    }

    func updateProjectMemoryLimit(projectID: String, mode: MemoryLimitMode, bytes: UInt64?) {
        memoryLimitGuard.reset(projectID: projectID)
        store.mutate { config in
            guard let index = config.projects.firstIndex(where: { $0.id == projectID }) else { return }
            config.projects[index].memoryLimitMode = mode
            config.projects[index].memoryLimitBytes = mode == .custom ? bytes : nil
        }
        syncRuntimes()
    }

    /// Applies `update`, or throws the first value out of range, in which
    /// case nothing changes.
    func updateSettings(_ update: PortlyAPI.UpdateSettingsRequest) throws {
        let next = try store.config.applying(update)
        store.mutate { $0 = next }
        syncRuntimes()
    }

    func removeProject(id: String) {
        runtimes(inProject: id).forEach { $0.stop() }
        store.mutate { config in
            config.projects.removeAll { $0.id == id }
        }
        syncRuntimes()
    }

    @discardableResult
    func addServer(projectID: String, server: ServerConfig) -> ServerConfig? {
        var added: ServerConfig?
        store.mutate { config in
            guard let idx = config.projects.firstIndex(where: { $0.id == projectID }) else { return }
            config.projects[idx].servers.append(server)
            added = server
        }
        syncRuntimes()
        return added
    }

    func updateServer(_ server: ServerConfig) {
        store.mutate { config in
            for (pIdx, project) in config.projects.enumerated() {
                if let sIdx = project.servers.firstIndex(where: { $0.id == server.id }) {
                    config.projects[pIdx].servers[sIdx] = server
                    return
                }
            }
        }
        syncRuntimes()
    }

    func removeServer(id: String) {
        runtimes[id]?.stop()
        store.mutate { config in
            for (pIdx, project) in config.projects.enumerated() {
                if project.servers.contains(where: { $0.id == id }) {
                    config.projects[pIdx].servers.removeAll { $0.id == id }
                    return
                }
            }
        }
        syncRuntimes()
    }

    // MARK: - Resolution helpers

    func resolveServer(_ query: String) -> ServerRuntime? {
        guard let hit = store.config.resolveServer(query) else { return nil }
        return runtimes[hit.server.id]
    }

    func resolveProject(_ query: String) -> Project? {
        store.config.resolveProject(query)
    }

    private func server(configuredOn port: Int, excluding serverID: String? = nil) -> (project: Project, server: ServerConfig)? {
        for project in store.config.projects {
            if let server = project.servers.first(where: { $0.port == port && $0.id != serverID }) {
                return (project, server)
            }
        }
        return nil
    }

    /// The only configured-port clash worth refusing: a server that holds the
    /// port *right now*. Two projects may share a configured port, because old
    /// projects pile up and the one that last used 3000 months ago should not
    /// keep it from everything since. Whoever starts second is handled where it
    /// matters, at start: `ServerRuntime.spawn` moves to the next free port or
    /// fails with the occupant's name.
    func runningServer(configuredOn port: Int, excluding serverID: String? = nil) -> (project: Project, server: ServerConfig)? {
        for project in store.config.projects {
            for server in project.servers where server.id != serverID {
                // The port it really took, which is not the configured one
                // when it had to fall back to a free port at start.
                guard let runtime = runtimes[server.id], runtime.isRunning,
                      runtime.effectivePort == port else { continue }
                return (project, server)
            }
        }
        return nil
    }

    func nextAvailablePort(startingAt start: Int = 3000, excluding serverID: String? = nil) -> Int {
        for port in max(1, start)...65_535 {
            if server(configuredOn: port, excluding: serverID) == nil, PortInspector.occupant(of: port) == nil {
                return port
            }
        }
        return start
    }

    // MARK: - Ports

    func occupant(of port: Int) -> PortOccupant? {
        guard let found = PortInspector.occupant(of: port) else { return nil }
        let owned = runtimes.values.first { $0.pid == found.pid || ($0.config.port == port && $0.isRunning) }
        let container = DockerPortInspector.container(publishing: port)
        return PortOccupant(
            port: port,
            pid: found.pid,
            command: found.command,
            user: found.user,
            ownedByPortly: owned != nil,
            serverID: owned?.id,
            dockerContainerID: container?.id,
            dockerContainerName: container?.name,
            dockerComposeProject: container?.composeProject,
            dockerComposeService: container?.composeService
        )
    }
}
