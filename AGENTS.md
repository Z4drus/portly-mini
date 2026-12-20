# Repository instructions

Portly Mini: a headless dev server supervisor (`portlyd`) and its CLI (`portly`), Swift Package Manager, macOS 14+. See `README.md`.

## Build and test

- Build: `swift build --build-system native` (plain `swift build` may fail on this toolchain).
- Test: `swift test --build-system native`. Tests must never touch `~/.config/portly`: anything that writes logs or config takes a temporary directory, or sets `PORTLY_CONFIG_DIR` to one.
- No AppKit, SwiftUI or UserNotifications anywhere: `grep -rn "import AppKit\|import SwiftUI\|import UserNotifications" Sources` stays empty.

## Manual testing in isolation

- Never run any `portly` (this build or an installed one) against the default config or port: a live Portly may answer there, directly or through an SSH forward.
- Every manual run sets `PORTLY_CONFIG_DIR=<scratch>/cfg` with a `config.json` whose `apiPort` is a free high port (check with `lsof -nP -iTCP:<port> -sTCP:LISTEN`), and uses the freshly built binaries by absolute path (`.build/debug/portly`).
- For a test server use something trivial (`python3 -m http.server $PORT --bind 127.0.0.1`), not a real project.
- When done, `portly quit` the test daemon and check `pgrep -fl portlyd` shows nothing of yours.
- Do not run `./install.sh` unless asked: it replaces the installed binaries and stops a running `portlyd`.

## Development servers

- Always use Portly (`portly ...`) to start, stop, restart, inspect, or keep local development servers running.
- For builds, tests and other bounded one-off work, run `job_id="$(portly temp '<command>' --path <folder> --timeout 30m)"`, then `portly wait "$job_id"`.
- Never launch persistent development servers directly, in the background, or through another supervisor.
