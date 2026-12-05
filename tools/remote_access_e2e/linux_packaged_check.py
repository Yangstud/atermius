#!/usr/bin/env python3
"""Packaged Linux check for remote access and the background service.

Run through linux_packaged_check.sh, which builds the X helper and starts a
private session bus:

  dbus-run-session -- python3 linux_packaged_check.py \\
      --bundle <bundle dir> --server <atermius-server> --work <dir> --xprobe <xprobe>

On a private Xvfb display with openbox, an unlocked keyring and stand-ins for
the tray watcher and the notification service, it drives the real bundle the
way a person would (mouse and keyboard only; MCP is never turned on):

  1. a fresh profile connects to a fresh server and creates the owner account;
  2. Settings > Remote access & security: Remote access on, a PIN, Background
     service and Auto start on; the server accepts the device's advert;
  3. closing the window hides it behind a tray icon, the device stays online;
  4. after the app is stopped, the autostart entry's command starts it with
     --background: no window ever shows, the tray icon is registered, no MCP
     listener exists, and the device comes back online with a PIN;
  5. the server is restarted: the hidden app reconnects and advertises again;
  6. activating the tray icon shows the window.

Every step is recorded in <work>/result.json and <work>/result.txt; a
screenshot is saved for each UI step. Exit code 0 only when every step passed.

The UI coordinates assume the default 1280x720 window and the English UI.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import signal
import socket
import subprocess
import sys
import time
import traceback
import urllib.error
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
PASSWORD = "Packaged-check-pass-1"
PIN = "482193"
OWNER = "packaged-owner@example.test"
ANSI = re.compile(r"\x1b\[[0-9;]*m")


class Failed(AssertionError):
    pass


def check(condition: object, text: str) -> None:
    print(f"    {'ok  ' if condition else 'FAIL'} {text}", flush=True)
    if not condition:
        raise Failed(text)


def note(text: str) -> None:
    print(f"    {text}", flush=True)


def wait_until(condition, timeout: float, step: float = 0.2):
    end = time.monotonic() + timeout
    while True:
        value = condition()
        if value or time.monotonic() > end:
            return value
        time.sleep(step)


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def free_display() -> str:
    for number in range(90, 140):
        if not os.path.exists(f"/tmp/.X11-unix/X{number}") and not os.path.exists(
            f"/tmp/.X{number}-lock"
        ):
            return f":{number}"
    raise RuntimeError("no free X display number")


class Session:
    def __init__(self, args: argparse.Namespace) -> None:
        self.bundle = Path(args.bundle).resolve()
        self.server_binary = Path(args.server).resolve()
        self.xprobe_path = Path(args.xprobe).resolve()
        self.work = Path(args.work).resolve()
        self.home = self.work / "home"
        self.runtime = self.work / "xdg-run"
        self.data = self.work / "server-data"
        self.shots = self.work / "screenshots"
        self.display = free_display()
        self.port = free_port()
        self.origin = f"http://127.0.0.1:{self.port}"
        self.procs: list[subprocess.Popen] = []
        self.server: subprocess.Popen | None = None
        self.server_logs: list[Path] = []
        self.app: subprocess.Popen | None = None
        self.app_logs = 0
        self.shot_count = 0
        self.device_id: str | None = None

    # ------------------------------------------------------------ processes

    def env(self, **extra: str) -> dict[str, str]:
        env = {
            key: value
            for key, value in os.environ.items()
            if not key.startswith("ATERMIUS_") and key not in ("WAYLAND_DISPLAY", "XDG_CONFIG_HOME")
        }
        env.update(
            HOME=str(self.home),
            XDG_RUNTIME_DIR=str(self.runtime),
            DISPLAY=self.display,
            GDK_BACKEND="x11",
            LANG="en_US.UTF-8",
            LANGUAGE="en",
            LC_ALL="en_US.UTF-8",
        )
        env.update(extra)
        return env

    def spawn(self, args, **kwargs) -> subprocess.Popen:
        proc = subprocess.Popen(args, start_new_session=True, **kwargs)
        self.procs.append(proc)
        return proc

    def start_desktop(self) -> None:
        for path in (self.home, self.runtime, self.data, self.shots):
            path.mkdir(parents=True, exist_ok=True)
        os.chmod(self.runtime, 0o700)
        os.chmod(self.data, 0o700)
        self.spawn(
            ["Xvfb", self.display, "-screen", "0", "1400x900x24", "-nolisten", "tcp"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        check(
            wait_until(lambda: os.path.exists(f"/tmp/.X11-unix/X{self.display[1:]}"), 10),
            f"Xvfb runs on {self.display}",
        )
        self.spawn(["openbox"], env=self.env(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(1)
        # The app keeps its keys in the Secret Service; without an unlocked
        # keyring a password prompt would block it.
        for flags in (["--unlock"], ["--start"]):
            subprocess.run(
                ["gnome-keyring-daemon", *flags, "--components=secrets"],
                input=b"packaged-check",
                capture_output=True,
                env=self.env(),
            )
        self.services_log = self.work / "desktop-services.log"
        self.spawn(
            [sys.executable, str(HERE / "desktop_services.py"), str(self.services_log)],
            env=self.env(),
        )
        check(
            wait_until(lambda: "ready" in self.services_text(), 10),
            "tray watcher and notification service are on the session bus",
        )

    def services_text(self) -> str:
        try:
            return self.services_log.read_text()
        except FileNotFoundError:
            return ""

    def server_env(self) -> dict[str, str]:
        env = {key: value for key, value in os.environ.items() if not key.startswith("ATERMIUS_")}
        env.update(
            ATERMIUS_BIND=f"127.0.0.1:{self.port}",
            ATERMIUS_DATA_DIR=str(self.data),
            ATERMIUS_DATABASE_URL=f"sqlite://{self.data}/atermius.db?mode=rwc",
            ATERMIUS_PUBLIC_ORIGIN=self.origin,
            ATERMIUS_REGISTRATION_OPEN="false",
            ATERMIUS_REMOTE_ACCESS_ENABLED="true",
            RUST_LOG="info",
        )
        return env

    def start_server(self) -> None:
        log = self.work / f"server-{len(self.server_logs) + 1}.log"
        self.server_logs.append(log)
        self.server = self.spawn(
            [str(self.server_binary), "serve"],
            env=self.server_env(),
            stdout=open(log, "w"),
            stderr=subprocess.STDOUT,
        )
        check(wait_until(self.instance, 30, 0.3) is not None, f"the server answers on {self.origin}")
        capabilities = self.instance().get("capabilities") or []
        check("remote_access" in capabilities, "the server offers remote access")

    def stop_server(self) -> None:
        assert self.server is not None
        self.server.send_signal(signal.SIGTERM)
        try:
            self.server.wait(15)
        except subprocess.TimeoutExpired:
            self.server.kill()
            self.server.wait(5)
        self.server = None

    def instance(self) -> dict | None:
        try:
            with urllib.request.urlopen(f"{self.origin}/api/v1/instance", timeout=2) as response:
                return json.load(response)
        except (OSError, ValueError):
            return None

    def bootstrap_token(self) -> str:
        result = subprocess.run(
            [str(self.server_binary), "bootstrap"],
            env=self.server_env(),
            capture_output=True,
            text=True,
            timeout=60,
        )
        tokens = re.findall(r"(?<![A-Za-z0-9_-])[A-Za-z0-9_-]{40,}(?![A-Za-z0-9_-])", result.stdout)
        check(result.returncode == 0 and tokens, "the server prints a one-time setup token")
        return tokens[-1]

    def server_lines(self, log: Path | None = None) -> list[str]:
        log = log or self.server_logs[-1]
        try:
            return [ANSI.sub("", line) for line in log.read_text(errors="replace").splitlines()]
        except FileNotFoundError:
            return []

    def server_events(self, message: str, log: Path | None = None) -> list[dict[str, str]]:
        events = []
        for line in self.server_lines(log):
            if message in line:
                events.append(dict(re.findall(r"(\w+)=(\S+)", line.split(message, 1)[1])))
        return events

    def start_app(self, *args: str, command: list[str] | None = None) -> subprocess.Popen:
        self.app_logs += 1
        log = self.work / f"app-{self.app_logs}.log"
        self.app = self.spawn(
            command or [str(self.bundle / "aterm_client"), *args],
            env=self.env(),
            stdout=open(log, "w"),
            stderr=subprocess.STDOUT,
        )
        return self.app

    def stop_app(self) -> None:
        if self.app is None or self.app.poll() is not None:
            return
        self.app.send_signal(signal.SIGTERM)
        try:
            self.app.wait(15)
        except subprocess.TimeoutExpired:
            self.app.kill()
            self.app.wait(5)

    def cleanup(self) -> None:
        for proc in reversed(self.procs):
            if proc.poll() is None:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except OSError:
                    pass
        # Services the session bus started for the app (keyring, portals).
        marker = f"HOME={self.home}".encode()
        for entry in os.listdir("/proc"):
            if not entry.isdigit() or int(entry) == os.getpid():
                continue
            try:
                with open(f"/proc/{entry}/environ", "rb") as f:
                    if marker in f.read().split(b"\0"):
                        os.kill(int(entry), signal.SIGKILL)
            except OSError:
                pass

    # ------------------------------------------------------------------- X

    def xprobe(self, *args: str) -> str:
        return subprocess.run(
            [str(self.xprobe_path), *args],
            capture_output=True,
            text=True,
            env=self.env(),
            timeout=30,
        ).stdout

    def windows(self, pid: int) -> list[tuple[str, str, int, int, int, int]]:
        found = []
        for line in self.xprobe("list").splitlines():
            parts = line.split(" ", 4)
            if len(parts) >= 4 and parts[1] == f"pid={pid}":
                match = re.fullmatch(r"(\d+)x(\d+)\+(-?\d+)\+(-?\d+)", parts[3])
                if match:
                    w, h, x, y = map(int, match.groups())
                    found.append((parts[0], parts[2][4:], w, h, x, y))
        return found

    def main_window(self, pid: int):
        """The app's viewable top-level window (the largest one)."""
        shown = [w for w in self.windows(pid) if w[1] == "viewable" and w[2] >= 600]
        return max(shown, key=lambda w: w[2] * w[3]) if shown else None

    def click(self, x: int, y: int, settle: float = 0.8) -> None:
        window = self.main_window(self.app.pid)
        if window is None:
            raise Failed(f"no window to click at {x},{y}")
        self.xprobe("click", str(window[4] + x), str(window[5] + y))
        time.sleep(settle)

    def scroll(self, x: int, y: int, steps: int) -> None:
        window = self.main_window(self.app.pid)
        self.xprobe("scroll", str(window[4] + x), str(window[5] + y), str(steps))
        time.sleep(0.8)

    def type(self, text: str) -> None:
        self.xprobe("type", text)
        time.sleep(0.3)

    def screenshot(self, name: str) -> Path:
        self.shot_count += 1
        path = self.shots / f"{self.shot_count:02d}-{name}.png"
        subprocess.run(["import", "-window", "root", str(path)], env=self.env(), capture_output=True)
        return path

    # -------------------------------------------------------------- tray/MCP

    def tray_items(self) -> list[str]:
        items = []
        for line in self.services_text().splitlines():
            if line.startswith("register service="):
                items.append(line.split()[1].split("=", 1)[1])
            elif line.startswith("vanished service="):
                name = line.split()[1].split("=", 1)[1]
                if name in items:
                    items.remove(name)
        return items

    def app_tray_item(self) -> str | None:
        suffix = f"-{self.app.pid}-"
        return next((item for item in self.tray_items() if suffix in item), None)

    def listening_ports(self, pid: int) -> list[int]:
        output = subprocess.run(["ss", "-ltnpH"], capture_output=True, text=True).stdout
        ports = []
        for line in output.splitlines():
            if f"pid={pid}," in line:
                local = line.split()[3]
                ports.append(int(local.rsplit(":", 1)[1]))
        return ports

    @staticmethod
    def answers_like_mcp(port: int) -> bool:
        request = urllib.request.Request(
            f"http://127.0.0.1:{port}/mcp",
            json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize"}).encode(),
            {"Content-Type": "application/json", "Host": f"127.0.0.1:{port}"},
        )
        try:
            with urllib.request.urlopen(request, timeout=3) as response:
                return b"jsonrpc" in response.read(4096)
        except urllib.error.HTTPError as error:
            return "Atermius MCP" in (error.headers.get("WWW-Authenticate") or "")
        except OSError:
            return False

    # ------------------------------------------------------------- app files

    @property
    def support(self) -> Path:
        return self.home / ".local/share/com.atermius.aterm_client"

    @property
    def autostart_entry(self) -> Path:
        return self.home / ".config/autostart/atermius.desktop"


