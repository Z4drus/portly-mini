import Darwin
import Foundation
import PortlyCore

/// The life of `portlyd`: the supervisor and its control API, with no
/// interface at all, one per configuration folder.
///
/// Normally started by the CLI (see `DaemonLauncher`), it also runs by hand.
/// It ends on `portly quit`, SIGTERM or SIGINT, after stopping every server
/// and temporary job, as the Portly app did when it quit.
enum Daemon {
    private static var lock: DaemonLock?
    private static var supervisor: Supervisor?
    private static var control: ControlServer?
    private static var signalSources: [DispatchSourceSignal] = []
    private static var shuttingDown = false

    static func run() -> Never {
        detachFromTerminal()
        reduceEnvironment()
        PortlyPaths.ensureDirectories()

        switch DaemonLock.acquire(at: PortlyPaths.daemonLockFile) {
        case .acquired(let held):
            lock = held
        case .heldElsewhere:
            DaemonLog.write("another portlyd already supervises \(PortlyPaths.configDirectory.path); exiting")
            exit(0)
        case .failed(let message):
            DaemonLog.write(message)
            exit(1)
        }

        let store: ConfigStore
        do {
            store = try ConfigStore()
        } catch {
            DaemonLog.write(error.localizedDescription)
            exit(1)
        }

        // Binding beside another listener would steal its connections:
        // whatever holds the port, the Portly app or an SSH forward, keeps it.
        let port = store.config.apiPort
        if let occupant = PortInspector.occupant(of: port) {
            DaemonLog.write(
                "port \(port) is already used by \(occupant.command) (pid \(occupant.pid)); "
                    + "quit it, or set another apiPort in \(PortlyPaths.configFile.path)"
            )
            exit(1)
        }

        DaemonLog.write("portlyd \(portlyVersion) starting: config \(PortlyPaths.configDirectory.path), port \(port)")
        LoginEnvironment.resolveIfNeeded()

        let supervisor = Supervisor(store: store)
        let control = ControlServer(supervisor: supervisor, port: port)
        control.onReady = {
            DaemonLog.write("listening on 127.0.0.1:\(port)")
            supervisor.reportForeignListeners()
        }
        control.onFailure = { message in
            DaemonLog.write(message)
            shutdown(reason: "the control API is unavailable", exitCode: 1)
        }
        control.onQuit = { shutdown(reason: "portly quit") }
        Self.supervisor = supervisor
        Self.control = control

        supervisor.startBackgroundWork()
        handle(SIGTERM)
        handle(SIGINT)
        control.start()
        dispatchMain()
    }

    /// A session of its own even when started by hand, deaf to the hangup of
    /// the terminal it came from, and no working directory held anywhere.
    private static func detachFromTerminal() {
        _ = setsid()
        signal(SIGHUP, SIG_IGN)
        signal(SIGPIPE, SIG_IGN)
        if let override = PortlyPaths.configDirectoryOverride {
            // Resolved before leaving the directory a relative value names.
            setenv(PortlyPaths.configDirectoryVariable, override.path, 1)
        }
        _ = chdir("/")
    }

    /// Keeps only the login variables of whoever started the daemon, so what
    /// servers inherit never depends on it: the same rule the CLI applies
    /// when it starts the daemon, enforced here for a daemon started by hand.
    private static func reduceEnvironment() {
        let kept = Set(DaemonLauncher.inheritedVariables + [PortlyPaths.configDirectoryVariable])
        for key in ProcessInfo.processInfo.environment.keys where !kept.contains(key) {
            unsetenv(key)
        }
    }

    /// Signals arrive on the main queue as events; their default action,
    /// ending the process at once, is turned off.
    private static func handle(_ number: Int32) {
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        let name = number == SIGTERM ? "SIGTERM" : "SIGINT"
        source.setEventHandler { shutdown(reason: name) }
        source.resume()
        signalSources.append(source)
    }

    /// Stops every server and job, waits for their process groups to be
    /// gone (killing what is left after a few seconds), then exits.
    static func shutdown(reason: String, exitCode: Int32 = 0) {
        guard !shuttingDown else { return }
        shuttingDown = true
        DaemonLog.write("stopping every server and temporary job (\(reason))")
        control?.refusal = "Portly is shutting down; run the command again in a few seconds"

        let jobs = TemporaryJobCenter.shared
        let jobGroups = jobs.liveProcessGroups
        jobs.terminateAll()
        guard let supervisor else { exit(exitCode) }
        supervisor.terminateEverything(alsoWaitingFor: jobGroups) {
            control?.stop()
            DaemonLog.write("stopped")
            exit(exitCode)
        }
    }
}
