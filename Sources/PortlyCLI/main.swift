import ArgumentParser
import Darwin
import Foundation
import PortlyCore

// MARK: - Shared helpers

struct GlobalOptions: ParsableArguments {
    @Flag(name: .long, help: "Print raw JSON instead of a human summary.")
    var json = false

    @Option(name: .long, help: "Override the control API port.")
    var apiPort: Int?
}

func client(_ options: GlobalOptions) throws -> PortlyClient {
    try PortlyClient(port: options.apiPort)
}

func emit<T: Codable>(_ value: T, json: Bool, human: (T) -> String) {
    if json {
        let data = (try? PortlyAPI.encoder().encode(value)) ?? Data()
        print(String(decoding: data, as: UTF8.self))
    } else {
        print(human(value))
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("Error: " + message + "\n").utf8))
    exit(1)
}

extension ServerStatus {
    var stateGlyph: String {
        switch state {
        case .running: return "●"
        case .starting, .restarting: return "◐"
        case .unhealthy: return "◍"
        case .failed: return "✕"
        case .stopped: return "○"
        }
    }

    /// `stops in 3h12` while the run limit counts down.
    var stopsIn: String? {
        stopsAt.map { "stops in \(RunLimit.remaining($0.timeIntervalSinceNow))" }
    }

    /// The state, or why the run limit stopped the server.
    var stateDescription: String {
        if state == .stopped, let stopReason { return stopReason }
        return state.rawValue
    }

    var detailedLine: String {
        let port = self.port.map { ":\($0)" } ?? ""
        let uptime = startedAt.map { " up \(Int(Date().timeIntervalSince($0)))s" } ?? ""
        let stops = stopsIn.map { " \($0)" } ?? ""
        let restarts = restartCount > 0 ? " restarts:\(restartCount)" : ""
        let cpu = cpuPercent.map { " cpu:\($0.formatted(.number.precision(.fractionLength(1))))%" } ?? ""
        let memory = memoryBytes.map { " footprint:\(ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .memory))" } ?? ""
        let resident = residentMemoryBytes.map { " resident:\(ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .memory))" } ?? ""
        let processes = processCount.map { " processes:\($0)" } ?? ""
        let exitCode = lastExitCode.map { " exit:\($0)" } ?? ""
        return "  \(stateGlyph) \(name)\(port)  \(stateDescription)\(uptime)\(stops)\(exitCode)\(cpu)\(memory)\(resident)\(processes)\(restarts)"
    }
}

private struct NamedServerStatus {
    let name: String
    let status: ServerStatus
}

private func namedServers(in status: PortlyStatus) -> [NamedServerStatus] {
    status.projects.flatMap { project in
        project.servers.map { NamedServerStatus(name: "\(project.name)/\($0.name)", status: $0) }
    }
}

private func compactLine(_ item: NamedServerStatus, nameWidth: Int) -> String {
    let server = item.status
    let name = item.name.padding(toLength: nameWidth, withPad: " ", startingAt: 0)
    let port = server.port.map { ":\($0)" } ?? "no port"
    let stops = server.stopsIn.map { "  \($0)" } ?? ""

    switch server.state {
    case .running:
        return "\(server.stateGlyph) \(name)  \(port)\(stops)"
    case .starting, .restarting:
        return "\(server.stateGlyph) \(name)  \(port)  \(server.state.rawValue)\(stops)"
    case .unhealthy, .failed:
        let error = server.lastError.map { message -> String in
            let normalized = message.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let concise = normalized.count > 100 ? String(normalized.prefix(97)) + "…" : normalized
            return concise.isEmpty ? "" : " — \(concise)"
        } ?? ""
        return "\(server.stateGlyph) \(name)  \(port)  \(server.state.rawValue)\(error)"
    case .stopped:
        return "\(server.stateGlyph) \(name)  \(port)  \(server.stateDescription)"
    }
}

// MARK: - Temporary jobs rendering