# ---------------------------------------------------------------------- steps


def step_sign_up(s: Session) -> None:
    """Owner account created through the UI of the packaged app"""
    token = s.bootstrap_token()
    # Start in account mode: the first screen asks for the server.
    s.support.mkdir(parents=True, exist_ok=True)
    (s.support / "workspace-mode-v1").write_text("server")
    s.start_app()
    check(wait_until(lambda: s.main_window(s.app.pid), 30), "the window appears")
    time.sleep(6)
    s.screenshot("server-url")
    s.click(940, 273)
    s.type(s.origin)
    s.click(955, 446, settle=4)
    s.screenshot("set-up-vault")
    s.click(940, 198)
    s.type(OWNER)
    s.click(930, 249)
    s.type(PASSWORD)
    s.click(930, 301)
    s.type(PASSWORD)
    s.click(940, 352)
    s.type(token)
    s.screenshot("set-up-filled")
    s.click(942, 454, settle=1)
    check(
        wait_until(lambda: (s.instance() or {}).get("setup_required") is False, 60, 0.5),
        "the server has its owner account",
    )
    time.sleep(6)
    s.screenshot("signed-in")
    # "Your saved credentials are private" -> I understand
    s.click(830, 483)


def step_enable(s: Session) -> None:
    """Remote access with a PIN, Background service and Auto start turned on in Settings"""
    s.click(28, 24)  # workspace menu
    s.screenshot("menu")
    s.click(70, 446, settle=1.5)  # Settings
    s.click(305, 332, settle=1.5)  # Remote access & security
    s.screenshot("remote-access-off")
    before = len(s.server_events("remote access advert accepted"))
    s.click(1213, 164, settle=2)  # Remote access switch -> "Set PIN"
    s.screenshot("set-pin")
    s.type(PIN)
    s.click(620, 407)
    s.type(PIN)
    s.click(785, 468, settle=3)  # Set PIN
    s.screenshot("remote-access-on")

    def advertised_with_pin():
        events = s.server_events("remote access advert accepted")[before:]
        return [e for e in events if e.get("remote_access") == "true" and e.get("locked") == "false"]

    adverts = wait_until(advertised_with_pin, 30, 0.5)
    check(adverts, "the server accepted an advert with remote_access=true, locked=false")
    s.device_id = adverts[-1]["device_id"]
    s.scroll(840, 503, 15)
    s.click(1213, 612, settle=1.5)  # Background service
    s.click(1213, 660, settle=1.5)  # Auto start
    s.screenshot("startup-on")
    settings = json.loads((s.support / "app-background-v1.json").read_text())
    check(
        settings.get("background") is True and settings.get("auto_start") is True,
        f"app-background-v1.json has background and auto_start on ({settings})",
    )
    check(s.autostart_entry.exists(), "the autostart entry exists")
    entry = s.autostart_entry.read_text()
    check(
        "--background" in entry and str(s.bundle / "aterm_client") in entry,
        "it starts this bundle with --background",
    )
    listen = s.support / "mcp-listen-v1.json"
    check(
        not listen.exists() or json.loads(listen.read_text()).get("enabled") is not True,
        "MCP was never turned on",
    )


