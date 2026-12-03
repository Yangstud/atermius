"""Black-box instance security policy and network block lifecycle."""

from __future__ import annotations

import sqlite3
import time
import uuid

import pytest

from conftest import b64url
from test_account_deletion import _db_path, _register_account


POLICY = "/api/v1/admin/security-policy"
BANS = POLICY + "/bans"
UNBLOCK = BANS + "/unblock"
DEVICE = "/api/v1/auth/cli-device"
ME = "/api/v1/me"
TRUSTED_PROXIES = "127.0.0.1/32,192.0.2.1/32"
FIELDS = (
    "cli_device_login_enabled",
    "device_code_ttl_seconds",
    "network_protection_enabled",
    "failure_threshold",
    "ban_duration_seconds",
)


def require_error(response, status, code):
    assert response.status == status
    assert response.json()["error"]["code"] == code


def policy_body(policy, **changes):
    return {
        **{field: policy[field] for field in FIELDS},
        "expected_revision": policy["revision"],
        **changes,
    }


def update_policy(request, token, **changes):
    response = request("GET", POLICY, token=token)
    assert response.status == 200
    result = request("PUT", POLICY, token=token, json_body=policy_body(response.json(), **changes))
    assert result.status == 200
    return result.json()


def wrong_password(username, device_id):
    return {
        "username": username,
        "device_id": device_id,
        "login_verifier": b64url(bytes(32)),
    }


def require_block(response):
    require_error(response, 429, "NETWORK_BLOCKED")
    assert 1 <= int(response.headers["Retry-After"]) <= 60


def test_device_code_policy_controls_new_and_outstanding_requests(api, account, tmp_path):
    if not api.started_by_suite:
        pytest.skip("security policy acceptance changes a disposable server")
    token = account["access_token"]
    member = _register_account(
        api, f"security-{uuid.uuid4().hex}@example.test", tmp_path, "security-member"
    )
    member_token = member["access_token"]
    require_error(api.request("GET", POLICY), 401, "AUTH_REQUIRED")
    require_error(api.request("GET", POLICY, token=member_token), 403, "INSTANCE_ADMIN_REQUIRED")
    require_error(api.request("GET", BANS, token=member_token), 403, "INSTANCE_ADMIN_REQUIRED")
    require_error(
        api.request("POST", UNBLOCK, token=member_token, json_body={"network": "198.51.100.0/24"}),
        403, "INSTANCE_ADMIN_REQUIRED",
    )
    require_error(
        api.request("POST", UNBLOCK, token=token, json_body={"network": "198.51.100.9/24"}),
        400, "INVALID_SECURITY_NETWORK",
    )

    initial = api.request("GET", POLICY, token=token)
    assert initial.status == 200
    assert initial.json() == {
        "cli_device_login_enabled": True,
        "device_code_ttl_seconds": 600,
        "network_protection_enabled": True,
        "failure_threshold": 30,
        "ban_duration_seconds": 900,
        "revision": 0,
        "failure_window_seconds": 900,
    }
    initial_body = policy_body(initial.json(), device_code_ttl_seconds=30)
    require_error(
        api.request("PUT", POLICY, token=member_token, json_body=initial_body),
        403, "INSTANCE_ADMIN_REQUIRED",
    )
    bad_policy = {
        "device_code_ttl_seconds": 29,
        "failure_threshold": 0,
        "ban_duration_seconds": 86401,
    }
    for field, value in bad_policy.items():
        response = api.request(
            "PUT", POLICY, token=token, json_body={**initial_body, field: value}
        )
        assert response.status == 400

    edited = api.request("PUT", POLICY, token=token, json_body=initial_body)
    assert edited.status == 200
    assert edited.json()["device_code_ttl_seconds"] == 30
    require_error(
        api.request("PUT", POLICY, token=token, json_body=initial_body),
        409, "SECURITY_POLICY_CONFLICT",
    )

    def begin():
        response = api.request("POST", DEVICE + "/start", json_body={"device_name": "Removal test"})
        assert response.status == 200
        assert response.json()["expires_in"] == 30
        return response.json()

    def approve(grant):
        code = {"user_code": grant["user_code"]}
        review = api.request("POST", DEVICE + "/inspect", token=token, json_body=code)
        assert review.status == 200
        approval = {"login_id": review.json()["login_id"], **code}
        assert api.request(
            "POST", DEVICE + "/approve", token=token, json_body=approval
        ).status == 204
        return approval

    grant = begin()
    approve(grant)
    time.sleep(grant["interval"])
    session = api.request(
        "POST", DEVICE + "/poll", json_body={"device_code": grant["device_code"]}
    )
    assert session.status == 200
    cli_token = session.json()["access_token"]
    pending = begin()
    pending_code = {"user_code": pending["user_code"]}
    pending_credential = {"device_code": pending["device_code"]}
    pending_approval = approve(pending)
    update_policy(api.request, token, cli_device_login_enabled=False)

    for operation, body in {
        "start": {"device_name": "Disabled test"},
        "inspect": pending_code,
        "approve": pending_approval,
        "poll": pending_credential,
    }.items():
        require_error(
            api.request("POST", DEVICE + "/" + operation, token=token, json_body=body),
            403, "CLI_DEVICE_LOGIN_DISABLED",
        )
    sessions = api.request("GET", DEVICE + "/sessions", token=token)
    assert sessions.status == 200
    assert sessions.json()["device_code_login_enabled"] is False
    assert len(sessions.json()["sessions"]) == 1
    assert api.request("GET", DEVICE + "/session", token=cli_token).status == 200
    assert api.request("DELETE", DEVICE + "/session", token=cli_token).status == 204

    update_policy(api.request, token, cli_device_login_enabled=True, device_code_ttl_seconds=600)
    require_error(
        api.request("POST", DEVICE + "/poll", json_body=pending_credential),
        404, "DEVICE_CODE_UNAVAILABLE",
    )
    resumed = api.request("POST", DEVICE + "/start", json_body={"device_name": "Resumed test"})
    assert resumed.status == 200
    assert resumed.json()["expires_in"] == 600


