#!/usr/bin/env bash
# Builds Portly Mini and installs it, on this Mac or on another one over SSH.
#
#   ./install.sh                 build, then install portly and portlyd into
#                                ${PREFIX:-$HOME/.local}/bin, and the agent skill
#                                into ~/.claude/skills/portly and ~/.agents/skills/portly
#   ./install.sh --host <host>   build here, then install the same on <host> with
#                                scp and ssh: binaries into ~/.local/bin there
#
# Idempotent, never needs sudo. A portlyd answering on the control port is
# stopped first with 'portly quit' (with every server and job it runs), so the
# next portly command starts the new one. Anything else on that port, such as
# the Portly app or an SSH forward, is never touched.
set -euo pipefail

usage() {
  echo "usage: ./install.sh [--host <ssh-host>]" >&2
  exit "${1:-64}"
}

die() {
  echo "install.sh: $*" >&2
  exit 1
}

HOST=""
case "$#:${1:-}" in
  0:) ;;
  2:--host) [[ -n "$2" ]] || usage; HOST="$2" ;;
  1:-h | 1:--help) usage 0 ;;
  *) usage ;;
esac

cd "$(dirname "$0")"

echo "==> Building release binaries"
swift build -c release --build-system native
BIN_PATH="$(swift build -c release --build-system native --show-bin-path)"
for binary in portly portlyd; do
  [[ -x "$BIN_PATH/$binary" ]] || die "missing $BIN_PATH/$binary after the build"
done

# Everything to install, in one folder: the same layout here and on a host.
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/portly-mini-install.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/bin"
cp "$BIN_PATH/portly" "$BIN_PATH/portlyd" "$STAGE/bin/"
cp -R skills/portly "$STAGE/skill"

# The steps that run where Portly is installed. Plain bash 3.2, as macOS ships it.
cat > "$STAGE/install-steps.sh" <<'STEPS'
set -euo pipefail
stage="$1"
bin_dir="${2:-$HOME/.local/bin}"
portly="$stage/bin/portly"
trap 'rm -rf "$stage"' EXIT
# These calls must never start a daemon from the staging folder.
export PORTLYD="$stage/no-daemon-from-here"

# Who listens on the control port, by command name: only portlyd is stopped.
port="$("$portly" config get apiPort </dev/null)"
listener="$(/usr/sbin/lsof -nP -iTCP:"$port" -sTCP:LISTEN -Fc 2>/dev/null </dev/null | sed -n 's/^c//p' | head -n 1 || true)"
if [[ "$listener" == "portlyd" ]]; then
  echo "==> Stopping portlyd on port $port; these servers stop with it:"
  "$portly" status </dev/null || true
  "$portly" quit </dev/null
  for _ in $(seq 1 150); do
    /usr/sbin/lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1 </dev/null || break
    sleep 0.2
  done
  if /usr/sbin/lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1 </dev/null; then
    echo "install.sh: portlyd still holds port $port; installing anyway" >&2
  fi
elif [[ -n "$listener" ]]; then
  echo "note: port $port is held by '$listener', not portlyd, and left alone." >&2
  echo "      portlyd refuses to start while another process listens there (quit the Portly app first)." >&2
fi

# Renamed into place: a running binary keeps its old file, never a half-written one.
mkdir -p "$bin_dir"
for binary in portly portlyd; do
  cp "$stage/bin/$binary" "$bin_dir/.$binary.new"
  chmod 755 "$bin_dir/.$binary.new"
  mv -f "$bin_dir/.$binary.new" "$bin_dir/$binary"
done
echo "==> Installed $("$bin_dir/portlyd" --version </dev/null) into $bin_dir"

for skills in "$HOME/.claude/skills" "$HOME/.agents/skills"; do
  mkdir -p "$skills"
  rm -rf "$skills/.portly.new"
  cp -R "$stage/skill" "$skills/.portly.new"
  rm -rf "$skills/portly"
  mv "$skills/.portly.new" "$skills/portly"
  echo "==> Installed the skill into $skills/portly"
done

# The portly an agent's shell finds first must be this one.
found="$("${SHELL:-/bin/zsh}" -lic 'command -v portly' </dev/null 2>/dev/null | tail -n 1 || true)"
if [[ -z "$found" ]]; then
  echo "note: $bin_dir is not on the login shell's PATH; add it." >&2
elif [[ "$found" != "$bin_dir/portly" ]]; then
  echo "note: the login shell finds '$found' before $bin_dir/portly (an older Portly CLI?): remove it." >&2
fi
STEPS

if [[ -z "$HOST" ]]; then
  bash "$STAGE/install-steps.sh" "$STAGE" "${PREFIX:-$HOME/.local}/bin"
  exit 0
fi

echo "==> Installing on $HOST"
host_arch="$(ssh "$HOST" uname -m)"
lipo -archs "$STAGE/bin/portlyd" | tr ' ' '\n' | grep -qx "$host_arch" \
  || die "$HOST is $host_arch; these binaries are $(lipo -archs "$STAGE/bin/portlyd")"
host_macos="$(ssh "$HOST" sw_vers -productVersion)"
[[ "${host_macos%%.*}" -ge 14 ]] || die "$HOST runs macOS $host_macos; Portly Mini needs macOS 14 or later"

REMOTE_STAGE="$(ssh "$HOST" 'mktemp -d "${TMPDIR:-/tmp}/portly-mini-install.XXXXXX"')"
[[ -n "$REMOTE_STAGE" ]] || die "could not create a staging folder on $HOST"
scp -q -r "$STAGE/bin" "$STAGE/skill" "$STAGE/install-steps.sh" "$HOST:$REMOTE_STAGE/"
ssh "$HOST" bash "$REMOTE_STAGE/install-steps.sh" "$REMOTE_STAGE"