def step_close_hides(s: Session) -> None:
    """Closing the window hides it behind a tray icon; the device stays online"""
    connected = len(s.server_events("remote access control socket connected"))
    window = s.main_window(s.app.pid)
    s.xprobe("close", window[0])
    check(wait_until(lambda: s.main_window(s.app.pid) is None, 10), "the window is hidden")
    check(s.app.poll() is None, "the process keeps running")
    check(wait_until(s.app_tray_item, 10), "a tray icon is registered")
    time.sleep(3)
    closed = [
        e
        for e in s.server_events("remote access control socket closed")
        if e.get("device_id") == s.device_id
    ]
    check(
        len(s.server_events("remote access control socket connected")) == connected and not closed,
        "the control socket stayed connected",
    )


def step_autostart(s: Session) -> None:
    """The autostart command starts the app hidden with a tray icon, no MCP, and online"""
    s.stop_app()
    check(s.app.poll() is not None, "the app stopped")
    check(wait_until(lambda: s.app_tray_item() is None, 10), "its tray icon is gone")
    exec_line = next(
        line[len("Exec=") :]
        for line in s.autostart_entry.read_text().splitlines()
        if line.startswith("Exec=")
    )
    # Desktop entry string escapes: a doubled backslash is one; %% is %.
    command = shlex.split(exec_line.replace("\\\\", "\\").replace("%%", "%"))
    check(command[1:] == ["--background"], f"the entry's arguments are {command[1:]}")
    log_mark = len(s.server_events("remote access advert accepted"))
    s.start_app(command=command)
    shown_at = None
    end = time.monotonic() + 15
    while time.monotonic() < end:
        if s.main_window(s.app.pid):
            shown_at = time.monotonic()
            break
        time.sleep(0.2)
    s.screenshot("background-start")
    check(shown_at is None, "no window was shown for 15 s")
    check(s.app.poll() is None, "the process keeps running")
    check(s.app_tray_item(), "a tray icon is registered")
    ports = s.listening_ports(s.app.pid)
    check(not any(s.answers_like_mcp(port) for port in ports), f"no MCP listener (listening: {ports})")

    def online():
        events = s.server_events("remote access advert accepted")[log_mark:]
        return [
            e
            for e in events
            if e.get("device_id") == s.device_id
            and e.get("remote_access") == "true"
            and e.get("locked") == "false"
        ]

    check(wait_until(online, 45, 0.5), "the device is online again and accepting (advert accepted)")