extension TemporaryJobStatus {
    var glyph: String {
        switch state {
        case .running: return "◐"
        case .succeeded: return "✓"
        case .failed, .timedOut: return "✕"
        case .stopped: return "○"
        }
    }

    var outcome: String {
        switch state {
        case .running: return "running"
        case .succeeded: return "succeeded"
        case .failed: return "failed"
        case .timedOut: return "timed-out"
        case .stopped: return "stopped"
        }
    }

    /// `◐ tmp_1a2b3c4d  pnpm run build  running 12s · timeout 30m`
    var line: String {
        let elapsed = elapsedSeconds.map { " \(Int($0))s" } ?? ""
        let timeout = state == .running ? " · timeout \(TemporaryTimeout.display(timeoutSeconds))" : ""
        let exit = exitCode.map { " · exit \($0)" } ?? ""
        let listening = url.map { " · \($0)" } ?? ""
        return "\(glyph) \(id)  \(name)  \(outcome)\(elapsed)\(timeout)\(exit)\(listening)"
    }
}

private func renderTemporaryJobs(_ jobs: [TemporaryJobStatus], onlyRunning: Bool) -> [String] {
    let shown = onlyRunning ? jobs.filter { $0.state == .running } : jobs
    guard !shown.isEmpty else { return [] }
    return ["", "Temporary jobs"] + shown.map { "  " + $0.line }
}

func renderCompact(_ status: PortlyStatus) -> String {
    let servers = namedServers(in: status)
    guard !servers.isEmpty else {
        let jobs = renderTemporaryJobs(status.temporaryJobs, onlyRunning: true)
        return "No servers configured. Add a project and a server for long-lived work, or 'portly temp' for a one-off command."
            + jobs.joined(separator: "\n")
    }

    let runningCount = servers.filter { $0.status.state == .running }.count
    let transitioningCount = servers.filter { [.starting, .restarting].contains($0.status.state) }.count
    let problemCount = servers.filter { [.unhealthy, .failed].contains($0.status.state) }.count
    let stoppedCount = servers.filter { $0.status.state == .stopped }.count
    let visible = servers.filter { $0.status.state != .stopped }

    var summary = ["\(runningCount) running"]
    if transitioningCount > 0 {
        summary.append("\(transitioningCount) starting")
    }
    summary.append("\(problemCount) problem\(problemCount == 1 ? "" : "s")")
    summary.append("\(stoppedCount) stopped")

    let runningJobs = status.temporaryJobs.filter { $0.state == .running }.count
    if runningJobs > 0 {
        summary.append("\(runningJobs) temporary job\(runningJobs == 1 ? "" : "s")")
    }
    let jobs = renderTemporaryJobs(status.temporaryJobs, onlyRunning: true)

    guard !visible.isEmpty else {
        return summary.joined(separator: " · ") + "\n\nNo active servers." + jobs.joined(separator: "\n")
    }

    let nameWidth = visible.map(\.name.count).max() ?? 0
    let lines = visible.map { compactLine($0, nameWidth: nameWidth) }
    return ([summary.joined(separator: " · "), "", lines.joined(separator: "\n")] + jobs).joined(separator: "\n")
}

func renderDetailed(_ status: PortlyStatus) -> String {
    guard !status.projects.isEmpty else {
        return "Nothing configured yet. Add a project and a server to get started."
            + renderTemporaryJobs(status.temporaryJobs, onlyRunning: false).joined(separator: "\n")
    }
    var out: [String] = []
    for project in status.projects {
        let limit = project.effectiveMemoryLimitBytes.map { MemorySize.display($0) } ?? "off"
        let source = project.memoryLimitMode == .inherit ? "global" : project.memoryLimitMode.rawValue
        out.append("\(project.name)  (\(project.id))  memory-limit:\(limit) [\(source)]")
        if let restartedAt = project.lastMemoryRestartAt, let usage = project.lastMemoryRestartBytes {
            out.append("  ↻ memory guard restarted at \(restartedAt.formatted()) using \(MemorySize.display(usage))")
        }
        if project.servers.isEmpty {
            out.append("  no servers")
        } else {
            out.append(contentsOf: project.servers.map(\.detailedLine))
        }
        out.append("")
    }
    out.append(contentsOf: renderTemporaryJobs(status.temporaryJobs, onlyRunning: false).drop(while: \.isEmpty))
    return out.joined(separator: "\n").trimmingCharacters(in: .newlines)
}

