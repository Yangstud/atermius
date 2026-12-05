#!/usr/bin/env bash
# ==============================================================================
# Xcode Cloud post-xcodebuild hook for Atermius iOS / iPadOS
#
# Read-only compliance & cleanliness verification after `xcodebuild archive`
# (never mutates signed files inside $CI_ARCHIVE_PATH so Cloud Managed Code
# Signing remains intact):
#   1. Verifies embedded sub-bundles do not collide with main CFBundleIdentifier (ITMS-90685)
#   2. Verifies PrivacyInfo.xcprivacy (ITMS-91053) & arm64 atermius_rdp.framework
#   3. Verifies zero private seed / host-export file leaks
# ==============================================================================
set -euo pipefail

if [ "${CI_XCODEBUILD_ACTION:-}" != "archive" ] || [ -z "${CI_ARCHIVE_PATH:-}" ]; then
  exit 0
fi

ARCHIVE_APP="$CI_ARCHIVE_PATH/Products/Applications/Runner.app"
if [ ! -d "$ARCHIVE_APP" ]; then
  echo "[ERROR] Missing archived Runner.app at $ARCHIVE_APP" >&2
  exit 1
fi

MAIN_BID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$ARCHIVE_APP/Info.plist")"
echo "==> [Xcode Cloud iOS Post-Archive] Auditing embedded bundle IDs (main: $MAIN_BID)..."
/usr/bin/python3 - "$ARCHIVE_APP" "$MAIN_BID" <<'PY'
import plistlib, sys
from pathlib import Path

app = Path(sys.argv[1])
main_bid = sys.argv[2]
collisions = []
for p in sorted(app.rglob("Info.plist")):
    if p.parent == app:
        continue
    try:
        data = plistlib.loads(p.read_bytes())
    except Exception:
        continue
    if data.get("CFBundleIdentifier") == main_bid:
        collisions.append(str(p.relative_to(app)))
if collisions:
    print(f"[ERROR] ITMS-90685 bundle ID collision with {main_bid}: {collisions}", file=sys.stderr)
    sys.exit(1)
PY

if [ ! -f "$ARCHIVE_APP/PrivacyInfo.xcprivacy" ]; then
  echo "[ERROR] Missing PrivacyInfo.xcprivacy in archive (ITMS-91053)" >&2
  exit 1
fi
if [ ! -f "$ARCHIVE_APP/Frameworks/atermius_rdp.framework/atermius_rdp" ]; then
  echo "[ERROR] Missing embedded atermius_rdp.framework in archive" >&2
  exit 1
fi
ARCHIVE_FW_ARCH="$(/usr/bin/lipo -archs "$ARCHIVE_APP/Frameworks/atermius_rdp.framework/atermius_rdp" | xargs)"
if [ "$ARCHIVE_FW_ARCH" != "arm64" ]; then
  echo "[ERROR] Unexpected atermius_rdp.framework architecture in archive: $ARCHIVE_FW_ARCH" >&2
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
  echo "[ERROR] Security gate failed: private seed files detected in archive:" >&2
  echo "$LEAKS" >&2
  exit 1
fi

echo "==> [Xcode Cloud iOS Post-Archive] All compliance & cleanliness gates passed."
