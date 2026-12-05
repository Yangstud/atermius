#!/usr/bin/env bash
# ==============================================================================
# Xcode Cloud post-xcodebuild hook for Atermius macOS
#
# Verifies embedded libatermius_rdp.dylib and zero private seed leaks after
# `xcodebuild archive` and before Xcode Cloud signs & uploads to TestFlight / MAS.
# ==============================================================================
set -euo pipefail

if [ "${CI_XCODEBUILD_ACTION:-}" != "archive" ] || [ -z "${CI_ARCHIVE_PATH:-}" ]; then
  exit 0
fi

ARCHIVE_APP="$CI_ARCHIVE_PATH/Products/Applications/Atermius.app"
if [ ! -d "$ARCHIVE_APP" ]; then
  echo "[ERROR] Missing archived Atermius.app at $ARCHIVE_APP" >&2
  exit 1
fi

if [ ! -f "$ARCHIVE_APP/Contents/Frameworks/libatermius_rdp.dylib" ]; then
  echo "[ERROR] Missing embedded libatermius_rdp.dylib in $ARCHIVE_APP" >&2
  exit 1
fi

LEAKS="$(
  find "$ARCHIVE_APP" -type f \( \
    -name "atermius-local-seed.json" -o \
    -name "atermius-auto-import.json" -o \
    -name "termius-export*" -o \
    -name "termius-hosts*" -o \
    -name "termius-labeled-hosts*" -o \
    -name "termius-openssh-bundle*" -o \
    -name "ssh_config" \
  \) -print 2>/dev/null || true
)"
if [ -n "$LEAKS" ]; then
  echo "[ERROR] Security gate failed: private seed files detected in macOS archive:" >&2
  echo "$LEAKS" >&2
  exit 1
fi

echo "==> [Xcode Cloud macOS Post-Archive] All compliance & cleanliness gates passed."