def exercise_trusted_network_blocks(first_request, second_request, token, bad_login):
    """Use addresses reserved for documentation to emulate trusted proxy hops."""
    for leftmost, first_ip, second_ip, same_network, other_network, network in (
        ("203.0.113.1", "198.51.100.2", "::ffff:198.51.100.3",
         "198.51.100.200", "198.51.101.3", "198.51.100.0/24"),
        ("203.0.113.2", "2001:db8:1234:10::1", "2001:db8:1234:20::2",
         "2001:db8:1234:30::3", "2001:db8:1235::1", "2001:db8:1234::/48"),
    ):
        def headers(ip):
            return {"X-Forwarded-For": f"{leftmost}, {ip}, 192.0.2.1"}

        require_error(first_request(
            "POST", "/api/v1/auth/login", json_body=bad_login, extra_headers=headers(first_ip),
        ), 401, "AUTH_REQUIRED")
        assert second_request("GET", ME, token=token, extra_headers=headers(second_ip)).status == 200
        require_error(second_request(
            "POST", DEVICE + "/inspect", token=token,
            json_body={"user_code": "0000-0000"}, extra_headers=headers(second_ip),
        ), 404, "DEVICE_CODE_UNAVAILABLE")
        require_block(first_request(
            "GET", ME, token=token, extra_headers=headers(same_network),
        ))
        assert second_request(
            "GET", ME, token=token, extra_headers=headers(other_network),
        ).status == 200
        bans = second_request("GET", BANS, token=token, extra_headers=headers(same_network))
        assert bans.status == 200
        assert bans.json()["truncated"] is False
        active = {item["network"]: item for item in bans.json()["bans"]}
        assert set(active) == {network}
        assert active[network]["failures"] == 2
        assert 1 <= active[network]["blocked_until"] - int(time.time()) <= 60
        unblock = first_request(
            "POST", UNBLOCK, token=token, json_body={"network": network},
            extra_headers=headers(same_network),
        )
        assert unblock.status == 204
        assert second_request("GET", ME, token=token, extra_headers=headers(same_network)).status == 200


def test_network_protection_uses_the_socket_and_trusted_proxy_subnets(api, account):
    database = _db_path(api)
    # Start with no trusted proxies even if the developer environment opted in.
    api.stop_managed_server()
    api.server_env.pop("ATERMIUS_DEVICE_TRUSTED_PROXIES", None)
    api.start_managed_server()
    token = account["access_token"]
    # Exercise the threshold from an empty counter for the socket network.
    assert api.request(
        "POST", UNBLOCK, token=token, json_body={"network": "127.0.0.0/24"},
    ).status == 204
    update_policy(api.request, token, failure_threshold=2, ban_duration_seconds=60)
    bad_login = wrong_password(account["username"], account["device_id"])
    for forged in ("198.51.100.2", "2001:db8:1234::1"):
        require_error(api.request(
            "POST", "/api/v1/auth/login", json_body=bad_login,
            extra_headers={"X-Forwarded-For": forged},
        ), 401, "AUTH_REQUIRED")

    require_block(api.request("GET", ME, token=token))
    require_block(api.request("GET", "/relay/v1/connect"))
    require_block(api.request("GET", "/cloud-ssh/v1/connect"))
    assert api.request("GET", "/health/live").status == 200
    require_error(api.request("GET", BANS), 401, "AUTH_REQUIRED")
    bans = api.request("GET", BANS, token=token)
    assert bans.status == 200
    assert [entry["network"] for entry in bans.json()["bans"]] == ["127.0.0.0/24"]

    update_policy(api.request, token, network_protection_enabled=False)
    assert api.request("GET", ME, token=token).status == 200
    update_policy(api.request, token, network_protection_enabled=True)
    require_block(api.request("GET", ME, token=token))

    with sqlite3.connect(database) as connection:
        connection.execute(
            "UPDATE auth_network_failures SET blocked_until=?, window_expires_at=? WHERE network=?",
            (int(time.time()) - 1, int(time.time()) - 1, "127.0.0.0/24"),
        )
    assert api.request("GET", ME, token=token).status == 200
    assert api.request("GET", BANS, token=token).json()["bans"] == []
    require_error(
        api.request("POST", "/api/v1/auth/login", json_body=bad_login),
        401, "AUTH_REQUIRED",
    )
    assert api.request("GET", ME, token=token).status == 200

    api.stop_managed_server()
    api.server_env["ATERMIUS_DEVICE_TRUSTED_PROXIES"] = TRUSTED_PROXIES
    api.start_managed_server()
    exercise_trusted_network_blocks(api.request, api.request, token, bad_login)
