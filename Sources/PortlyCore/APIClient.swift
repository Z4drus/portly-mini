import Foundation

public enum PortlyClientError: LocalizedError {
    case daemonUnavailable(String)
    case transport(String)
    case api(String)
    case badResponse

    public var errorDescription: String? {
        switch self {
        case .daemonUnavailable(let m): return m
        case .transport(let m): return "Cannot reach Portly: \(m)"
        case .api(let m): return m
        case .badResponse: return "Portly returned a response that could not be parsed."
        }
    }
}

/// Synchronous client for the daemon's local control API. Used by the CLI,
/// which is short-lived and has no run loop of its own.
public final class PortlyClient {
    private let port: Int
    private let session: URLSession

    /// Throws when the port cannot be known for sure: a configuration file
    /// that is unreadable, or missing from a folder `PORTLY_CONFIG_DIR` chose.
    /// Falling back to the default port there would reach the main Portly,
    /// not the isolated one that was meant.
    public init(port: Int? = nil) throws {
        if let port {
            self.port = port
        } else if let config = try ConfigStore.load(from: PortlyPaths.configFile) {
            // The API port lives in the config, so a hand-edited port still works.
            self.port = config.apiPort
        } else if PortlyPaths.configDirectoryOverride != nil {
            throw PortlyClientError.daemonUnavailable(
                "\(PortlyPaths.configFile.path) does not exist. With \(PortlyPaths.configDirectoryVariable) set, "
                    + "write it first with an apiPort of its own, for example {\"apiPort\": 7790}."
            )
        } else {
            self.port = PortlyConfig.defaultAPIPort
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
    }

    public var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    public func isReachable(timeout: TimeInterval = 1.0) -> Bool {
        var request = URLRequest(url: baseURL.appendingPathComponent("ping"))
        request.timeoutInterval = timeout
        var reachable = false
        let sem = DispatchSemaphore(value: 0)
        session.dataTask(with: request) { _, response, _ in
            if let http = response as? HTTPURLResponse, http.statusCode == 200 { reachable = true }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeout + 0.5)
        return reachable
    }

    /// Starts `portlyd` when nothing answers on the control port, then waits
    /// for its API. Two CLIs may race here: the daemon that loses the lock
    /// exits at once with status 0, and both wait for the winner.
    public func startDaemonIfNeeded(timeout: TimeInterval = 20) throws {
        if isReachable() { return }
        let pid: pid_t
        do {
            pid = try DaemonLauncher.spawn()
        } catch {
            throw PortlyClientError.daemonUnavailable(error.localizedDescription)
        }

        let deadline = Date().addingTimeInterval(timeout)
        var reaped = false
        while Date() < deadline {
            if isReachable(timeout: 0.5) { return }
            var status: Int32 = 0
            if !reaped, waitpid(pid, &status, WNOHANG) == pid {
                reaped = true
                let exitedNormally = status & 0x7F == 0
                let code = (status >> 8) & 0xFF
                if !exitedNormally || code != 0 {
                    let reason = exitedNormally ? "exited with status \(code)" : "was killed by signal \(status & 0x7F)"
                    throw PortlyClientError.daemonUnavailable(Self.failure("portlyd \(reason)."))
                }
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        throw PortlyClientError.daemonUnavailable(Self.failure(
            "portlyd did not answer on 127.0.0.1:\(port) within \(Int(timeout))s."
        ))
    }

    private static func failure(_ headline: String) -> String {
        let tail = DaemonLauncher.logTail()
        let log = PortlyPaths.daemonLogFile.path
        return tail.isEmpty ? "\(headline) See \(log)." : "\(headline) Last lines of \(log):\n\(tail)"
    }

    public func request<Body: Codable, Response: Codable>(
        _ method: String,
        _ path: String,
        body: Body?,
        as: Response.Type,
        autoLaunch: Bool = true
    ) throws -> Response {
        if autoLaunch {
            try startDaemonIfNeeded()
        }

        // Built by hand: appendingPathComponent would escape the "?" of a query.
        guard let url = URL(string: baseURL.absoluteString + "/" + path) else {
            throw PortlyClientError.transport("bad path '\(path)'")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body {
            request.httpBody = try PortlyAPI.encoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        var result: Data?
        var transportError: Error?
        let sem = DispatchSemaphore(value: 0)
        session.dataTask(with: request) { data, _, error in
            result = data
            transportError = error
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 20)

        if let transportError { throw PortlyClientError.transport(transportError.localizedDescription) }
        guard let result else { throw PortlyClientError.transport("no response") }

        guard let envelope = try? PortlyAPI.decoder().decode(PortlyAPI.Envelope<Response>.self, from: result) else {
            throw PortlyClientError.badResponse
        }
        guard envelope.ok, let data = envelope.data else {
            throw PortlyClientError.api(envelope.error ?? "unknown error")
        }
        return data
    }

    public func get<Response: Codable>(_ path: String, as type: Response.Type) throws -> Response {
        try request("GET", path, body: Optional<PortlyAPI.Empty>.none, as: type)
    }

    public func post<Body: Codable, Response: Codable>(_ path: String, _ body: Body, as type: Response.Type) throws -> Response {
        try request("POST", path, body: body, as: type)
    }
}
