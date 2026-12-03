"""Shared device-code lifecycle checks and SQLite HTTP acceptance."""

from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
import time
import uuid

PREFIX = "/api/v1/auth/cli-device"


def exercise_login(requester, approver, account_id, username, gui_token, other_token=None):
    start = requester.request("POST", PREFIX + "/start", json_body={"device_name": "Build terminal"})
    assert start.status == 200
    grant = start.json()
    assert grant["verification_uri"].endswith("/settings/device-login")
    assert start.headers["Cache-Control"] == "no-store"
    user_code = {"user_code": grant["user_code"].replace("-", "").lower()}
    device_code = {"device_code": grant["device_code"]}

    too_soon = requester.request("POST", PREFIX + "/poll", json_body=device_code)
    assert too_soon.status == 429 and int(too_soon.headers["Retry-After"]) > 0
    assert approver.request("POST", PREFIX + "/inspect", json_body=user_code).status == 401
    inspect = approver.request("POST", PREFIX + "/inspect", token=gui_token, json_body=user_code)
    assert inspect.status == 200
    review = inspect.json()
    assert review["device_name"] == "Build terminal"
    assert "device_code" not in review
    assert approver.request("GET", PREFIX + "/session", token=gui_token).status == 401
    assert approver.request(
        "POST", PREFIX + "/approve", token=gui_token,
        json_body={**user_code, "login_id": str(uuid.uuid4())},
    ).status == 404

    time.sleep(grant["interval"])
    assert requester.request("POST", PREFIX + "/poll", json_body=device_code).status == 202
    approval = {**user_code, "login_id": review["login_id"]}
    assert approver.request("POST", PREFIX + "/approve", json_body=approval).status == 401
    assert approver.request("POST", PREFIX + "/approve", token=gui_token, json_body=approval).status == 204
    assert approver.request("POST", PREFIX + "/approve", token=gui_token, json_body=approval).status == 404

    time.sleep(grant["interval"])
    barrier = Barrier(2)

    def poll(client):
        barrier.wait(timeout=5)
        return client.request("POST", PREFIX + "/poll", json_body=device_code)

    with ThreadPoolExecutor(max_workers=2) as executor:
        responses = list(executor.map(poll, (requester, approver)))
    statuses = [item.status for item in responses]
    assert statuses.count(200) == 1 and set(statuses) <= {200, 404, 429}
    session_token = next(item.json()["access_token"] for item in responses if item.status == 200)
    assert requester.request("POST", PREFIX + "/poll", json_body=device_code).status == 404
    profile = requester.request("GET", PREFIX + "/session", token=session_token)
    assert profile.status == 200
    assert profile.json()["account_id"] == account_id
    assert profile.json()["username"] == username
    assert requester.request("GET", "/api/v1/me", token=session_token).status == 401
    assert requester.request("GET", PREFIX + "/sessions", token=session_token).status == 401

    sessions = approver.request("GET", PREFIX + "/sessions", token=gui_token)
    assert sessions.status == 200
    assert [item["login_id"] for item in sessions.json()["sessions"]] == [review["login_id"]]
    revocation = PREFIX + "/sessions/" + review["login_id"]
    if other_token:
        assert approver.request("DELETE", revocation, token=other_token).status == 404
        assert requester.request("GET", PREFIX + "/session", token=session_token).status == 200
    assert approver.request("DELETE", revocation, token=gui_token).status == 204
    assert requester.request("GET", PREFIX + "/session", token=session_token).status == 401
    assert requester.request("DELETE", PREFIX + "/session", token=session_token).status == 204


def test_cli_device_login_sqlite(api, account):
    exercise_login(api, api, account["account_id"], account["username"], account["access_token"])
