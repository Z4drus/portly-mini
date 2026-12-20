import Foundation

/// The environment of every process the daemon starts: servers, their
/// actions and temporary jobs.
///
/// The base is the daemon's own environment, which it reduced at start to a
/// few login variables (`DaemonLauncher.inheritedVariables`), with the PATH
/// of the user's interactive login shell. The command itself then runs in a
/// login shell, which reads the user's profile. So a server sees what a fresh
/// terminal would, never the environment of the agent that started the daemon.
enum ChildEnvironment {
    /// Variables an agent session leaves behind. A nested `claude` would
    /// otherwise think it is a child session and stop saving transcripts. A
    /// login shell rebuilds anything legitimate.
    static let inheritedAgentPrefixes = ["CLAUDE", "CODEX_", "CURSOR_", "ITERM_", "TMUX", "TERM_SESSION_ID", "SHLVL"]

    static func sanitized(_ environment: [String: String]) -> [String: String] {
        environment.filter { key, _ in
            !inheritedAgentPrefixes.contains { key.hasPrefix($0) }
        }
    }

    /// What every child gets before its own variables.
    static func base(from environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = sanitized(environment)
        LoginEnvironment.apply(to: &env)
        // Portly owns a real PTY. Do not pass NO_COLOR on: it would flatten
        // Vite, pnpm and other rich output.
        env.removeValue(forKey: "NO_COLOR")
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "Portly"
        env["PORTLY"] = "1"
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        return env
    }

    static func entries(_ environment: [String: String]) -> [String] {
        environment.map { "\($0.key)=\($0.value)" }
    }
}