// MARK: - Root

struct Portly: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "portly",
        abstract: "Control Portly Mini, the headless dev server supervisor for macOS.",
        discussion: """
        Portly keeps local dev servers running on fixed ports, restarts them when \
        they crash, and exposes everything through this CLI so an agent can drive it. \
        A server stops after maxRunHours (24 by default) since its last start, and \
        its .next folder is removed; 'portly start' brings it back.

        Every command starts the portlyd daemon if it is not already running.
        """,
        version: portlyVersion,
        subcommands: [
            Status.self, Start.self, Stop.self, Restart.self, Action.self, Logs.self,
            Temp.self, Wait.self, Jobs.self, AddProject.self, AddServer.self, UpdateServer.self,
            MemoryLimit.self, Remove.self, TakeOver.self, Port.self, KillPort.self, Quit.self, Config.self,
        ],
        defaultSubcommand: Status.self
    )
}

// MARK: - Status

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show active servers and problems compactly.",
        discussion: "Use --details for every configured server, IDs, uptime, and resource metrics. --json always returns the complete machine-readable status.",
        aliases: ["list", "ls"]
    )

    @OptionGroup var options: GlobalOptions

    @Flag(name: .long, help: "Show every configured server, IDs, uptime, and resource metrics.")
    var details = false

    func run() throws {
        do {
            let status = try client(options).get("status", as: PortlyStatus.self)
            emit(status, json: options.json) { details ? renderDetailed($0) : renderCompact($0) }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

// MARK: - Lifecycle

struct TargetOptions: ParsableArguments {
    @Argument(help: "Server name or id. Use \"project/server\" to disambiguate.")
    var server: String?

    @Option(name: .long, help: "Act on every server in this project instead.")
    var project: String?
}

private func runAction(_ path: String, _ target: TargetOptions, _ options: GlobalOptions) {
    let body = PortlyAPI.TargetRequest(server: target.server, project: target.project)
    do {
        let response = try client(options).post(path, body, as: PortlyAPI.ActionResponse.self)
        emit(response, json: options.json) { $0.message }
    } catch {
        fail(error.localizedDescription)
    }
}

struct Start: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Start a server, or a whole project.")
    @OptionGroup var target: TargetOptions
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard target.server != nil || target.project != nil else {
            fail("Pass a server name, or --project <name>.")
        }
        runAction("start", target, options)
    }
}

struct Stop: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Stop a server, a project, a temporary job, or everything.")
    @OptionGroup var target: TargetOptions
    @OptionGroup var options: GlobalOptions

    @Flag(name: .long, help: "Stop every server Portly manages.")
    var all = false

    func run() throws {
        guard all || target.server != nil || target.project != nil else {
            fail("Pass a server name, a temporary job id, --project <name>, or --all.")
        }
        // A job id from `portly temp` stops the job, not a server.
        if let id = target.server, id.hasPrefix("tmp_") {
            do {
                let job = try client(options).post("temporary/stop", PortlyAPI.TemporaryJobRequest(id: id), as: TemporaryJobStatus.self)
                emit(job, json: options.json) { "Stopping \($0.id) (\($0.name))" }
            } catch {
                fail(error.localizedDescription)
            }
            return
        }
        runAction("stop", target, options)
    }
}

struct Restart: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Restart a server or a project.")
    @OptionGroup var target: TargetOptions
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard target.server != nil || target.project != nil else {
            fail("Pass a server name, or --project <name>.")
        }
        runAction("restart", target, options)
    }
}

