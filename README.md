# Portly Mini

**A headless dev server supervisor for macOS, driven entirely by the `portly` CLI.**

Portly Mini is [Portly](https://github.com/Melvynx/portly) without an interface: the same supervisor
(dev servers on fixed ports, a real terminal for each, health checks, restarts after a crash, logs,
temporary jobs for builds and tests) and the same `portly` commands, run by a small daemon,
`portlyd`, instead of an app.

It is meant for a Mac with no screen, where coding agents work over SSH and tmux. There, the app is
useless and does harm: started by launchd or LaunchServices, it becomes a process macOS asks for
access to `~/Documents`, where the projects live, in a dialog nobody can see, and the servers hang at
start.

## Why the CLI starts the daemon

macOS decides a process's access to protected folders by the process *responsible* for it. A
daemon started by launchd or `open` is responsible for itself, and has to ask. So nothing here goes
through launchd: when no daemon answers, `portly` spawns `portlyd` itself, as an ordinary child,
detached (a session of its own, stdin from `/dev/null`, output appended to `logs/portlyd.log`,
working directory `/`). The daemon, and every server it starts, keeps the standing of the SSH or tmux
session that ran the command, and never triggers a permission dialog.

The daemon passes on only a few login variables (`HOME`, `USER`, `LOGNAME`, `SHELL`, `PATH`, `LANG`,
`TMPDIR`). Servers run in a login shell with the PATH of the user's interactive shell: the user's
environment, never the one of the agent that happened to start the daemon.

## Install

macOS 14 or later, Swift 6.

```bash
./install.sh                 # build, install portly and portlyd into ${PREFIX:-~/.local}/bin,
                             # and the skill into ~/.claude/skills/portly and ~/.agents/skills/portly
./install.sh --host my-host  # build here, install the same on that host over ssh/scp
```

Both are idempotent and need no sudo. A running `portlyd` is stopped first with `portly quit`, which
stops its servers; anything else on the control port (the Portly app, an SSH forward) is left alone,
and the script says so. Quit the Portly app before using Portly Mini on the same port.

## Commands

The first `portly` command starts the daemon. `portly quit` stops it with every server and job; the
next command starts it again.

| Command | Purpose |
| --- | --- |
| `status` (`--details`, `--json`) | Active servers and problems; the full inventory; every field |
| `start`, `stop`, `restart` | A server, or `--project`; `stop --all`; `stop <job id>` |
| `logs <server or job>` | Captured output, `--tail N` |
| `temp '<cmd>'`, `wait <id>`, `jobs` | Bounded one-off commands; `wait` exits with the command's code |
| `add-project`, `add-server`, `update-server`, `remove` | Configuration |
| `action <server> <name>` | A configured maintenance command beside a server |
| `port`, `kill-port`, `take-over` | Port inspection, explicit stop, adopting an external listener |
| `memory-limit` | Restarts by project memory footprint |
| `config`, `config get <key>`, `config set <key> <value…>` | The config file, one setting |
| `quit` | Stop the daemon |

`portly <command> --help` lists the flags.

## The 24-hour rule

A server that has run `maxRunHours` (24) since its last explicit `start`, `restart` or `take-over` is
stopped, with a line in its log, and does not restart on its own. A restart Portly does by itself
(crash, failed health checks, memory guard) does not reset that clock. Once its whole process group
has exited, each folder named in `expiryCleanup` (`.next`) is removed from its working directory,
only if it is a real folder directly inside it (never a symbolic link) and no other running server or
temporary job uses that directory. `portly start` brings the server back.

`portly status` shows `stops in 3h12` for a running server; `--details` and `--json` (`stopsAt`,
`stopReason`) show `stopped after 24h, .next removed` until the server is started again. The check
runs once a minute. Temporary jobs keep their own timeout instead.

## Configuration

Everything lives in `~/.config/portly/`: `config.json` (hot-reloaded, the format of the Portly app,
whose `icon` and `color` keys are read and dropped), `logs/<server id>.log`, `logs/portlyd.log`, and
`portlyd.lock`, held by the running daemon so a folder never has two.

| Key | Default | |
| --- | --- | --- |
| `apiPort` | `7737` | Loopback port of the control API. Edit the file while Portly is stopped. |
| `maxRunHours` | `24` | Run limit in hours; `0` turns it off. Fractions are allowed. |
| `expiryCleanup` | `[".next"]` | Folder names removed when the run limit stops a server. |
| `healthIntervalSeconds` | `10` | 2 to 120. |
| `maxRestartAttempts` | `5` | 1 to 20, before a crashing server is left failed. |
| `logBufferLines`, `logFileMaxMB` | `5000`, `10` | In-memory lines per server; log file size before rotation. |
| `autoSelectFreePort` | `true` | Start on the next free port when the configured one is busy. |

`portly config get <key>` reads the file, defaults included, without a daemon. `portly config set
<key> <value…>` goes through the daemon, which checks the range and applies it at once.

## Code layout

```
Sources/PortlyCore     models, API types, config store, paths, settings, run limit, daemon launcher
Sources/PortlyDaemon   portlyd: supervisor, server runtime, PTY processes, temporary jobs,
                       control HTTP server, run limit cleanup, lock, lifecycle
Sources/PortlyCLI      portly: the command line client
Tests/PortlyMiniTests  unit tests, and the run limit end to end on real processes
skills/portly          the agent skill install.sh installs
```

Each server, action and job runs in a pseudo-terminal of its own, in a new session whose controlling
terminal it is: `portlyd` spawns itself as a small trampoline (`portlyd --pty-exec`) that makes the
terminal controlling, then execs the command. The whole process group is signalled on stop, and if
the daemon dies, the terminals hang up and take their servers with them.

## Development and isolated testing

```bash
swift build --build-system native
swift test --build-system native
```

`PORTLY_CONFIG_DIR` moves the whole configuration folder for the daemon and the CLI. Use it, with a
`config.json` that sets a free `apiPort`, for any manual test, so it never reaches the real Portly:

```bash
mkdir -p /tmp/portly-test && echo '{"apiPort": 7797}' > /tmp/portly-test/config.json
export PORTLY_CONFIG_DIR=/tmp/portly-test
.build/debug/portly status      # starts .build/debug/portlyd for that folder only
.build/debug/portly quit
```

With `PORTLY_CONFIG_DIR` set, the CLI refuses to run until that `config.json` exists, so it never
falls back to the default port. `PORTLYD` overrides where the CLI looks for the daemon.

## License

MIT, see [LICENSE](LICENSE).
