"""Black-box gates for remote access between devices (design §17, §23).

Runs against a suite-started server with remote access and the Web desktop
bridge switched on, over plain HTTP and raw WebSockets:

* G1  object authorization: another account cannot see, link, delete or get
      a desktop ticket for a device; forged and foreign tickets get 4401.
* G5  Origin: a wrong or repeated Origin is refused with 403 before the
      upgrade on the control, link and desktop sockets; no Origin is fine.
* G8  one-use tickets: control and link tickets work once; a repeated
      request_id mints a new ticket and the old one stops working.
* G9  no secrets: no ticket or login verifier appears in the trace-level
      server log or in any database file, and the log is not empty.
* G14 caps: pre-auth admission per network, the first-frame size limit,
      ticket issuance rate, the per-device control cap and the pairing
      timeout.
"""

from __future__ import annotations

import base64
import json
import os
import secrets
import socket
import ssl
import struct
import time
import urllib.parse
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import pytest

from conftest import ApiClient, SigningKey, b64url, jcs
from test_acceptance import _issue_account_invitation, _new_account_registration
from test_notifications import _database_path, _error_code, _read_exact, _send_client_frame

# Read by conftest's api fixture for the server it starts.
ATERMIUS_SERVER_EXTRA_ENV = {
    "ATERMIUS_REMOTE_ACCESS_ENABLED": "true",
    "ATERMIUS_REMOTE_ACCESS_SERVER_DESKTOP": "true",
    # Nothing listens there: the bridge is only switched on so the desktop
    # socket's pre-upgrade checks can be exercised.
    "ATERMIUS_GUACD_ADDRESS": "127.0.0.1:4822",
    "RUST_LOG": "trace",
}

CONTROL = "/remote/v1/control"
LINK = "/remote/v1/link"
DESKTOP = "/remote/v1/desktop"
ADVERT_DOMAIN = b"atermius-remote-advert-v1\x00"

# Every ticket this module saw, for the G9 scan at the end.
SEEN_TICKETS: set[str] = set()
SEEN_LINK_IDS: set[str] = set()


# --------------------------------------------------------------------------
# WebSocket helpers