struct Action: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "action",
        abstract: "Run a configured server action beside the server, without restarting it.",
        discussion: "The action runs in the server's working directory with its environment, and its output goes to the server's logs. Read them with 'portly logs <server>'."
    )

    @Argument(help: "Server name or id. Use project/server to disambiguate.")
    var server: String

    @Argument(help: "Configured action name, for example clear-cache.")
    var action: String

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let body = PortlyAPI.RunServerActionRequest(server: server, action: action)
        do {
            let response = try client(options).post("actions/run", body, as: PortlyAPI.ActionResponse.self)
            emit(response, json: options.json) { $0.message }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

// MARK: - Logs

struct Logs: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Print the recent output of a server or a temporary job.")

    @Argument(help: "Server name or id, or a temporary job id.")
    var server: String

    @Option(name: .shortAndLong, help: "Number of lines to show.")
    var tail: Int = 200

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let escaped = server.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? server
        do {
            let response = try client(options).get("logs?server=\(escaped)&tail=\(tail)", as: PortlyAPI.LogsResponse.self)
            emit(response, json: options.json) { $0.lines.joined(separator: "\n") }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

// MARK: - Temporary jobs

struct Temp: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "temp",
        abstract: "Run a bounded command under Portly without creating a project.",
        discussion: """
        For builds, tests, code generation, previews and other one-off work. The \
        command starts right away in its own PTY and the job id is printed; use \
        'portly wait <id>' to block until it ends and get its output and exit code, \
        'portly logs <id>' to peek meanwhile, 'portly stop <id>' to end it early. \
        At the timeout the whole process group is killed and the job exits with 124.
        """,
        aliases: ["temporary", "run-temp"]
    )

    @Argument(help: "Command to run through a login shell, for example 'pnpm run build'.")
    var command: String

    @Option(name: .long, help: "Short label for the job. Defaults to the command.")
    var name: String?

    @Option(name: .long, help: "Working directory. Defaults to the current directory.")
    var path = FileManager.default.currentDirectoryPath

    @Option(name: .long, help: "Port the command listens on; exported as PORT and refused when busy.")
    var port: Int?

    @Option(name: .long, help: "Maximum runtime: seconds or a value such as 30s, 10m, or 2h.")
    var timeout = "30m"

    @Option(name: .long, parsing: .upToNextOption, help: "Environment variables as KEY=VALUE.")
    var env: [String] = []

    @Flag(name: .long, help: "Wait for the job and print its output, as 'portly wait' would.")
    var wait = false

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { fail("Missing command. Example: portly temp 'pnpm run build'") }
        guard let timeoutSeconds = TemporaryTimeout.parse(timeout) else {
            fail("Bad --timeout '\(timeout)'. Use 30s, 10m, 2h, or seconds up to 7 days")
        }
        var parsedEnvironment: [String: String] = [:]
        for entry in env {
            let parts = entry.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { fail("Bad --env value '\(entry)', expected KEY=VALUE") }
            parsedEnvironment[String(parts[0])] = String(parts[1])
        }
        let label = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = PortlyAPI.RunTemporaryRequest(
            name: (label?.isEmpty == false ? label : nil) ?? trimmed,
            command: trimmed,
            directory: path,
            port: port,
            env: parsedEnvironment.isEmpty ? nil : parsedEnvironment,
            timeoutSeconds: timeoutSeconds
        )
        let job: TemporaryJobStatus
        do {
            job = try client(options).post("temporary/run", body, as: TemporaryJobStatus.self)
        } catch {
            fail(error.localizedDescription)
        }
        if wait {
            try Wait.waitAndReport(id: job.id, tail: 500, printLogs: true, options: options)
        } else {
            emit(job, json: options.json) { $0.id }
        }
    }
}

