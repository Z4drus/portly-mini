import Foundation

/// The configuration file exists but cannot be read as a Portly
/// configuration. The daemon refuses to start on it rather than run with an
/// empty one, whose first save would replace the user's projects.
public struct ConfigLoadError: LocalizedError {
    public let url: URL
    public let reason: String

    public var errorDescription: String? {
        "Cannot read \(url.path): \(reason). Fix or move the file, then retry."
    }
}

/// Reads and writes `config.json`, and watches it so a hand-edit (or an agent
/// writing the file directly) is picked up live.
public final class ConfigStore {
    public private(set) var config: PortlyConfig
    /// Called on the main queue after an external edit was loaded.
    public var onExternalChange: ((PortlyConfig) -> Void)?

    private let url: URL
    private var watcher: DispatchSourceFileSystemObject?
    private var watchedFD: Int32 = -1
    private let debounce = DispatchQueue(label: "dev.portly.config.watch")
    private var pendingReload: DispatchWorkItem?
    /// Set while we are writing, so our own save does not bounce back as an external change.
    private var selfWriteUntil: Date = .distantPast

    /// Loads the file, or creates it with the defaults when there is none.
    /// Throws when a file is there but is not a readable configuration.
    public init(url: URL = PortlyPaths.configFile) throws {
        self.url = url
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let existing = try ConfigStore.load(from: url) {
            self.config = existing
        } else {
            self.config = PortlyConfig()
            try? ConfigStore.write(config, to: url)
        }
    }

    // MARK: - IO

    /// The configuration in the file, nil when there is no file, and an error
    /// when there is one that does not decode.
    public static func load(from url: URL) throws -> PortlyConfig? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(PortlyConfig.self, from: data)
        } catch let error as DecodingError {
            throw ConfigLoadError(url: url, reason: ConfigStore.describe(error))
        } catch {
            throw ConfigLoadError(url: url, reason: error.localizedDescription)
        }
    }

    /// Lenient read for callers that can do without: nil on any problem.
    public static func read(from url: URL) -> PortlyConfig? {
        (try? load(from: url)) ?? nil
    }

    public static func write(_ config: PortlyConfig, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(config)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// `DecodingError` describes itself as "The data couldn't be read":
    /// say which key was wrong instead.
    private static func describe(_ error: DecodingError) -> String {
        func path(_ context: DecodingError.Context) -> String {
            let keys = context.codingPath.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }
            return keys.isEmpty ? "the top level" : keys.joined(separator: ".")
        }
        switch error {
        case .dataCorrupted(let context): return "not valid JSON at \(path(context))"
        case .keyNotFound(let key, let context): return "missing '\(key.stringValue)' at \(path(context))"
        case .typeMismatch(_, let context), .valueNotFound(_, let context):
            return "unexpected value at \(path(context)): \(context.debugDescription)"
        @unknown default: return error.localizedDescription
        }
    }

    public func save() {
        selfWriteUntil = Date().addingTimeInterval(1.0)
        try? ConfigStore.write(config, to: url)
        // Atomic writes replace the inode, so the old watch is now dangling.
        restartWatchIfNeeded()
    }

    public func mutate(_ block: (inout PortlyConfig) -> Void) {
        block(&config)
        save()
    }

    public func reloadFromDisk() {
        if let fresh = ConfigStore.read(from: url) {
            config = fresh
        }
    }

    // MARK: - Watching

    public func startWatching() {
        stopWatching()
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        watchedFD = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend],
            queue: debounce
        )
        source.setEventHandler { [weak self] in
            self?.scheduleReload()
        }
        source.setCancelHandler { [fd] in close(fd) }
        watcher = source
        source.resume()
    }

    public func stopWatching() {
        watcher?.cancel()
        watcher = nil
        watchedFD = -1
    }

    private func restartWatchIfNeeded() {
        guard watcher != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.startWatching()
        }
    }

    private func scheduleReload() {
        pendingReload?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Re-arm on the new inode after an atomic replace.
            DispatchQueue.main.async { self.startWatching() }
            guard Date() > self.selfWriteUntil else { return }
            guard let fresh = ConfigStore.read(from: self.url) else { return }
            DispatchQueue.main.async {
                self.config = fresh
                self.onExternalChange?(fresh)
            }
        }
        pendingReload = work
        debounce.asyncAfter(deadline: .now() + 0.35, execute: work)
    }
}