class Socket:
    def __init__(self, connection: socket.socket, reader: Any) -> None:
        self.connection = connection
        self.reader = reader

    def send_text(self, value: dict[str, Any] | str) -> None:
        text = value if isinstance(value, str) else json.dumps(value, separators=(",", ":"))
        _send_client_frame(self.connection, 0x1, text.encode("utf-8"))

    def receive(self, timeout: float = 8) -> tuple[int, bytes]:
        self.connection.settimeout(timeout)
        while True:
            first, second = _read_exact(self.reader, 2)
            opcode = first & 0x0F
            size = second & 0x7F
            if size == 126:
                size = struct.unpack("!H", _read_exact(self.reader, 2))[0]
            elif size == 127:
                size = struct.unpack("!Q", _read_exact(self.reader, 8))[0]
            payload = _read_exact(self.reader, size)
            if opcode == 0x9:
                _send_client_frame(self.connection, 0xA, payload)
                continue
            return opcode, payload

    def receive_json(self, timeout: float = 8) -> dict[str, Any]:
        opcode, payload = self.receive(timeout)
        assert opcode == 0x1, f"expected a text frame, got opcode {opcode} {payload[:64]!r}"
        value = json.loads(payload.decode("utf-8"))
        assert isinstance(value, dict)
        return value

    def close_code(self, timeout: float = 8) -> int | None:
        """Reads until the server's close frame and returns its code."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                opcode, payload = self.receive(max(0.2, deadline - time.monotonic()))
            except (EOFError, OSError):
                return None
            if opcode == 0x8:
                return struct.unpack("!H", payload[:2])[0] if len(payload) >= 2 else None
        raise AssertionError("the server did not close the socket in time")

    def close(self) -> None:
        try:
            _send_client_frame(self.connection, 0x8, struct.pack("!H", 1000))
        except OSError:
            pass
        try:
            self.connection.close()
        except OSError:
            pass


def _upgrade(
    base_url: str,
    path: str,
    *,
    origins: tuple[str, ...] = (),
) -> tuple[int, bytes, Socket | None]:
    """Sends a WebSocket upgrade; returns (status, body, socket if 101)."""
    parsed = urllib.parse.urlsplit(base_url)
    host = parsed.hostname or "127.0.0.1"
    port = parsed.port or (443 if parsed.scheme == "https" else 80)
    connection = socket.create_connection((host, port), timeout=8)
    if parsed.scheme == "https":
        connection = ssl.create_default_context().wrap_socket(connection, server_hostname=host)
    connection.settimeout(8)
    reader = connection.makefile("rb")
    key = base64.b64encode(secrets.token_bytes(16)).decode("ascii")
    origin_headers = "".join(f"Origin: {value}\r\n" for value in origins)
    connection.sendall(
        (
            f"GET {path} HTTP/1.1\r\n"
            f"Host: {parsed.netloc}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n"
            f"{origin_headers}"
            "\r\n"
        ).encode("ascii")
    )
    status = int(reader.readline().decode("latin-1").split(" ", 2)[1])
    headers: dict[str, str] = {}
    while True:
        line = reader.readline()
        if line in (b"\r\n", b"\n", b""):
            break
        name, _, value = line.decode("latin-1").partition(":")
        headers[name.strip().lower()] = value.strip()
    if status == 101:
        return status, b"", Socket(connection, reader)
    body = b""
    length = int(headers.get("content-length", "0") or "0")
    if length:
        body = _read_exact(reader, length)
    connection.close()
    return status, body, None


def _uniform(response) -> dict[str, Any]:
    """An error body without its per-request id."""
    body = response.json()
    error = dict(body.get("error") or {})
    error.pop("request_id", None)
    return {"status": response.status, "error": error}


def _body_code(body: bytes) -> str | None:
    try:
        decoded = json.loads(body.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return None
    error = decoded.get("error") if isinstance(decoded, dict) else None
    return error.get("code") if isinstance(error, dict) else None


# --------------------------------------------------------------------------
# Remote access helpers


def _iid() -> str:
    return b64url(os.urandom(16))


def _control_ticket(api: ApiClient, token: str, instance_id: str) -> str:
    response = api.request(
        "POST",
        "/api/v1/remote/control-tickets",
        token=token,
        json_body={"instance_id": instance_id},
    )
    assert response.status in (200, 201), f"control ticket: {response.status} {response.json()}"
    ticket = response.json()["ticket"]
    SEEN_TICKETS.add(ticket)
    return ticket


def _hello(ticket: str, instance_id: str, *, primary: bool, roles: list[str]) -> dict[str, Any]:
    return {
        "type": "hello",
        "v": 1,
        "ticket": ticket,
        "instance_id": instance_id,
        "primary": primary,
        "roles": sorted(roles),
        "client": {"platform": "linux", "version": "pytest"},
        "device_name": "pytest",
    }


def _connect_control(
    api: ApiClient,
    token: str,
    *,
    primary: bool = False,
    roles: tuple[str, ...] = ("requester",),
) -> tuple[Socket, str]:
    instance_id = _iid()
    ticket = _control_ticket(api, token, instance_id)
    status, body, ws = _upgrade(api.base_url, CONTROL)
    assert status == 101 and ws, f"control upgrade: {status} {body!r}"
    ws.send_text(_hello(ticket, instance_id, primary=primary, roles=list(roles)))
    welcome = ws.receive_json()
    assert welcome.get("type") == "welcome", welcome
    return ws, instance_id


def _request(ws: Socket, frame: dict[str, Any]) -> dict[str, Any]:
    request_id = str(uuid.uuid4())
    ws.send_text({**frame, "id": request_id})
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        answer = ws.receive_json()
        if answer.get("id") == request_id:
            return answer
    raise AssertionError(f"no answer to {frame.get('type')}")


def _advertise(ws: Socket, owner: dict[str, Any], *, seq: int) -> None:
    advert = {
        "format": "atermius-remote-advert-v1",
        "account_id": owner["account_id"],
        "device_id": owner["device_id"],
        "seq": seq,
        "issued_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "remote_access": True,
        "locked": False,
        "session_sync": False,
        "pin_required": False,
        "pin_locked": False,
        "features": ["egress"],
        "device_name": "pytest target",
        "platform": "linux",
        "app_version": "1.0.0",
    }
    signature = b64url(owner["signing_key"].sign(ADVERT_DOMAIN + jcs(advert)))
    answer = _request(ws, {"type": "advertise", "advert": advert, "signature": signature})
    assert answer.get("type") == "ack", answer


def _create_link(
    api: ApiClient,
    token: str,
    target_device_id: str,
    *,
    request_id: str | None = None,
):
    response = api.request(
        "POST",
        "/api/v1/remote/links",
        token=token,
        json_body={
            "target_device_id": target_device_id,
            "request_id": request_id or str(uuid.uuid4()),
        },
    )
    if response.status in (200, 201):
        body = response.json()
        SEEN_TICKETS.add(body["ticket"])
        SEEN_LINK_IDS.add(body["link_id"])
    return response


def _link_socket(api: ApiClient, ticket: str) -> Socket:
    status, body, ws = _upgrade(api.base_url, LINK)
    assert status == 101 and ws, f"link upgrade: {status} {body!r}"
    ws.send_text({"type": "link", "v": 1, "ticket": ticket})
    return ws


def _wait_offer(ws: Socket, link_id: str) -> dict[str, Any]:
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        frame = ws.receive_json()
        if frame.get("type") == "link.offer" and frame.get("link_id") == link_id:
            SEEN_TICKETS.add(frame["ticket"])
            return frame
    raise AssertionError("the target never received the link offer")


def _login(api: ApiClient, username: str, verifier: str, device_id: str) -> str:
    response = api.request(
        "POST",
        "/api/v1/auth/login",
        json_body={"username": username, "login_verifier": verifier, "device_id": device_id},
    )
    assert response.status == 200, f"login: {response.status} {response.json()}"
    return response.json()["access_token"]


# --------------------------------------------------------------------------
# Parties


@pytest.fixture(scope="module")
def parties(api: ApiClient, account: dict[str, Any], tmp_path_factory: pytest.TempPathFactory):
    """The owner device A (target), its sibling B (requester) and account X."""
    if not api.started_by_suite:
        pytest.skip("remote access gates need the suite-started disposable server")
    capabilities = api.request("GET", "/api/v1/instance").json().get("capabilities") or []
    assert "remote_access" in capabilities, capabilities
    assert "remote_access_server_desktop" in capabilities, capabilities
    keys = tmp_path_factory.mktemp("remote-access-keys")

    # B: a sibling of A, enrolled with A's approval (as in IT-06).
    sibling_key = SigningKey(keys, "sibling")
    sibling_id = str(uuid.uuid4())
    sibling_encryption = b64url(os.urandom(32))
    fields = {
        "device_id": sibling_id,
        "encryption_public_key": sibling_encryption,
        "signing_public_key": b64url(sibling_key.public_key),
    }
    new_device = {
        **fields,
        "name": "pytest-remote-sibling",
        "signature": b64url(sibling_key.sign(jcs({"account_id": account["account_id"], **fields}))),
    }
    signed_key = {
        "vault_id": account["vault_id"],
        "recipient_device_id": sibling_id,
        "key_epoch": 1,
        "membership_version": 1,
        "envelope": {"version": 1, "suite": "crypto_box_seal", "ciphertext": b64url(os.urandom(48))},
    }
    enrollment = {
        "device": new_device,
        "approver_device_id": account["device_id"],
        "certificate_signature": b64url(
            account["signing_key"].sign(
                jcs(
                    {
                        "account_id": account["account_id"],
                        "approver_device_id": account["device_id"],
                        "device": new_device,
                    }
                )
            )
        ),
        "vault_key_envelopes": [
            {**signed_key, "signature": b64url(account["signing_key"].sign(jcs(signed_key)))}
        ],
    }
    enrolled = api.request("POST", "/api/v1/devices", token=account["access_token"], json_body=enrollment)
    assert enrolled.status in (200, 201), enrolled.json()
    sibling_token = _login(api, account["username"], account["login_verifier"], sibling_id)

    # X: a different account.
    username = f"remote-other-{uuid.uuid4().hex[:10]}@example.test"
    invitation = _issue_account_invitation(api, username)
    other_key = SigningKey(keys, "other")
    other_device = str(uuid.uuid4())
    registration = _new_account_registration(
        str(uuid.uuid4()), username, other_device, b64url(os.urandom(32)), other_key
    )
    registered = api.request(
        "POST",
        "/api/v1/auth/register",
        json_body={**registration, "instance_invitation_token": invitation},
    )
    assert registered.status in (200, 201), registered.json()

    return {
        "a": account,
        "b": {
            "device_id": sibling_id,
            "token": sibling_token,
            "username": account["username"],
            "verifier": account["login_verifier"],
        },
        "x": {"device_id": other_device, "token": registered.json()["access_token"]},
        "secrets": {"login verifier": account["login_verifier"], "X verifier": registration["login_verifier"]},
    }


@pytest.fixture(scope="module")
def target(api: ApiClient, parties: dict[str, Any]):
    """A online as the accepting primary target."""
    ws, instance_id = _connect_control(
        api, parties["a"]["access_token"], primary=True, roles=("target",)
    )
    _advertise(ws, parties["a"], seq=1)
    yield {"ws": ws, "instance_id": instance_id}
    ws.close()


# --------------------------------------------------------------------------
# Tests


def test_routes_need_a_session(api: ApiClient, parties: dict[str, Any]) -> None:
    for method, path in [
        ("GET", "/api/v1/remote/devices"),
        ("POST", "/api/v1/remote/control-tickets"),
        ("POST", "/api/v1/remote/links"),
        ("GET", "/api/v1/remote/links"),
        ("POST", "/api/v1/remote/desktop-tickets"),
    ]:
        response = api.request(method, path, json_body={} if method == "POST" else None)
        assert response.status == 401, f"{method} {path}: {response.status}"


def test_g5_origin_is_checked_before_the_upgrade(api: ApiClient, parties: dict[str, Any]) -> None:
    for path in (CONTROL, LINK, DESKTOP):
        for origins in (
            ("https://attacker.example",),
            (api.base_url + ".attacker.example",),
            ("null",),
            (api.base_url, api.base_url),
        ):
            status, body, ws = _upgrade(api.base_url, path, origins=origins)
            assert ws is None and status == 403, f"{path} {origins}: {status}"
            assert _body_code(body) == "ORIGIN_DENIED", body
        for origins in ((), (api.base_url,)):
            status, body, ws = _upgrade(api.base_url, path, origins=origins)
            assert status == 101 and ws, f"{path} {origins}: {status} {body!r}"
            ws.close()


def test_g8_control_tickets_are_bound_and_one_use(api: ApiClient, parties: dict[str, Any]) -> None:
    token = parties["b"]["token"]
    instance_id = _iid()
    ticket = _control_ticket(api, token, instance_id)

    # A hello that fails validation does not spend the ticket.
    status, _, ws = _upgrade(api.base_url, CONTROL)
    assert status == 101 and ws
    ws.send_text({**_hello(ticket, instance_id, primary=False, roles=["requester"]), "roles": ["admin"]})
    assert ws.close_code() == 4400
    ws.close()

    status, _, ws = _upgrade(api.base_url, CONTROL)
    assert status == 101 and ws
    ws.send_text(_hello(ticket, instance_id, primary=False, roles=["requester"]))
    assert ws.receive_json().get("type") == "welcome"

    # The same ticket again, and a forged one, are refused with 4401.
    for presented in (ticket, b64url(os.urandom(32))):
        status, _, again = _upgrade(api.base_url, CONTROL)
        assert status == 101 and again
        again.send_text(_hello(presented, _iid() if presented != ticket else instance_id, primary=False, roles=["requester"]))
        assert again.close_code() == 4401
        again.close()
    ws.close()

    # A ticket is bound to its instance id; presenting it for another one
    # spends it.
    other = _control_ticket(api, token, _iid())
    status, _, ws = _upgrade(api.base_url, CONTROL)
    assert status == 101 and ws
    ws.send_text(_hello(other, _iid(), primary=False, roles=["requester"]))
    assert ws.close_code() == 4401
    ws.close()


def test_g1_another_account_cannot_see_link_or_delete(
    api: ApiClient, parties: dict[str, Any], target: dict[str, Any]
) -> None:
    a_id = parties["a"]["device_id"]
    b_token = parties["b"]["token"]
    x_token = parties["x"]["token"]

    # B sees A in its directory; X does not.
    listed = api.request("GET", "/api/v1/remote/devices", token=b_token)
    assert listed.status == 200
    assert a_id in [d.get("device_id") for d in listed.json()["devices"]]
    foreign = api.request("GET", "/api/v1/remote/devices", token=x_token)
    assert foreign.status == 200
    assert a_id not in json.dumps(foreign.json())

    # Linking A from X looks exactly like linking a device that does not exist.
    to_a = _create_link(api, x_token, a_id)
    to_nothing = _create_link(api, x_token, str(uuid.uuid4()))
    assert to_a.status == to_nothing.status == 404
    assert _error_code(to_a) == _error_code(to_nothing) == "REMOTE_DEVICE_NOT_FOUND"
    assert _uniform(to_a) == _uniform(to_nothing)
    desktop = api.request(
        "POST",
        "/api/v1/remote/desktop-tickets",
        token=x_token,
        json_body={
            "target_device_id": a_id,
            "server_grant": b64url(os.urandom(32)),
            "protocol": "rdp",
            "request_id": str(uuid.uuid4()),
        },
    )
    assert desktop.status == 404 and _error_code(desktop) == "REMOTE_DEVICE_NOT_FOUND"

    # B links A for real; X can neither see nor delete that link.
    created = _create_link(api, b_token, a_id)
    assert created.status == 201, created.json()
    link = created.json()
    offer = _wait_offer(target["ws"], link["link_id"])
    assert offer["requester"]["device_id"] == parties["b"]["device_id"]
    assert api.request("GET", "/api/v1/remote/links", token=x_token).json()["links"] == []
    deleted = api.request("DELETE", f"/api/v1/remote/links/{link['link_id']}", token=x_token)
    assert deleted.status == 404
    unknown = api.request("DELETE", f"/api/v1/remote/links/{uuid.uuid4()}", token=x_token)
    assert _uniform(unknown) == _uniform(deleted)

    # The real tickets pair; X's account has nothing to do with it.
    requester = _link_socket(api, link["ticket"])
    target_link = _link_socket(api, offer["ticket"])
    frames = [requester.receive_json(), target_link.receive_json()]
    while any(f.get("type") == "waiting" for f in frames):
        frames = [
            f if f.get("type") != "waiting" else ws.receive_json()
            for f, ws in zip(frames, (requester, target_link))
        ]
    assert [f["type"] for f in frames] == ["linked", "linked"]
    assert frames[0]["role"] == "requester" and frames[1]["role"] == "target"
    assert frames[0]["link_id"] == link["link_id"]

    # G8: a used link ticket, and a forged one, get 4401.
    for presented in (link["ticket"], offer["ticket"], b64url(os.urandom(32))):
        again = _link_socket(api, presented)
        assert again.close_code() == 4401
        again.close()

    # B deletes its own link: both sides close with 4410.
    removed = api.request("DELETE", f"/api/v1/remote/links/{link['link_id']}", token=b_token)
    assert removed.status == 204
    assert requester.close_code() == 4410
    assert target_link.close_code() == 4410
    requester.close()
    target_link.close()


def test_g8_a_repeated_request_id_replaces_the_requester_ticket(
    api: ApiClient, parties: dict[str, Any], target: dict[str, Any]
) -> None:
    a_id = parties["a"]["device_id"]
    request_id = str(uuid.uuid4())
    first = _create_link(api, parties["b"]["token"], a_id, request_id=request_id)
    assert first.status == 201
    second = _create_link(api, parties["b"]["token"], a_id, request_id=request_id)
    assert second.status == 201
    assert second.json()["link_id"] == first.json()["link_id"]
    assert second.json()["ticket"] != first.json()["ticket"]
    stale = _link_socket(api, first.json()["ticket"])
    assert stale.close_code() == 4401
    stale.close()
    api.request("DELETE", f"/api/v1/remote/links/{first.json()['link_id']}", token=parties["b"]["token"])


def test_g14_pairing_times_out_when_the_target_never_connects(
    api: ApiClient, parties: dict[str, Any], target: dict[str, Any]
) -> None:
    created = _create_link(api, parties["b"]["token"], parties["a"]["device_id"])
    assert created.status == 201
    _wait_offer(target["ws"], created.json()["link_id"])
    requester = _link_socket(api, created.json()["ticket"])
    started = time.monotonic()
    frame = requester.receive_json(timeout=30)
    assert frame.get("type") == "waiting"
    code = requester.close_code(timeout=30)
    elapsed = time.monotonic() - started
    assert code in (4404, 4408), code
    assert 15 <= elapsed <= 28, elapsed
    requester.close()


def test_g14_preauth_admission_first_frame_and_rates(
    api: ApiClient, parties: dict[str, Any]
) -> None:
    # At most 8 sockets per client network wait for their first frame.
    waiting: list[Socket] = []
    try:
        for _ in range(8):
            status, body, ws = _upgrade(api.base_url, CONTROL)
            assert status == 101 and ws, (status, body)
            waiting.append(ws)
        status, body, ws = _upgrade(api.base_url, CONTROL)
        assert ws is None and status == 503 and _body_code(body) == "REMOTE_BUSY", (status, body)
    finally:
        for ws in waiting:
            ws.close()
    deadline = time.monotonic() + 5
    while True:
        status, _, ws = _upgrade(api.base_url, CONTROL)
        if status == 101 and ws:
            ws.close()
            break
        assert time.monotonic() < deadline, "permits were not released"
        time.sleep(0.2)

    # The first frame is limited to 4 KiB.
    status, _, ws = _upgrade(api.base_url, CONTROL)
    assert status == 101 and ws
    ws.send_text("x" * 5000)
    assert ws.close_code() == 1009
    ws.close()
    # The link socket's first frame to 1 KiB.
    status, _, ws = _upgrade(api.base_url, LINK)
    assert status == 101 and ws
    ws.send_text("x" * 2000)
    assert ws.close_code() in (1009, 4400)
    ws.close()

    # Ticket issuance: 12 per session per minute (a fresh session for B).
    token = _login(api, parties["b"]["username"], parties["b"]["verifier"], parties["b"]["device_id"])
    statuses = []
    for _ in range(13):
        response = api.request(
            "POST", "/api/v1/remote/control-tickets", token=token, json_body={"instance_id": _iid()}
        )
        statuses.append(response.status)
        if response.status in (200, 201):
            SEEN_TICKETS.add(response.json()["ticket"])
    assert statuses[:12] == [statuses[0]] * 12 and statuses[0] in (200, 201), statuses
    assert statuses[12] == 429, statuses
    assert _error_code(response) == "REMOTE_RATE_LIMITED"
    assert response.headers.get("retry-after"), response.headers


def test_g14_per_device_control_cap(api: ApiClient, parties: dict[str, Any]) -> None:
    open_sockets: list[Socket] = []
    tokens = [
        _login(api, parties["b"]["username"], parties["b"]["verifier"], parties["b"]["device_id"])
        for _ in range(2)
    ]
    try:
        for index in range(8):
            ws, _ = _connect_control(api, tokens[index % 2])
            open_sockets.append(ws)
        instance_id = _iid()
        ticket = _control_ticket(api, tokens[0], instance_id)
        status, _, ws = _upgrade(api.base_url, CONTROL)
        assert status == 101 and ws
        open_sockets.append(ws)
        ws.send_text(_hello(ticket, instance_id, primary=False, roles=["requester"]))
        assert ws.close_code() == 4429
    finally:
        for ws in open_sockets:
            ws.close()


def test_g9_no_ticket_or_verifier_in_the_log_or_database(
    api: ApiClient, parties: dict[str, Any]
) -> None:
    assert api.temp_root is not None
    log = Path(api.temp_root) / "server.log"
    time.sleep(1)
    text = log.read_bytes()
    assert len(text) > 0, "empty server log"
    assert b"TRACE" in text, "the scan needs a trace-level log"
    assert SEEN_LINK_IDS and any(link_id.encode() in text for link_id in SEEN_LINK_IDS), (
        "the log names no link id, so the scan would prove nothing"
    )
    assert len(SEEN_TICKETS) >= 20
    database = _database_path(api)
    files = [log] + [Path(f"{database}{suffix}") for suffix in ("", "-wal", "-shm", "-journal")]
    sentinels = {f"ticket {index}": ticket for index, ticket in enumerate(sorted(SEEN_TICKETS))}
    sentinels.update(parties["secrets"])
    leaks = []
    scanned = []
    for path in files:
        if not path.exists():
            continue
        data = path.read_bytes()
        scanned.append(path.name)
        for label, secret in sentinels.items():
            for encoded in (secret.encode("utf-8"), secret.encode("utf-16-le")):
                if encoded in data:
                    leaks.append(f"{path.name}: {label}")
    assert "server.log" in scanned and database.name in scanned, scanned
    assert leaks == []