struct Wait: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "wait",
        abstract: "Wait for a temporary job and exit with its exit code.",
        discussion: "The job keeps running under Portly if this command is interrupted. A finished job stays readable for one hour."
    )

    @Argument(help: "Job id returned by 'portly temp'.")
    var id: String

    @Option(name: .shortAndLong, help: "Captured log lines to print once the job is done.")
    var tail = 500

    @Flag(name: .customLong("no-logs"), help: "Print only the result line.")
    var noLogs = false

    @OptionGroup var options: GlobalOptions

    func run() throws {
        try Wait.waitAndReport(id: id, tail: tail, printLogs: !noLogs, options: options)
    }

    /// Polls until the job ends, prints its log and a summary, then exits with
    /// the job's exit code so a script can chain on it.
    static func waitAndReport(id: String, tail: Int, printLogs: Bool, options: GlobalOptions) throws -> Never {
        let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? id
        var job: TemporaryJobStatus
        do {
            job = try client(options).get("temporary/status?id=\(escaped)", as: TemporaryJobStatus.self)
            while !job.state.isFinished {
                Thread.sleep(forTimeInterval: 0.25)
                job = try client(options).get("temporary/status?id=\(escaped)", as: TemporaryJobStatus.self)
            }
            if options.json {
                emit(job, json: true) { _ in "" }
            } else {
                if printLogs {
                    // The last bytes reach the log a moment after the exit.
                    Thread.sleep(forTimeInterval: 0.15)
                    let count = min(max(tail, 1), 5_000)
                    let logs = try client(options).get("logs?server=\(escaped)&tail=\(count)", as: PortlyAPI.LogsResponse.self)
                    if !logs.lines.isEmpty { print(logs.lines.joined(separator: "\n")) }
                }
                print(jobSummary(job))
            }
        } catch {
            fail(error.localizedDescription)
        }
        Darwin.exit(job.processExitCode)
    }

    private static func jobSummary(_ job: TemporaryJobStatus) -> String {
        let elapsed = job.elapsedSeconds.map { String(format: "%.1fs", $0) } ?? "unknown duration"
        let exitCode = job.exitCode.map { " · exit \($0)" } ?? ""
        switch job.state {
        case .succeeded: return "✓ \(job.id) succeeded · \(elapsed)\(exitCode)"
        case .failed: return "✕ \(job.id) failed · \(elapsed)\(exitCode)"
        case .timedOut: return "✕ \(job.id) timed out after \(TemporaryTimeout.display(job.timeoutSeconds))"
        case .stopped: return "○ \(job.id) stopped · \(elapsed)"
        case .running: return "◐ \(job.id) running"
        }
    }
}

