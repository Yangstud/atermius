#!/usr/bin/env bash
# Android device check for the background service (design §23):
#   1. with Background service on and a reason active (Remote access serving,
#      or MCP), the shared foreground service survives Back: the activity
#      finishes, the process and the foreground notification stay;
#   2. (only with ATERMIUS_ANDROID_ALLOW_REBOOT=1) after a reboot with Auto
#      start on, the app starts by itself, with no activity, and its
#      foreground service runs.
#
#   bash tools/remote_access_e2e/android_vm_check.sh
#
# Environment:
#   ATERMIUS_ANDROID_SERIAL       adb serial of the test device (required,
#                                 e.g. 192.0.2.10:5555)
#   ATERMIUS_ANDROID_APK          optional APK to install first. Installed with
#                                 `adb install -r` only: never uninstalled,
#                                 never downgraded (-d), data never cleared.
#   ATERMIUS_ANDROID_ALLOW_REBOOT 1 to run the reboot step. Off by default: the
#                                 shared test VM is not rebooted without its
#                                 owner's consent.
#   ATERMIUS_CHECK_RECORD         a file that gets one PASS/FAIL/SKIP line
#
# Preconditions set in the app on the device (the script does not change app
# settings or data): signed in, Settings > Remote access & security >
# Background service on (and Auto start on for step 2), and Remote access on
# (or MCP enabled) so that the background service has a reason to run.
#
# Exit code: 0 passed, 1 a step failed, 2 the check could not run.
set -uo pipefail

serial=${ATERMIUS_ANDROID_SERIAL:-}
if [[ -z "$serial" ]]; then
  echo "SKIP android_vm_check: set ATERMIUS_ANDROID_SERIAL to the test device's adb serial" >&2
  exit 2
fi
package=com.atermius.aterm_client
service=BackgroundAgentService
stamp() { date -u +%Y-%m-%dT%H:%M:%SZ; }

record() {
  echo "$1"
  if [[ -n "${ATERMIUS_CHECK_RECORD:-}" ]]; then
    echo "$1" >>"$ATERMIUS_CHECK_RECORD"
  fi
}

cannot_run() {
  record "SKIP android_vm_check $(stamp) could not run: $1"
  exit 2
}

failed=0
check() {
  local condition=$1 text=$2
  if eval "$condition"; then
    echo "    ok   $text"
  else
    echo "    FAIL $text"
    failed=1
  fi
}

adbs() { timeout 30 adb -s "$serial" "$@"; }

command -v adb >/dev/null 2>&1 || cannot_run "adb is not installed"
if [[ "$serial" == *:* ]]; then
  timeout 15 adb connect "$serial" >/dev/null 2>&1
fi
[[ "$(adbs get-state 2>/dev/null)" == "device" ]] ||
  cannot_run "$serial is not reachable or not authorized (adb get-state)"

echo "device: $serial ($(adbs shell getprop ro.product.model | tr -d '\r'), Android $(adbs shell getprop ro.build.version.release | tr -d '\r'))"

if [[ -n "${ATERMIUS_ANDROID_APK:-}" ]]; then
  [[ -f "$ATERMIUS_ANDROID_APK" ]] || cannot_run "no APK at $ATERMIUS_ANDROID_APK"
  echo "installing $ATERMIUS_ANDROID_APK with install -r"
  out=$(timeout 300 adb -s "$serial" install -r "$ATERMIUS_ANDROID_APK" 2>&1)
  echo "$out" | tail -n 2
  [[ "$out" == *Success* ]] || cannot_run "install -r failed (signature or version mismatch?)"
fi

package_dump=$(adbs shell dumpsys package "$package" 2>/dev/null)
[[ -n "$package_dump" && "$package_dump" == *"versionName"* ]] || cannot_run "$package is not installed"
version=$(echo "$package_dump" | grep -m1 -o 'versionName=[^ ]*' | tr -d '\r')
echo "installed: $version"
# A service without intent filters is not listed by dumpsys; the boot
# permission arrived together with the shared background service.
[[ "$package_dump" == *"android.permission.RECEIVE_BOOT_COMPLETED"* ]] ||
  cannot_run "the installed build ($version) predates the background service (no RECEIVE_BOOT_COMPLETED); install one that has it (ATERMIUS_ANDROID_APK)"

foreground_service() {
  adbs shell dumpsys activity services "$package" 2>/dev/null | tr -d '\r' |
    awk -v s="$service" '$0 ~ "ServiceRecord" && $0 ~ s {found=1} found && /isForeground=true/ {print "yes"; exit}'
}
process_alive() { [[ -n "$(adbs shell pidof "$package" 2>/dev/null | tr -d '\r')" ]]; }
resumed_activity() {
  adbs shell dumpsys activity activities 2>/dev/null | tr -d '\r' | grep -E 'mResumedActivity|topResumedActivity' | grep -c "$package"
}

echo
echo "=== the background service survives Back"
adbs shell am start -W -n "$package/.MainActivity" >/dev/null 2>&1
sleep 8
if [[ "$(foreground_service)" != "yes" ]]; then
  cannot_run "no foreground $service after starting the app: turn on Background service and Remote access (or MCP) in the app first"
fi
echo "    ok   the foreground service runs while the app is open"
before_pid=$(adbs shell pidof "$package" | tr -d '\r')
adbs shell input keyevent KEYCODE_BACK
sleep 1
adbs shell input keyevent KEYCODE_BACK
sleep 10
check '[[ "$(resumed_activity)" == 0 ]]' "the activity is no longer in front"
check 'process_alive' "the process is still running"
check '[[ "$(adbs shell pidof "$package" | tr -d "\r")" == "$before_pid" ]]' "it is the same process ($before_pid)"
check '[[ "$(foreground_service)" == "yes" ]]' "the foreground service is still running"
check 'adbs shell dumpsys notification 2>/dev/null | grep -q "pkg=$package"' "its notification is still posted"

if [[ "${ATERMIUS_ANDROID_ALLOW_REBOOT:-0}" == 1 ]]; then
  echo
  echo "=== after a reboot, Auto start brings the background service back"
  adbs reboot
  sleep 20
  for _ in $(seq 1 60); do
    timeout 10 adb connect "$serial" >/dev/null 2>&1
    [[ "$(adbs shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" == 1 ]] && break
    sleep 5
  done
  check '[[ "$(adbs shell getprop sys.boot_completed 2>/dev/null | tr -d "\r")" == 1 ]]' "the device booted"
  ok=""
  for _ in $(seq 1 24); do
    if process_alive && [[ "$(foreground_service)" == "yes" ]]; then
      ok=1
      break
    fi
    sleep 5
  done
  check '[[ -n "$ok" ]]' "the app runs its foreground service after boot"
  check '[[ "$(resumed_activity)" == 0 ]]' "without opening an activity"
else
  echo
  echo "=== reboot step skipped (set ATERMIUS_ANDROID_ALLOW_REBOOT=1 to run it)"
fi

if [[ "$failed" == 0 ]]; then
  record "PASS android_vm_check $(stamp) $serial $version"
  exit 0
fi
record "FAIL android_vm_check $(stamp) $serial $version"
exit 1
