# Remote access end-to-end checks

Checks for remote access between devices and the background service
([design](../../docs/REMOTE-ACCESS-DESIGN.md) §23). They complement the
unit and widget tests of each part.

| Check | What it runs against | Where |
| --- | --- | --- |
| Headless clients | the real server binary and three in-process clients | `apps/client/test/remote_access_real_server_test.dart` |
| Black-box gates G1/G5/G8/G9/G14 | the real server over HTTP and raw WebSockets | `integration/test_remote_access.py` |
| Packaged Linux | the Linux bundle under Xvfb, driven with mouse and keyboard | `linux_packaged_check.sh` |
| Android device | an Android device or VM over adb | `android_vm_check.sh` |

## Headless clients

```sh
cd server && cargo build --locked
cd ../apps/client
ATERMIUS_TEST_SERVER_BINARY=<target dir>/debug/atermius-server \
  flutter test --no-pub --dart-define=CONSOLE_ACCEPTANCE=true \
  test/remote_access_real_server_test.dart
```

`<target dir>` is `$CARGO_TARGET_DIR` when set, else `server/target`. The
test starts the server with remote access on and `RUST_LOG=trace`. Device A
is the target, B is a sibling device of the same account (enrolled with A's
approval, so its key pins are seeded), and X belongs to another account. The
scenarios run in order, each building on the previous one:

- wrong-PIN lockout, then a 30 s idle window with no application frames and
  no links;
- SSH, SFTP and SCP through A, and "Files" for A's own SSH session;
- Telnet, VNC (fake RFB server) and RDP (TCP echo) through A;
- the egress floor (G10);
- console spawn (needs `CONSOLE_ACCEPTANCE`, and the test fails if it did not
  run);
- byte-exact serial over a socat pty pair;
- attach under the control lease;
- PIN off, then allow, revoke and deny;
- lock and unlock, then Remote access off;
- X cannot see or link A;
- a final scan of the server log and every database file for the PIN, the
  password and every ticket.

Requirements and options:

- **Tools on PATH:** `sshd`, `ssh-keygen` and `socat`.
- **Console spawn** needs `libflutter_pty.so`. The test compiles it with `cc`
  from the pub cache when the plugin library is not already loadable.
- **RDP engine:** with `ATERMIUS_RDP_LIBRARY=<libatermius_rdp.so>` the RDP
  scenario also checks that the engine connects through the route tunnel.
  Build the engine from `apps/client/native/desktop` with CMake, passing
  an unpacked FreeRDP source tree as `FETCHCONTENT_SOURCE_DIR_FREERDP`.
- **`RA_E2E_KEEP=1`** keeps the temporary directory: server log, database and
  per-device storage.

The scenarios are dense, so A's handshake limit of 10 per requester per
minute can answer `HANDSHAKE_RATE_LIMITED`. The test then waits for the
advertised `retry_after` once and notes it; it does not loosen the limit.

## Black-box gates

```sh
CARGO_TARGET_DIR=<target dir> python3 -m pytest -q integration/test_remote_access.py
```

The module sets `ATERMIUS_SERVER_EXTRA_ENV`, which `integration/conftest.py`
passes to the server it starts. That turns on remote access and the Web
desktop bridge, and sets trace logging. The module skips against an external
server (`ATERMIUS_TEST_BASE_URL`).

## Packaged Linux

```sh
bash tools/remote_access_e2e/linux_packaged_check.sh [bundle dir]
```

**Setup.** The script runs a private Xvfb display with openbox, a private
session bus, an unlocked keyring, and stand-ins for the tray watcher and the
notification service (`desktop_services.py`). It starts a fresh server with
remote access on.

**Steps.** It drives the real bundle with mouse and keyboard only, through
`xprobe.c` (built with `cc`); MCP is never turned on.

1. A fresh profile creates the owner account.
2. In Settings, it turns on Remote access with a PIN, then Background service
   and Auto start. The server must accept an advert with `remote_access=true`.
3. It closes the window. The window must hide behind a tray icon while the
   control socket stays connected.
4. It stops the app and runs the autostart entry's command (`--background`).
   For 15 s no window may show; the tray icon must be registered; no MCP
   listener may exist; and the device must advertise again.
5. It restarts the server. The hidden app must reconnect and advertise again.
6. It activates the tray icon. The window must show.

**Results.** Results go to `<work>/result.json` and `<work>/result.txt`, with a
screenshot per UI step in `<work>/screenshots/`. Set `ATERMIUS_CHECK_RECORD`
to append one `PASS`/`FAIL`/`SKIP` line per run to a file. Exit codes: 0
passed, 1 a step failed, 2 the check could not run (missing bundle, server
or tool).

**Inputs.**

- **Bundle:** the release bundle under `apps/client/build/linux/x64/`,
  otherwise the debug bundle, or the path given as the first argument or in
  `ATERMIUS_LINUX_BUNDLE`.
- **Server:** `ATERMIUS_SERVER_BINARY`, or else the debug or release build in
  the cargo target directory.
- **Packages:** `xvfb`, `openbox`, `dbus`, `gnome-keyring`, `imagemagick`,
  `iproute2`, `python3-gi`, `libx11-dev`, `libxtst-dev`.

The clicks assume the default 1280×720 window and the English UI. If the
layout of the sign-up form, the workspace menu or the Remote access &
security page changes, update the coordinates in `linux_packaged_check.py`
(the screenshots show where each click landed).

## Android device

```sh
bash tools/remote_access_e2e/android_vm_check.sh
```

Set `ATERMIUS_ANDROID_SERIAL` to the adb serial of the test device (for example `192.0.2.10:5555`).

**Steps.**

1. With the app open, the shared foreground service (`BackgroundAgentService`)
   must run. After Back twice, the same process, the foreground service and
   its notification must remain while no activity is in front.
2. With `ATERMIUS_ANDROID_ALLOW_REBOOT=1` only: the device is rebooted. With
   Auto start on, the app must start its foreground service without opening
   an activity.

**What the script does not touch.** It never changes app settings or data,
never uninstalls and never downgrades. `ATERMIUS_ANDROID_APK` installs an APK
with `adb install -r`. A build whose version code is lower than the installed
one, or that is signed with another key, is refused by Android, and the
script reports that it could not run. The VM holds its owner's data, and
rebooting it needs the owner's consent, so the reboot step is off by default.

**Preconditions, set by hand in the app on the device.** Sign in. In Settings
› Remote access & security, turn on Background service, and Auto start for
the reboot step. Also turn on Remote access, or enable MCP, so that the
service has a reason to run. Without them the script exits with 2 ("could
not run").
