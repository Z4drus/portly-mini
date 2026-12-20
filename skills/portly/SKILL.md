---
name: portly
description: Run and manage development servers through Portly Mini, the headless supervisor driven by the `portly` CLI. Use whenever an agent needs to start, stop, restart, inspect logs or health of a dev server, run a bounded build or test as a temporary job, configure projects and ports, adopt an external listener, or resolve a port conflict.
---

# Portly Mini

Portly Mini supervises dev servers on a Mac without a screen. There is no app: the `portly` CLI is the whole interface, and its daemon, `portlyd`, starts by itself on the first `portly` command. Never start a dev server outside Portly (no `pnpm dev &`, `nohup`, tmux window or other supervisor).

If `portly` is not on `PATH`, use `$HOME/.local/bin/portly`.

## Inspect first

`portly status` shows active servers and problems; `portly status --details` adds stopped servers, IDs and metrics; `--json` gives every field. Reuse a healthy managed server. Name servers `project/server` when names are ambiguous.

## Servers stop after 24 hours

A server that has run 24 hours since its last `start`, `restart` or `take-over` is stopped, and its `.next` folder is removed. A crash restart does not reset that clock. Nothing is lost: run `portly start <project/server>` again (the first build is slower). `status` shows `stops in 3h12` for a running server, and `--details` or `--json` (`stopsAt`, `stopReason`) say why a server stopped. Do not change `maxRunHours` or `expiryCleanup` (`portly config get|set`) without the user's say-so.

## Servers or temporary jobs

- **Long-lived or reusable:** a named server in a project.
- **Builds, tests, code generation, one-off previews:** a temporary job. Never create a project just to run a build or a test.

```bash
job_id="$(portly temp 'pnpm run build' --path /path/to/repo --timeout 30m)"
portly wait "$job_id"            # prints the output, exits with the command's code
portly temp 'pnpm test' --wait   # the same in one step
```

`wait` exits with the command's own code, `124` after a timeout (the whole process group is killed), `130` after `portly stop <job id>`. `portly logs <job id>` reads a running job, `portly jobs` lists them; a finished job stays readable for one hour. A preview takes `--port <port>`, exported as `PORT`.

## Add and verify a server

1. Register the project once: `portly add-project --name <name> --path <absolute-path> --json`.
2. Check the port: `portly port <port> --json`.
3. Add the plain script and the port: `portly add-server --project <project> --name <name> --command 'pnpm run dev' --port <port> --start --json`. Portly exports `PORT` and adds `--port` itself for Vite, Astro, SvelteKit, React Router, Angular and Expo.
4. Poll `portly status --json` until `running` and `healthy`, then check the URL and `portly logs <project/server> --tail 100`.

Every command runs in a login shell, in a real terminal, with the user's login environment, never the agent's.

## Operate and diagnose

| Command | Purpose |
| --- | --- |
| `start`, `stop`, `restart` | A server, or every server of `--project`; `stop --all`; `stop <job id>` |
| `logs` | Captured output of a server or job, `--tail N` |
| `action` | Run a configured maintenance action beside a server, into its logs |
| `add-project`, `add-server`, `update-server`, `remove` | Configuration |
| `port`, `kill-port` | Inspect, or explicitly stop, a port occupant |
| `take-over`, `adopt` | Stop an external listener and run the configured server instead |
| `memory-limit` | Show or set automatic restarts by project memory footprint |
| `config`, `config get`, `config set` | Read the config file or one setting; change one |
| `quit` | Stop the daemon and every server and job; the next command starts it again |

Run `portly <command> --help` for flags. Use `kill-port` and `take-over` only on a listener confirmed in scope. Proof stays distinct: `status` proves Portly state, `logs` the output, `port` a listener, `curl` the route.

## Durable project rule

When setting Portly up for a repository, make sure its root `AGENTS.md` carries this rule, without duplicating it:

```md
## Development servers

- Always use Portly (`portly ...`) to start, stop, restart, inspect, or keep local development servers running.
- Start with `portly status`. Reuse a healthy managed server; if an in-scope server is running outside Portly, register it and use `portly take-over <project/server> --json`.
- For builds, tests and other bounded one-off work, run `job_id="$(portly temp '<command>' --path <folder> --timeout 30m)"`, then `portly wait "$job_id"`.
- Servers stop after 24 hours and their `.next` folder is removed: `portly start` brings them back.
- Never launch persistent development servers directly, in the background, or through another supervisor.
```

Configuration lives in `~/.config/portly/config.json` (hot-reloaded); logs in `~/.config/portly/logs/`, the daemon's own in `portlyd.log`.
