#!/usr/bin/env bash
# Packaged Linux check for remote access between devices and the background
# service: Xvfb, autostart --background without MCP, the tray icon, and the
# reconnect after a server restart. See README.md in this directory.
#
#   bash tools/remote_access_e2e/linux_packaged_check.sh [bundle dir]
#
# Environment:
#   ATERMIUS_LINUX_BUNDLE   bundle directory (default: the release bundle,
#                           else the debug bundle, under apps/client/build)
#   ATERMIUS_SERVER_BINARY  atermius-server (default: $CARGO_TARGET_DIR or
#                           server/target, debug then release)
#   ATERMIUS_CHECK_WORK     work directory (default: a new temporary one)
#   ATERMIUS_CHECK_RECORD   a file that gets one PASS/FAIL line per run
#
# Exit code: 0 passed, 1 a step failed, 2 the check could not run.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$here/../.." && pwd)

record() {
  local line="$1"
  echo "$line"
  if [[ -n "${ATERMIUS_CHECK_RECORD:-}" ]]; then
    echo "$line" >>"$ATERMIUS_CHECK_RECORD"
  fi
}

cannot_run() {
  record "SKIP linux_packaged_check $(date -u +%Y-%m-%dT%H:%M:%SZ) could not run: $1"
  exit 2
}

bundle=${1:-${ATERMIUS_LINUX_BUNDLE:-}}
if [[ -z "$bundle" ]]; then
  for candidate in "$repo/apps/client/build/linux/x64/release/bundle" \
    "$repo/apps/client/build/linux/x64/debug/bundle"; do
    if [[ -x "$candidate/aterm_client" ]]; then
      bundle=$candidate
      break
    fi
  done
fi
[[ -n "$bundle" && -x "$bundle/aterm_client" ]] ||
  cannot_run "no Linux bundle (build one with: cd apps/client && flutter build linux)"

server=${ATERMIUS_SERVER_BINARY:-}
if [[ -z "$server" ]]; then
  target=${CARGO_TARGET_DIR:-$repo/server/target}
  for candidate in "$target/debug/atermius-server" "$target/release/atermius-server"; do
    if [[ -x "$candidate" ]]; then
      server=$candidate
      break
    fi
  done
fi
[[ -n "$server" && -x "$server" ]] ||
  cannot_run "no atermius-server binary (cd server && cargo build --locked)"

for tool in Xvfb openbox dbus-run-session gnome-keyring-daemon gdbus import ss cc python3; do
  command -v "$tool" >/dev/null 2>&1 || cannot_run "missing tool: $tool"
done
python3 -c 'import gi; gi.require_version("Gio", "2.0"); from gi.repository import Gio' 2>/dev/null ||
  cannot_run "missing python3-gi"

work=${ATERMIUS_CHECK_WORK:-$(mktemp -d "${TMPDIR:-/tmp}/remote-access-linux-check.XXXXXX")}
mkdir -p "$work"
cc -O2 -o "$work/xprobe" "$here/xprobe.c" -lX11 -lXtst ||
  cannot_run "could not build the X helper (needs libx11-dev and libxtst-dev)"

echo "bundle: $bundle"
echo "server: $server"
echo "work:   $work"
status=0
dbus-run-session -- python3 "$here/linux_packaged_check.py" \
  --bundle "$bundle" --server "$server" --work "$work" --xprobe "$work/xprobe" || status=$?

if [[ -f "$work/result.txt" ]]; then
  record "$(head -n 1 "$work/result.txt") ($work)"
else
  record "FAIL linux_packaged_check $(date -u +%Y-%m-%dT%H:%M:%SZ) no result ($work)"
  status=1
fi
exit "$status"