def step_server_restart(s: Session) -> None:
    """After a server restart the hidden app reconnects and advertises again"""
    s.stop_server()
    time.sleep(3)
    s.start_server()
    log = s.server_logs[-1]

    def back():
        connected = [
            e
            for e in s.server_events("remote access control socket connected", log)
            if e.get("device_id") == s.device_id
        ]
        accepted = [
            e
            for e in s.server_events("remote access advert accepted", log)
            if e.get("device_id") == s.device_id and e.get("remote_access") == "true"
        ]
        return connected and accepted

    started = time.monotonic()
    check(wait_until(back, 90, 0.5), "the app reconnected and its advert was accepted")
    note(f"back after {time.monotonic() - started:.1f} s")
    check(s.app.poll() is None and s.main_window(s.app.pid) is None, "still running and hidden")


def step_tray_opens(s: Session) -> None:
    """Activating the tray icon shows the window"""
    item = s.app_tray_item()
    check(item, "the tray icon is still registered")
    subprocess.run(
        [
            "gdbus",
            "call",
            "--session",
            "--dest",
            item,
            "--object-path",
            "/StatusNotifierItem",
            "--method",
            "org.kde.StatusNotifierItem.Activate",
            "0",
            "0",
        ],
        capture_output=True,
        env=s.env(),
        timeout=10,
    )
    check(wait_until(lambda: s.main_window(s.app.pid), 10), "the window is shown")
    time.sleep(2)
    s.screenshot("shown-from-tray")


