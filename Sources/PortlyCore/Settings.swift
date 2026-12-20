import Foundation

/// The daemon-wide settings `portly config get` and `portly config set` work
/// on, named exactly as they are in `config.json`.
public enum SettingKey: String, CaseIterable {
    case apiPort
    case healthIntervalSeconds
    case maxRestartAttempts
    case logBufferLines
    case logFileMaxMB
    case autoSelectFreePort
    case maxRunHours
    case expiryCleanup

    /// The CLI reads the control port from the file before any daemon runs,
    /// so it changes by editing the file while Portly is stopped, never live.
    public var isWritable: Bool { self != .apiPort }

    public func value(in config: PortlyConfig) -> SettingValue {
        switch self {
        case .apiPort: return .integer(config.apiPort)
        case .healthIntervalSeconds: return .integer(config.healthIntervalSeconds)
        case .maxRestartAttempts: return .integer(config.maxRestartAttempts)
        case .logBufferLines: return .integer(config.logBufferLines)
        case .logFileMaxMB: return .integer(config.logFileMaxMB)
        case .autoSelectFreePort: return .boolean(config.autoSelectFreePort)
        case .maxRunHours: return .number(config.maxRunHours)
        case .expiryCleanup: return .names(config.expiryCleanup)
        }
    }

    /// Turns the words given to `portly config set <key>` into the update the
    /// daemon applies. Ranges are checked by the daemon, in `applying(_:)`.
    public func update(from words: [String]) throws -> PortlyAPI.UpdateSettingsRequest {
        var update = PortlyAPI.UpdateSettingsRequest()
        func single() throws -> String {
            guard words.count == 1 else { throw SettingsError("\(rawValue) takes exactly one value") }
            return words[0].trimmingCharacters(in: .whitespaces)
        }
        func integer() throws -> Int {
            let word = try single()
            guard let value = Int(word) else { throw SettingsError("\(rawValue) needs a whole number, not '\(word)'") }
            return value
        }
        switch self {
        case .apiPort:
            throw SettingsError("apiPort is read before the daemon starts: stop Portly with 'portly quit', edit \(PortlyPaths.configFile.path), then run any command")
        case .healthIntervalSeconds: update.healthIntervalSeconds = try integer()
        case .maxRestartAttempts: update.maxRestartAttempts = try integer()
        case .logBufferLines: update.logBufferLines = try integer()
        case .logFileMaxMB: update.logFileMaxMB = try integer()
        case .autoSelectFreePort:
            let word = try single().lowercased()
            switch word {
            case "true", "on", "yes", "1": update.autoSelectFreePort = true
            case "false", "off", "no", "0": update.autoSelectFreePort = false
            default: throw SettingsError("autoSelectFreePort is true or false, not '\(word)'")
            }
        case .maxRunHours:
            let word = try single()
            let normalized = ["off", "none"].contains(word.lowercased()) ? "0" : word
            guard let hours = Double(normalized.replacingOccurrences(of: ",", with: ".")) else {
                throw SettingsError("maxRunHours needs a number of hours, or 0 to turn the rule off, not '\(word)'")
            }
            update.maxRunHours = hours
        case .expiryCleanup:
            // No names at all is a valid choice: stop after the limit, remove nothing.
            update.expiryCleanup = words
        }
        return update
    }
}

/// One setting's value, typed as it is in `config.json`.
public enum SettingValue: Codable, Equatable {
    case integer(Int)
    case number(Double)
    case boolean(Bool)
    case names([String])

    /// As `portly config get` prints it: the form `config set` takes back.
    public var display: String {
        switch self {
        case .integer(let value): return String(value)
        case .number(let value):
            return value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
        case .boolean(let value): return value ? "true" : "false"
        case .names(let names): return names.joined(separator: " ")
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) {
            self = .boolean(value)
        } else if let value = try? container.decode(Int.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else {
            self = .names(try container.decode([String].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .integer(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .boolean(let value): try container.encode(value)
        case .names(let value): try container.encode(value)
        }
    }
}

/// A setting value the daemon refuses, worded for the CLI to print as is.
public struct SettingsError: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public extension PortlyConfig {
    /// The configuration with `update` applied, or the first value out of
    /// range. The ranges are the ones the Portly app's settings offered.
    func applying(_ update: PortlyAPI.UpdateSettingsRequest) throws -> PortlyConfig {
        func checked(_ value: Int?, _ key: SettingKey, _ range: ClosedRange<Int>) throws -> Int? {
            guard let value else { return nil }
            guard range.contains(value) else {
                throw SettingsError("\(key.rawValue) must be between \(range.lowerBound) and \(range.upperBound)")
            }
            return value
        }
        var next = self
        if let value = try checked(update.healthIntervalSeconds, .healthIntervalSeconds, 2...120) {
            next.healthIntervalSeconds = value
        }
        if let value = try checked(update.maxRestartAttempts, .maxRestartAttempts, 1...20) {
            next.maxRestartAttempts = value
        }
        if let value = try checked(update.logBufferLines, .logBufferLines, 500...50_000) {
            next.logBufferLines = value
        }
        if let value = try checked(update.logFileMaxMB, .logFileMaxMB, 1...100) {
            next.logFileMaxMB = value
        }
        if let value = update.autoSelectFreePort {
            next.autoSelectFreePort = value
        }
        if let hours = update.maxRunHours {
            guard hours.isFinite, (0...RunLimit.maximumHours).contains(hours) else {
                throw SettingsError("maxRunHours must be between 0 (off) and \(Int(RunLimit.maximumHours))")
            }
            next.maxRunHours = hours
        }
        if let names = update.expiryCleanup {
            if let bad = names.first(where: { !RunLimit.isValidCleanupName($0) }) {
                throw SettingsError("expiryCleanup takes folder names inside the working directory, without '/', '.' or '..': '\(bad)'")
            }
            var seen = Set<String>()
            next.expiryCleanup = names.filter { seen.insert($0).inserted }
        }
        return next
    }
}
