"""Exercise the generated MCP entry with an isolated loopback OpenSSH server.

Usage: python3 test/openssh.py /absolute/path/to/atermius-mcp-linux
Requires Linux, sshd, ssh-keygen and a local account permitted to run sshd.
"""
import contextlib
import json
import os
from pathlib import Path
import pwd
import pty
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import tomllib


def check(args, **kwargs):
    return subprocess.run(args, check=True, timeout=15, capture_output=True, text=True, **kwargs)


def tty_login(argv):
    master, slave = pty.openpty()
    try:
        with subprocess.Popen(argv, stdin=slave, stdout=slave, stderr=slave) as shell:
            os.close(slave)
            slave = None
            try:
                # Shell input echo must not itself contain the success marker.
                os.write(master, b"test -t 0 && printf '%s%s\\n' CLI_TTY_ OK\nexit 0\n")
                output = bytearray()
                deadline = time.monotonic() + 15
                while b"CLI_TTY_OK" not in output and time.monotonic() < deadline:
                    if select.select([master], [], [], 0.25)[0]:
                        output.extend(os.read(master, 4096))
                assert b"CLI_TTY_OK" in output, "interactive CLI failed to allocate a remote TTY"
                assert shell.wait(timeout=5) == 0
            finally:
                shell.kill()
    finally:
        if slave is not None:
            os.close(slave)
        os.close(master)


def run(binary, root):
    for key in ("server", "client"):
        check(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", root / key])
    user = pwd.getpwuid(os.getuid()).pw_name
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    (root / "known hosts").write_text(f"[127.0.0.1]:{port} " + (root / "server.pub").read_text())
    sample = root / "operator's service log"
    sample.write_text("busy\nready\n")
    (root / "sshd_config").write_text(
        f"Port {port}\nListenAddress 127.0.0.1\nHostKey {root}/server\nPidFile {root}/pid\n"
        f"AuthorizedKeysFile {root}/client.pub\nAllowUsers {user}\nStrictModes no\n"
        "PasswordAuthentication no\nKbdInteractiveAuthentication no\nUsePAM no\n"
        "PermitRootLogin prohibit-password\nAllowAgentForwarding no\nAllowTcpForwarding no\n")
    sshd = shutil.which("sshd") or "/usr/sbin/sshd"
    with contextlib.ExitStack() as cleanup:
        daemon = subprocess.Popen([sshd, "-D", "-e", "-f", root / "sshd_config"],
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        cleanup.callback(daemon.wait, 5)
        cleanup.callback(daemon.terminate)
        for _ in range(100):
            if daemon.poll() is not None:
                raise RuntimeError("temporary sshd exited; check sshd and local account availability")
            try:
                with socket.create_connection(("127.0.0.1", port), 0.1):
                    break
            except OSError:
                time.sleep(0.03)
        destination = ["-F", "/dev/null", "-l", user, "-p", str(port), "-i", str(root / "client"),
                       "--known-hosts", str(root / "known hosts"), "--host", "127.0.0.1"]
        options = ["--log-source", str(sample), *destination]
        file = root / "mcp.json"
        tty_login([binary, "login", "--write-mcp", file, *options])
        cleanup.callback(subprocess.run, [binary, "logout", *destination], capture_output=True, timeout=5)
        # A new SSH authentication cannot succeed from this point onward.
        # Successful tool calls now prove they used the CLI's authenticated master.
        (root / "client.pub").unlink()
        entry = json.loads(file.read_text())["mcpServers"]["atermius-mcp-linux"]
        toml = check([binary, "mcp-config", "--format", "toml", *options]).stdout
        assert tomllib.loads(toml)["mcp_servers"]["atermius-mcp-linux"] == entry
        assert "PRIVATE KEY" not in file.read_text()
        proc = subprocess.Popen([entry["command"], *entry["args"]], stdin=subprocess.PIPE,
                                stdout=subprocess.PIPE, text=True)
        cleanup.callback(proc.wait, 5)
        cleanup.callback(proc.kill)
        next_id = 0

        def send(method, params, notification=False):
            nonlocal next_id
            msg = {"jsonrpc": "2.0", "method": method, "params": params}
            if not notification:
                next_id += 1
                msg["id"] = next_id
            proc.stdin.write(json.dumps(msg) + "\n")
            proc.stdin.flush()
            if not notification:
                response = json.loads(proc.stdout.readline())
                assert response["id"] == next_id, response
                return response["result"]

        init = send("initialize", {"protocolVersion": "2025-11-25", "clientInfo": {"name": "smoke", "version": "1"},
                                   "capabilities": {}})
        assert init["serverInfo"]["name"] == "atermius-mcp-linux"
        send("notifications/initialized", {}, notification=True)
        tools = {tool["name"]: tool for tool in send("tools/list", {})["tools"]}
        assert set(tools) == {"hosts_list", "ssh_login", "ssh_logout", "host_get", "ssh_check", "ssh_system_overview", "ssh_process_snapshot", "ssh_service_logs"}
        assert tools["ssh_service_logs"]["inputSchema"]["properties"]["source"]["enum"] == [str(sample)]
        assert all("outputSchema" in tool for tool in tools.values())

        def call(name, **arguments):
            return send("tools/call", {"name": name, "arguments": arguments})

        assert call("host_get")["structuredContent"]["host"] == "127.0.0.1"
        assert call("ssh_check")["structuredContent"]["authenticated"]
        assert call("ssh_system_overview")["structuredContent"]["cpu_cores"] > 0
        assert len(call("ssh_process_snapshot", limit=2)["structuredContent"]["items"]) == 2
        assert call("ssh_service_logs", source=str(sample), contains="ready")["structuredContent"]["lines"] == ["ready"]
        assert call("ssh_service_logs", source="/not-configured")["isError"]
        assert call("ssh_process_snapshot", limit=0)["isError"]
        assert call("ssh_check", host="elsewhere")["isError"]
        check([binary, "logout", *destination])
        assert call("ssh_check")["isError"]
        proc.stdin.close()
        assert proc.wait(timeout=5) == 0


if __name__ == "__main__":
    signal.alarm(60)
    with tempfile.TemporaryDirectory(prefix="atermius-openssh-") as folder:
        run(str(Path(sys.argv[1]).resolve()), Path(folder))
    print("CLI SSH login, connection reuse, JSON/TOML configuration, MCP discovery and tool calls passed.")