struct Jobs: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "jobs",
        abstract: "List the temporary jobs of this Portly session.",
        discussion: "Running jobs first, then the ones finished in the last hour."
    )

    @OptionGroup var options: GlobalOptions

    func run() throws {
        do {
            let response = try client(options).get("temporary/list", as: PortlyAPI.TemporaryJobListResponse.self)
            emit(response, json: options.json) { list in
                guard !list.jobs.isEmpty else { return "No temporary jobs. Start one with 'portly temp <command>'." }
                return list.jobs.map(\.line).joined(separator: "\n")
            }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

// MARK: - Config mutations

struct AddProject: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add-project",
        abstract: "Register a project folder."
    )

    @Option(name: .long, help: "Project name.")
    var name: String

    @Option(name: .long, help: "Absolute path to the project folder.")
    var path: String

    // Accepted and ignored: agents used to the Portly app still pass them.
    @Option(name: .long, help: .hidden)
    var icon: String?

    @Option(name: .long, help: .hidden)
    var color: String?

    @Option(name: .long, help: "Project memory policy: inherit, off, or a size such as 5GB.")
    var memoryLimit: String?

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let selection = memoryLimit.map { parseMemoryLimit($0, allowInherit: true) }
        let body = PortlyAPI.AddProjectRequest(
            name: name,
            root: path,
            memoryLimitMode: selection?.mode,
            memoryLimitBytes: selection?.bytes
        )
        do {
            let project = try client(options).post("projects/add", body, as: Project.self)
            emit(project, json: options.json) { "Added project \($0.name) (\($0.id))" }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

struct MemoryLimit: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "memory-limit",
        abstract: "Show or configure automatic project restarts by memory footprint.",
        discussion: "Without a project, the value becomes the global default. A project accepts inherit, off, or a custom size. Limits trigger after three consecutive samples, then sampling starts fresh on the replacement processes.",
        aliases: ["ram-limit"]
    )

    @Argument(help: "A size such as 5GB/5Go, off, or inherit for a project.")
    var value: String?

    @Option(name: .long, help: "Project name or ID. Omit to configure the global default.")
    var project: String?

    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard let value else {
            do {
                let status = try client(options).get("status", as: PortlyStatus.self)
                emit(status, json: options.json, human: renderMemoryLimits)
            } catch {
                fail(error.localizedDescription)
            }
            return
        }

        let selection = parseMemoryLimit(value, allowInherit: project != nil)
        let body = PortlyAPI.UpdateMemoryLimitRequest(
            project: project,
            mode: selection.mode,
            bytes: selection.bytes
        )
        do {
            let response = try client(options).post("memory-limit", body, as: PortlyAPI.ActionResponse.self)
            emit(response, json: options.json) { $0.message }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

private func parseMemoryLimit(_ raw: String, allowInherit: Bool) -> (mode: MemoryLimitMode, bytes: UInt64?) {
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if ["off", "disabled", "none"].contains(value) { return (.disabled, nil) }
    if value == "inherit" {
        guard allowInherit else { fail("The global memory limit cannot inherit; use a size or off") }
        return (.inherit, nil)
    }
    guard let bytes = MemorySize.parse(value) else {
        fail("Bad memory limit '\(raw)'. Use a value from 128MB to 1TB, for example 5GB, or use off")
    }
    return (.custom, bytes)
}

private func renderMemoryLimits(_ status: PortlyStatus) -> String {
    var lines = ["Global: \(status.globalMemoryLimitBytes.map(MemorySize.display) ?? "off")"]
    for project in status.projects {
        let effective = project.effectiveMemoryLimitBytes.map(MemorySize.display) ?? "off"
        let policy: String
        switch project.memoryLimitMode {
        case .inherit: policy = "inherit"
        case .disabled: policy = "off"
        case .custom: policy = project.memoryLimitBytes.map(MemorySize.display) ?? "invalid"
        }
        lines.append("\(project.name): \(policy) → \(effective)")
    }
    return lines.joined(separator: "\n")
}

struct AddServer: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add-server",
        abstract: "Add a server to a project."
    )

    @Option(name: .long, help: "Project name or id.")
    var project: String

    @Option(name: .long, help: "Server name, for example \"web\".")
    var name: String

    @Option(name: .long, help: "Command to run, executed through a login shell.")
    var command: String

    @Option(name: .long, help: "Port the server listens on.")
    var port: Int?

    @Option(name: .long, help: "Working directory, relative to the project folder or absolute.")
    var directory: String?

    @Option(name: .long, help: "Health check path or URL, for example /api/health.")
    var healthUrl: String?

    @Option(name: .long, parsing: .upToNextOption, help: "Environment variables as KEY=VALUE.")
    var env: [String] = []

    @Option(name: .customLong("action"), parsing: .upToNextOption, help: "Maintenance actions as NAME=COMMAND.")
    var actions: [String] = []

    @Flag(name: .long, inversion: .prefixedNo, help: "Restart automatically after a crash.")
    var autoRestart = true

    @Flag(name: .long, help: "Start the server right after adding it.")
    var start = false

    @OptionGroup var options: GlobalOptions

    func run() throws {
        var parsedEnv: [String: String] = [:]
        for entry in env {
            let parts = entry.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { fail("Bad --env value '\(entry)', expected KEY=VALUE") }
            parsedEnv[String(parts[0])] = String(parts[1])
        }
        let parsedActions = parseServerActions(actions)
        let body = PortlyAPI.AddServerRequest(
            project: project, name: name, command: command, port: port,
            directory: directory, env: parsedEnv.isEmpty ? nil : parsedEnv,
            healthURL: healthUrl, healthStatus: nil,
            autoRestart: autoRestart, actions: parsedActions.isEmpty ? nil : parsedActions, start: start
        )
        do {
            let server = try client(options).post("servers/add", body, as: ServerConfig.self)
            emit(server, json: options.json) { "Added server \($0.name) (\($0.id))" }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

struct UpdateServer: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "update-server",
        abstract: "Change an existing server's settings."
    )

    @Argument(help: "Server name or id.")
    var server: String

    @Option(name: .long) var name: String?
    @Option(name: .long) var command: String?
    @Option(name: .long) var port: Int?
    @Option(name: .long) var directory: String?
    @Option(name: .long) var healthUrl: String?

    @Option(name: .customLong("action"), parsing: .upToNextOption, help: "Replace maintenance actions with NAME=COMMAND values.")
    var actions: [String] = []

    @Flag(name: .long, help: "Remove every configured action.")
    var clearActions = false

    @Flag(name: .long, inversion: .prefixedNo, help: "Restart automatically after a crash.")
    var autoRestart: Bool?

    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard actions.isEmpty || !clearActions else {
            fail("Pass --action values or --clear-actions, not both")
        }
        var body = PortlyAPI.UpdateServerRequest(server: server)
        body.name = name
        body.command = command
        body.port = port
        body.directory = directory
        body.healthURL = healthUrl
        body.autoRestart = autoRestart
        if clearActions {
            body.actions = []
        } else if !actions.isEmpty {
            body.actions = parseServerActions(actions)
        }
        do {
            let updated = try client(options).post("servers/update", body, as: ServerConfig.self)
            emit(updated, json: options.json) { "Updated \($0.name)" }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

private func parseServerActions(_ values: [String]) -> [ServerAction] {
    var seen = Set<String>()
    return values.map { entry in
        let parts = entry.split(separator: "=", maxSplits: 1)
        guard parts.count == 2 else { fail("Bad --action value '\(entry)', expected NAME=COMMAND") }
        let name = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
        let command = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !command.isEmpty else {
            fail("Bad --action value '\(entry)', name and command cannot be empty")
        }
        let key = name.lowercased()
        guard seen.insert(key).inserted else { fail("Duplicate --action name '\(name)'") }
        return ServerAction(name: name, command: command)
    }
}

struct Remove: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Remove a server or a project.")

    @Argument(help: "Server name or id.")
    var server: String?

    @Option(name: .long, help: "Remove a whole project instead.")
    var project: String?

    @OptionGroup var options: GlobalOptions

    func run() throws {
        do {
            if let project {
                let body = PortlyAPI.RemoveRequest(project: project)
                let response = try client(options).post("projects/remove", body, as: PortlyAPI.ActionResponse.self)
                emit(response, json: options.json) { $0.message }
            } else if let server {
                let body = PortlyAPI.RemoveRequest(server: server)
                let response = try client(options).post("servers/remove", body, as: PortlyAPI.ActionResponse.self)
                emit(response, json: options.json) { $0.message }
            } else {
                fail("Pass a server name, or --project <name>.")
            }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

struct TakeOver: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "take-over",
        abstract: "Stop an external listener and relaunch the configured server under Portly.",
        aliases: ["adopt"]
    )

    @Argument(help: "Server name or id. Use project/server to disambiguate.")
    var server: String

    @OptionGroup var options: GlobalOptions

    func run() throws {
        do {
            let body = PortlyAPI.TakeOverRequest(server: server)
            let response = try client(options).post("servers/take-over", body, as: PortlyAPI.ActionResponse.self)
            emit(response, json: options.json) { $0.message }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

// MARK: - Ports

struct Port: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show what is listening on a port.")

    @Argument(help: "Port number.")
    var port: Int

    @OptionGroup var options: GlobalOptions

    func run() throws {
        do {
            let response = try client(options).get("ports?port=\(port)", as: PortlyAPI.PortQueryResponse.self)
            emit(response, json: options.json) { result in
                guard let occupant = result.occupant else { return "Port \(result.port) is free." }
                let owner = occupant.ownedByPortly ? " (managed by Portly)" : ""
                return "Port \(result.port): \(occupant.command) pid \(occupant.pid)\(owner)"
            }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

struct KillPort: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "kill-port",
        abstract: "Send SIGTERM to whatever holds a port."
    )

    @Argument(help: "Port number.")
    var port: Int

    @OptionGroup var options: GlobalOptions

    func run() throws {
        do {
            let response = try client(options).post("ports/kill", PortlyAPI.KillPortRequest(port: port), as: PortlyAPI.ActionResponse.self)
            emit(response, json: options.json) { $0.message }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

// MARK: - Daemon control

struct Quit: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Stop the portlyd daemon, and with it every server and temporary job.",
        discussion: "The next portly command starts the daemon again, with every server stopped."
    )
    @OptionGroup var options: GlobalOptions

    func run() throws {
        do {
            let response = try client(options).request(
                "POST", "quit", body: PortlyAPI.Empty(), as: PortlyAPI.ActionResponse.self, autoLaunch: false
            )
            emit(response, json: options.json) { $0.message }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

// MARK: - Configuration

struct Config: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Print the config file, or read or change one setting.",
        discussion: """
        Settings: \(SettingKey.allCases.map(\.rawValue).joined(separator: ", ")). \
        'portly config set maxRunHours 12' stops servers after 12 hours (0 turns \
        the rule off); 'portly config set expiryCleanup .next .turbo' names the \
        folders removed when it does, and no name at all removes nothing.
        """,
        subcommands: [Show.self, Get.self, Change.self],
        defaultSubcommand: Show.self
    )

    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print the config file path and contents.")

        @Flag(name: .long, help: "Print only the path.")
        var pathOnly = false

        func run() throws {
            let url = PortlyPaths.configFile
            if pathOnly {
                print(url.path)
                return
            }
            print("# \(url.path)")
            if let data = try? Data(contentsOf: url) {
                print(String(decoding: data, as: UTF8.self))
            } else {
                print("(not created yet: the first command that starts Portly creates it)")
            }
        }
    }

    struct Get: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print one setting, its default when the file does not set it.",
            discussion: "Read from the file: the daemon does not need to run."
        )

        @Argument(help: "Setting name, as in config.json.")
        var key: String

        @Flag(name: .long, help: "Print the value as JSON.")
        var json = false

        func run() throws {
            let setting = settingKey(key)
            let config: PortlyConfig
            do {
                config = try ConfigStore.load(from: PortlyPaths.configFile) ?? PortlyConfig()
            } catch {
                fail(error.localizedDescription)
            }
            let value = setting.value(in: config)
            emit(value, json: json) { $0.display }
        }
    }

    struct Change: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "set",
            abstract: "Change one setting through the daemon, which applies it at once.",
            discussion: "Booleans take true or false; expiryCleanup takes any number of folder names."
        )

        @Argument(help: "Setting name, as in config.json.")
        var key: String

        @Argument(help: "New value.")
        var values: [String] = []

        @OptionGroup var options: GlobalOptions

        func run() throws {
            let setting = settingKey(key)
            let update: PortlyAPI.UpdateSettingsRequest
            do {
                update = try setting.update(from: values)
            } catch {
                fail(error.localizedDescription)
            }
            do {
                let response = try client(options).post("config", update, as: PortlyAPI.ActionResponse.self)
                emit(response, json: options.json) { $0.message }
            } catch {
                fail(error.localizedDescription)
            }
        }
    }
}

/// A setting by its `config.json` name, in any case.
private func settingKey(_ raw: String) -> SettingKey {
    if let exact = SettingKey(rawValue: raw) { return exact }
    if let match = SettingKey.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(raw) == .orderedSame }) {
        return match
    }
    fail("Unknown setting '\(raw)'. Settings: \(SettingKey.allCases.map(\.rawValue).joined(separator: ", "))")
}

Portly.main()