STEPS = [step_sign_up, step_enable, step_close_hides, step_autostart, step_server_restart, step_tray_opens]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--bundle", required=True)
    parser.add_argument("--server", required=True)
    parser.add_argument("--work", required=True)
    parser.add_argument("--xprobe", required=True)
    args = parser.parse_args()
    session = Session(args)
    results: list[dict[str, str]] = []
    failed = False
    try:
        session.start_desktop()
        session.start_server()
        for step in STEPS:
            title = step.__doc__ or step.__name__
            if failed:
                results.append({"step": title, "result": "SKIPPED"})
                continue
            print(f"\n=== {title}", flush=True)
            try:
                step(session)
                results.append({"step": title, "result": "PASS"})
                print("  PASS", flush=True)
            except Exception as error:  # noqa: BLE001
                failed = True
                traceback.print_exc()
                try:
                    note(f"screenshot {session.screenshot('failure')}")
                except Exception:  # noqa: BLE001
                    pass
                results.append({"step": title, "result": f"FAIL: {error}"})
                print("  FAIL", flush=True)
    except Exception as error:  # noqa: BLE001
        failed = True
        traceback.print_exc()
        results.append({"step": "setup", "result": f"FAIL: {error}"})
    finally:
        session.cleanup()
    summary = {
        "check": "linux_packaged_check",
        "bundle": str(session.bundle),
        "passed": not failed,
        "finished_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "steps": results,
    }
    (session.work / "result.json").write_text(json.dumps(summary, indent=1) + "\n")
    lines = [f"{'PASS' if not failed else 'FAIL'} linux_packaged_check {summary['finished_at']}"]
    lines += [f"  {r['result']}  {r['step']}" for r in results]
    (session.work / "result.txt").write_text("\n".join(lines) + "\n")
    print("\n=== summary")
    print("\n".join(lines))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
