# Remote Access Protocol v1

This document is the wire contract for remote access between devices of one account. It covers the control plane, the state plane, the data plane, the device PIN handshake and the server desktop bridge. Behaviour, rationale and limits are in [`docs/REMOTE-ACCESS-DESIGN.md`](../docs/REMOTE-ACCESS-DESIGN.md).

## 1. Versioning and conventions

**Versioning**
- The server advertises the feature through capability strings on `GET /api/v1/instance` (§2).
- An incompatible change would need a new capability (`remote_access_v2`) and new paths (`/remote/v2/...`). This protocol has no silent downgrade.
- Version markers:
  - `"v": 1` in the control `hello` and the link `link` frames;
  - the link frame version byte is `1`;
  - the handshake suite is `"RA1-X25519-SHA256-XCHACHA20POLY1305"`;
  - the PIN method is `"SRP6A-2048-SHA256-ARGON2ID13"`;
  - the advert format is `"atermius-remote-advert-v1"`.
- Peers reject frames with an unknown version or suite (§11, `UNSUPPORTED_SUITE`).

**Conventions**
- **JSON.** UTF-8, objects only. Every endpoint and every JSON frame **rejects unknown fields**, except where a schema says "open".
- **Signing.** Signatures are always computed over RFC 8785 (JCS) canonical JSON.
- **Credentials.** Secrets, tickets and access tokens are never put in URLs, query strings or logs.
- **HTTP errors.** HTTP errors use the server's existing envelope:
  `{"error":{"code":"<CODE>","message":"<text>"}}`, plus `Retry-After` where noted.

**Type aliases used below**

| Alias | Format |
|---|---|
| `uuid` | lowercase canonical UUID string, 36 characters |
| `iid` | 16 random bytes, base64url without padding (22 characters) |
| `t43` | 32 random bytes, base64url without padding (43 characters) |
| `b64u(n)` | exactly *n* bytes, base64url without padding |
| `ts` | RFC 3339 UTC with seconds and `Z`, for example `2026-12-04T10:00:00Z` |
| `platform` | `"windows"`, `"macos"`, `"linux"`, `"android"`, `"ios"`, `"web"` or `"unknown"` |

## 2. Capability discovery

`GET /api/v1/instance` lists these values in `capabilities`.

| Capability | Meaning |
|---|---|
| `remote_access` | Everything in this document except §15. Never present on the PostgreSQL runtime. |
| `remote_access_server_desktop` | `POST /api/v1/remote/desktop-tickets` and `/remote/v1/desktop` (§15) are available. |
| `remote_access_sync_hints` | The control socket accepts `sync.watch` (§6.3, Phase B). |
| `server_desktop` | The existing `/desktop/v1/connect` gateway is available (relay plus guacd). Used for the "Server" source for RDP and VNC. |

Unless noted otherwise, an endpoint in this document returns `503 REMOTE_ACCESS_DISABLED` when `remote_access` is absent. On the PostgreSQL runtime every endpoint returns `503 PG_SYNC_SCOPE_LIMITED`.

## 3. Authentication model

**HTTP.** Every HTTP endpoint requires `Authorization: Bearer <access token>` from an active session of an active device and account. The caller's `user_id`, `device_id` and `session_id` come from the token, never from a request body.

**WebSockets.** Each WebSocket authenticates with a one-use ticket (§5) in its **first frame**. The socket is then bound to the login session (`session_id`), not to the access token, so access-token refresh does not close it.

**Session revalidation.** The server revalidates every bound session every 2 s. A session that is revoked or has an expired refresh token, or whose user or device is inactive, closes its sockets with `4401`.

**Origin.** These rules apply to `/remote/v1/control`, `/remote/v1/link` and `/remote/v1/desktop`:
- With exactly one `Origin` header equal to `ATERMIUS_PUBLIC_ORIGIN`, the connection is accepted.
- With no `Origin` header (native clients), the connection is accepted.
- Any other `Origin` (a different value, or several headers) gets `403 ORIGIN_DENIED` before the upgrade.

## 4. HTTP endpoints

### 4.1 `GET /api/v1/remote/devices`

Lists the caller's account devices that are active and have stored an advert. The caller's own device is included if it has an advert, marked `self: true`.

`200`:
```json
{
  "server_time": "2026-12-04T10:00:00Z",
  "devices": [
    {
      "device_id": "uuid",
      "self": false,
      "name": "Office PC",
      "platform": "windows",
      "online": true,
      "accepting": true,
      "last_online_at": "ts | null",
      "instances": [ { "instance_id": "iid", "primary": true, "connected_at": "ts" } ],
      "advert": { "...": "§7 advert object" },
      "advert_signature": "b64u(64)",
      "sessions": [ { "...": "§8 session entry", "instance_id": "iid" } ]
    }
  ]
}
```

| Field | Value |
|---|---|
| `name` | `advert.device_name`, else `device_activity.device_name`, else `devices.name` (1–120 characters) |
| `accepting` | The server's routing view. True when the device is online and the primary instance has sent an advert with `remote_access: true` on its current connection. |
| `sessions` | Present only when `advert.session_sync` is true and the device is online. Otherwise `[]`. |

### 4.2 `POST /api/v1/remote/control-tickets`

Request:
```json
{ "instance_id": "iid" }
```

`201`:
```json
{ "ticket": "t43", "expires_at": "ts", "connect_path": "/remote/v1/control" }
```

| Status | Code | When |
|---|---|---|
| 400 | `REMOTE_INVALID_REQUEST` | Malformed request |
| 429 | `REMOTE_RATE_LIMITED` | More than 30 per user per minute, or more than 12 per session per minute (`Retry-After` set) |
| 503 | `REMOTE_BUSY` | More than 4096 tickets outstanding |

### 4.3 `POST /api/v1/remote/links`

Request:
```json
{
  "target_device_id": "uuid",
  "target_instance_id": "iid | null",
  "requester_instance_id": "iid | null",
  "request_id": "uuid"
}
```
- `target_instance_id: null` selects the target's primary instance. Use it for `egress.tcp`, `spawn.console` and `list.serial_ports`.
- Attach channels must name the instance from the session entry.
- `request_id` is idempotent for 60 s per user. A repeat returns the same `201` body while that link is still pending.

`201`:
```json
{
  "link_id": "uuid",
  "ticket": "t43",
  "expires_at": "ts",
  "connect_path": "/remote/v1/link",
  "terminator": "device",
  "target": { "device_id": "uuid", "instance_id": "iid" }
}
```
The server then sends `link.offer` (§6.4) to the target instance.

| Status | Code | When |
|---|---|---|
| 404 | `REMOTE_DEVICE_NOT_FOUND` | The target is not an active device of this account (uniform for any foreign id) |
| 409 | `REMOTE_LOOP` | Target equals caller |
| 409 | `REMOTE_TARGET_OFFLINE` | No connected instance, or the offer could not be queued |
| 409 | `REMOTE_ACCESS_OFF` | The target is not accepting |
| 409 | `REMOTE_INSTANCE_GONE` | The named instance is not connected |
| 429 | `REMOTE_RATE_LIMITED` | More than 30 per user per minute or 10 per pair per minute (`Retry-After` set) |
| 429 | `REMOTE_LIMIT_REACHED` | Per-user active links, 4 per pair, or 32 pending per user |
| 503 | `REMOTE_BUSY` | 256 global links |

### 4.4 `GET /api/v1/remote/links`

Lists links in which the caller's device takes part.

`200`:
```json
{
  "links": [
    {
      "link_id": "uuid",
      "role": "requester",
      "peer_device_id": "uuid",
      "terminator": "device",
      "state": "pending",
      "opened_at": "ts",
      "channels_open": 0,
      "bytes_to_target": 0,
      "bytes_to_requester": 0
    }
  ]
}
```
- `role` is `"requester"` or `"target"`.
- `terminator` is `"device"` or `"server"`.
- `state` is `"pending"` or `"open"`.

### 4.5 `DELETE /api/v1/remote/links/{link_id}`

Closes the link with `4410` on both sockets.

| Status | When |
|---|---|
| 204 | The link was closed |
| 404 `REMOTE_LINK_NOT_FOUND` | The caller is not a participant, or the link does not exist |

### 4.6 `POST /api/v1/remote/desktop-tickets`

Requires the `remote_access_server_desktop` capability.

Request:
```json
{
  "target_device_id": "uuid",
  "target_instance_id": "iid | null",
  "server_grant": "t43",
  "protocol": "rdp",
  "request_id": "uuid"
}
```
`protocol` is `"rdp"` or `"vnc"`.

`201`:
```json
{ "ticket": "t43", "expires_at": "ts", "connect_path": "/remote/v1/desktop" }
```

The server does not validate `server_grant`. It forwards the token to the target, and the target alone decides whether it is valid (§10.6).

Errors are the same as §4.3, plus:

| Status | Code | When |
|---|---|---|
| 409 | `REMOTE_FEATURE_UNAVAILABLE` | The advert lacks `server_desktop` |
| 429 | `REMOTE_RATE_LIMITED` | More than 10 per user per minute |
| 503 | `REMOTE_BUSY` | 32 bridges globally, or 4 per user |

## 5. Tickets and tokens

**Server tickets**
- A ticket is 32 bytes from the OS CSPRNG, encoded as `t43`.
- The server keeps only `SHA-256(ticket)`, in memory, with this record:
  `{purpose, user_id, device_id, session_id, link_id?, role?, expires_at}`.
- Purposes: `control`, `link_requester`, `link_target`, `desktop`.
- Lifetime is 30 s, capped by the session's refresh expiry. Each ticket is consumed exactly once; a consumed or expired ticket gets `4401`.
- The raw `link_target` ticket appears only inside the `link.offer` frame on the target's authenticated control socket.

**Server grant tokens**
- Issued by the target device. Format `t43`.
- The target stores the token's SHA-256 together with `{grant_id, requester_device_id, protocol, host, port, expires_at = now + 60 s}`. At most 8 are outstanding per target.
- Each token is accepted once.

## 6. Control WebSocket `/remote/v1/control`

Every message is a JSON text frame. The maximum message size is 65,536 bytes; anything larger gets `1009`. A binary frame gets `4400`.

### 6.1 First frame (client → server)

The first frame must arrive within 10 s and be at most 4096 bytes.

```json
{
  "type": "hello",
  "v": 1,
  "ticket": "t43",
  "instance_id": "iid",
  "primary": true,
  "roles": ["target", "requester"],
  "client": { "platform": "linux", "version": "1.0.6+7" },
  "device_name": "workstation"
}
```

- `roles` is a non-empty subset of `"target"` and `"requester"`.
- `instance_id` must equal the value the ticket was issued for.
- `device_name` is optional: 1–120 characters, no control characters. It is written to `device_activity` together with `client.platform`.
- If a socket with the same `instance_id` is already open, the older one closes with `4409`.

Server reply:
```json
{
  "type": "welcome",
  "v": 1,
  "connection_id": "uuid",
  "account_id": "uuid",
  "device_id": "uuid",
  "heartbeat_seconds": 40,
  "server_time": "ts",
  "limits": {
    "max_message_bytes": 65536,
    "max_sessions_per_instance": 64,
    "state_min_interval_ms": 250
  }
}
```

**Heartbeat**
- The server sends a WebSocket Ping every 40 s.
- If no Pong and no other frame arrives within 100 s, the server closes with `4408`.
- A client that receives nothing, Pings included, for 100 s reconnects.

### 6.2 Requests and acknowledgements

- Every client → server frame after `hello` carries `"id": "uuid"`.
- The server answers with exactly one of:
  - `{"type":"ack","id":"uuid"}`
  - `{"type":"error","id":"uuid","code":"<CODE>","retry_after":0}`, where `retry_after` is an optional integer number of seconds.
- The inbound rate is limited to 20 frames/s sustained, with a burst of 60. Exceeding it closes the socket with `4429`.

### 6.3 Client → server frames

**`advertise`** is sent only by the primary instance. It is accepted only when the socket has the `target` role.
```json
{ "type": "advertise", "id": "uuid", "advert": { "...": "§7" }, "signature": "b64u(64)" }
```

| Error | When |
|---|---|
| `BAD_ADVERT` | Schema, size over 4 KiB, a field mismatch with the socket, or a bad signature |
| `STALE_ADVERT` | `seq` is not greater than the stored value. The error includes `"current_seq": n`; the client re-signs with `n+1`. |
| `ADVERT_SKEW` | `issued_at` is more than 600 s from server time |
| `NOT_PRIMARY` | The socket is not the primary instance |
| `NOT_TARGET` | The socket lacks the `target` role |

**`state.snapshot`** replaces this instance's whole session list.
```json
{ "type": "state.snapshot", "id": "uuid", "sessions": [ "§8 entry" ] }
```

**`state.update`** applies a delta.
```json
{ "type": "state.update", "id": "uuid", "upsert": [ "§8 entry" ], "remove": [ "uuid" ] }
```

**`state.clear`** removes every session of this instance.
```json
{ "type": "state.clear", "id": "uuid" }
```

State frame rules:
- The device's stored advert must have `session_sync: true`, otherwise the error is `SESSION_SYNC_OFF`. `state.clear` is always allowed.
- The socket must have the `target` role (`NOT_TARGET`).
- A frame is at most 32 KiB, an instance holds at most 64 sessions and a device at most 128 (`STATE_TOO_LARGE`).
- Frames arriving faster than every 250 ms are coalesced by the server, not rejected.

**`subscribe` / `unsubscribe`.** The only topic in v1 is `"devices"`. A user can have at most 16 subscribed sockets (`LIMIT`).
```json
{ "type": "subscribe", "id": "uuid", "topics": ["devices"] }
{ "type": "unsubscribe", "id": "uuid", "topics": ["devices"] }
```

**`link.decline`** is the target refusing an offer. The requester's link socket then closes with `4403`.
```json
{ "type": "link.decline", "id": "uuid", "link_id": "uuid", "code": "REMOTE_ACCESS_OFF" }
```

**`sync.watch` / `sync.unwatch`** (Phase B, capability `remote_access_sync_hints`).
- These carry the same hints as `/api/v1/notifications`: the server answers with `sync_ready` and later `sync_required` frames (§6.4).
- `sync.watch` without the capability returns `SYNC_UNAVAILABLE`.
```json
{ "type": "sync.watch", "id": "uuid" }
{ "type": "sync.unwatch", "id": "uuid" }
```

### 6.4 Server → client frames

**`link.offer`** is sent to the chosen target instance.
```json
{
  "type": "link.offer",
  "link_id": "uuid",
  "ticket": "t43",
  "requester": { "device_id": "uuid", "instance_id": "iid | null", "kind": "device" },
  "terminator": "device",
  "expires_at": "ts"
}
```
- `requester.kind` is `"device"` or `"server"`, and `terminator` is `"device"` or `"server"`.
- For `terminator: "server"`, `requester.device_id` is the device on whose behalf the server acts.
- The target either connects `/remote/v1/link` with the ticket within 20 s, or sends `link.decline`.

**`link.closed`** tells both participants' primary control sockets that a link ended, for UI only.
```json
{ "type": "link.closed", "link_id": "uuid", "code": "LINK_CLOSED" }
```

**`device.changed`** goes to subscribed sockets of the same user. It is debounced to 250 ms and at most 4 per second per device.
```json
{ "type": "device.changed", "device": { "...": "§4.1 device item" } }
```

**`device.removed`** is sent when a device is revoked or its advert row is deleted.
```json
{ "type": "device.removed", "device_id": "uuid" }
```

**`peer.revoked`** goes to every target instance of the user when another device of the account is revoked or signed out. Targets drop that device's grants.
```json
{ "type": "peer.revoked", "device_id": "uuid", "reason": "device_revoked" }
```
`reason` is `"device_revoked"` or `"signed_out"`.

**Sync hints** (Phase B) use the same `vault_id`, `commit_seq` and `conflict_seq` semantics as the notification socket:
```json
{ "type": "sync_ready", "server_generation": "string", "sync_required": true }
{ "type": "sync_required", "vault_id": "uuid | null", "commit_seq": 0 }
{ "type": "sync_required", "vault_id": "uuid", "conflict_seq": 0 }
```

**`bye`** is sent just before a server-initiated close.
```json
{ "type": "bye", "code": "SERVER_SHUTDOWN" }
```

Clients ignore unknown server frame types.

### 6.5 Control close codes

| Code | Reason | Client action |
|---|---|---|
| 1000 | Normal | Reconnect only if still needed |
| 1009 | Message too large | Fix the bug; reconnect with backoff |
| 4400 | `PROTOCOL_ERROR` (schema, binary frame, `id` missing) | Reconnect with backoff |
| 4401 | `AUTH_REQUIRED` (ticket invalid, expired or reused; session invalid) | Refresh the session, then reconnect |
| 4403 | `FORBIDDEN` (device revoked, account inactive) | Stop |
| 4408 | `TIMEOUT` (first frame, heartbeat, slow consumer) | Reconnect with backoff |
| 4409 | `REPLACED` (same `instance_id` connected again) | Stop this socket |
| 4429 | `RATE_LIMITED` / `LIMIT` | Reconnect after backoff, with a 30 s minimum |
| 4500 | `INTERNAL` | Reconnect with backoff |
| 1001 | Server shutdown | Reconnect with backoff |

## 7. Signed advert

```json
{
  "format": "atermius-remote-advert-v1",
  "account_id": "uuid",
  "device_id": "uuid",
  "seq": 17,
  "issued_at": "ts",
  "remote_access": true,
  "session_sync": false,
  "pin_required": true,
  "pin_locked": false,
  "features": ["egress", "console", "serial", "attach_terminal", "attach_desktop", "attach_files", "server_desktop"],
  "device_name": "Office PC",
  "platform": "windows",
  "app_version": "1.0.6+7"
}
```

**Field rules**
- `seq` is a strictly increasing integer of at least 1. It is persisted on the device per server space and account.
- `features` is a sorted set drawn from the listed values; unknown values are ignored by readers.
- `device_name` is 1–64 characters with no control characters.
- `remote_access: false` requires `session_sync: false`.
- The JCS form of the advert must be at most 4096 bytes.

**Signature**
- `signature = Ed25519(device_signing_secret, "atermius-remote-advert-v1\x00" || JCS(advert))`, encoded as `b64u(64)`.
- The server verifies it against `devices.signing_public_key` of the socket's device and checks that `account_id` and `device_id` equal the socket's own.
- Requesters verify it against their pinned copy of the device key before trusting `pin_required` or `features`.

## 8. Session state entry

```json
{
  "session_id": "uuid",
  "protocol": "ssh",
  "kind": "host",
  "state": "connected",
  "attachable": true,
  "via": "local",
  "started_at": "ts",
  "vault_id": "uuid | null",
  "host_id": "uuid | null",
  "viewers": 0,
  "remote_controller": false,
  "spawned_by": "uuid | null"
}
```

| Field | Values |
|---|---|
| `protocol` | `"ssh"`, `"telnet"`, `"rdp"`, `"vnc"`, `"console"` or `"serial"` |
| `kind` | `"host"`, `"quick"` or `"console"` |
| `state` | `"connecting"`, `"connected"`, `"reconnecting"` or `"disconnected"` |
| `via` | `"local"`, `"server"` or `"device"` |
| `viewers` | 0–4 |

- `vault_id` and `host_id` are opaque record ids, or null for quick connect and console sessions.
- No label, address, username, port, path or output is ever included.
- The server adds `instance_id` when it serves an entry (§4.1, §6.4).

## 9. Link WebSocket `/remote/v1/link`

### 9.1 Connect and pairing

**First frame (client → server)**, text, at most 1024 bytes, within 10 s:
```json
{ "type": "link", "v": 1, "ticket": "t43" }
```
The ticket decides the socket's role (`link_requester` or `link_target`). The target ticket is accepted only from the device and session it was issued to.

**Pairing**
- While the peer has not arrived, the server may send `{"type":"waiting"}`.
- Once both sockets are connected, the server sends each side:
  ```json
  {
    "type": "linked",
    "link_id": "uuid",
    "role": "requester",
    "terminator": "device",
    "peer": { "device_id": "uuid", "instance_id": "iid | null", "kind": "device" },
    "max_frame_body": 32784
  }
  ```
  `role` is `"requester"` or `"target"`, and `terminator` is `"device"` or `"server"`.
- After `linked`, only binary frames are allowed; a text frame closes the link with `4400`.
- If the peer does not arrive within 20 s, the waiting socket closes with `4408` and code `REMOTE_TARGET_TIMEOUT`.

**Size limits.** The maximum WebSocket message is 36,864 bytes. A frame body is at most 32,784 bytes: a payload of up to 32,768 bytes plus a 16-byte tag.

**Liveness.** The server Pings each socket every 30 s and closes after 75 s without a Pong.

### 9.2 Binary frame layout

| Offset | Size | Field |
|---|---|---|
| 0 | 1 | `version` = `0x01` |
| 1 | 1 | `type` (§9.3) |
| 2 | 4 | `channel_id`, u32 big-endian |
| 6 | 8 | `seq`, u64 big-endian |
| 14 | n | `body` |

**`seq`**
- Each direction keeps its own counter, starting at 0 with the first binary frame that side sends.
- Every frame increments it by exactly 1.
- The server and the receiving peer both close the link with `4400` on any gap, duplicate or decrease.

**`body`**
- HELLO bodies are plaintext JSON on every link (§10).
- On a device-terminated link, after the handshake, every other body is `AEAD(plaintext)` (§11).
- On a server-terminated link (§15), no body is encrypted.

### 9.3 Frame types and server-enforced rules

| Type | Name | Channel | Sender | Body (plaintext) |
|---|---|---|---|---|
| `0x01` | HELLO | 0 | both | handshake JSON (§10) |
| `0x02` | OPEN | odd ≥ 1, new | requester | JSON (§13) |
| `0x03` | ACCEPT | pending | target | JSON (§13) |
| `0x04` | REJECT | pending | target | JSON `{"code":"…"}` |
| `0x05` | DATA | open | both | bytes |
| `0x06` | WINDOW | open | both | u32 BE credit increment (1 … 2^31−1) |
| `0x07` | CLOSE | open or pending | both | JSON `{"code":"…"}` |
| `0x08` | CTRL | 0 or open | both | JSON object with a `"t"` field |
| `0x09` | PING | 0 | both | 8 bytes (opaque) |
| `0x0A` | PONG | 0 | both | echo of the PING body |
| `0x0F` | LINK_CLOSE | 0 | both | JSON `{"code":"…"}` |

The server tracks each channel's state from the frame types alone; it never decrypts. Its rules:

1. **Handshake phase.** HELLO frames may be sent only before the first non-HELLO frame from that side.
   - Requester: the first non-HELLO frame it may send is OPEN or CTRL (channel 0).
   - Target: CTRL (channel 0) or ACCEPT/REJECT.
2. **OPEN**
   - only from the requester;
   - `channel_id` must be odd and never used before on this link;
   - at most 16 channels open or pending at a time.
3. **ACCEPT and REJECT**
   - only from the target, and only for a pending channel;
   - REJECT closes the channel.
4. **DATA, WINDOW and CTRL (channel ≠ 0)**: only on an open channel.
5. **CLOSE.** A channel is closed once both sides have sent CLOSE, or after REJECT. Frames for a closed channel are dropped.
6. **LINK_CLOSE** from either side closes both sockets:
   - with `1000` when the code is `LINK_CLOSED`;
   - otherwise with the matching close code in §16.2.

Any violation closes the link with `4400`.

**Other server limits**
- A link with no open channels for 120 s closes with `4408 IDLE`.
- A link's lifetime is at most 24 h; it then closes with `4408 LIFETIME`.
- A link carries at most 16 GiB in total; it then closes with `4429 BYTES`.
- Forwarding uses awaited writes with a 30 s timeout per frame; a timeout closes the link with `4408`.

### 9.4 Link close codes

Each code is applied to both sockets.

| Code | Reason |
|---|---|
| 1000 | Normal (`LINK_CLOSE` with `LINK_CLOSED`) |
| 4400 | Protocol violation (header, seq, channel state, size, text frame) |
| 4401 | Ticket invalid or expired, or session invalid |
| 4403 | Revoked: `REMOTE_ACCESS_OFF`, `GRANT_REVOKED`, device revoked, declined offer, handshake reject |
| 4404 | Peer device removed |
| 4408 | Timeouts: first frame, pairing, handshake (120 s, enforced by the target), idle, lifetime, write stall |
| 4409 | Replaced or duplicate |
| 4410 | Closed by `DELETE /api/v1/remote/links/{id}` or by the peer socket closing |
| 4429 | Limits (bytes, rate) |
| 4500 | Internal |

## 10. Handshake

The handshake runs in HELLO frames on channel 0. Each body is the JCS encoding of the JSON object. The requester and the target keep a running transcript (§10.7).

### 10.1 `client_hello` (requester → target)

```json
{
  "msg": "client_hello",
  "v": 1,
  "suite": "RA1-X25519-SHA256-XCHACHA20POLY1305",
  "mode": "full",
  "link_id": "uuid",
  "account_id": "uuid",
  "requester_device_id": "uuid",
  "target_device_id": "uuid",
  "eph": "b64u(32)",
  "nonce": "b64u(32)",
  "grant_id": "b64u(16)",
  "pin_methods": ["SRP6A-2048-SHA256-ARGON2ID13"],
  "time": "ts",
  "sig": "b64u(64)"
}
```

- `mode` is `"full"` or `"resume"`.
- `grant_id` is present if and only if `mode` is `"resume"`.
- `sig = Ed25519(requester_signing_sk, "atermius-ra-v1 client_hello\x00" || JCS(object without "sig"))`.

The target checks, in order:
1. `suite` and `v`.
2. `link_id` equals the link.
3. `account_id` equals its own account.
4. `target_device_id` equals itself.
5. `requester_device_id` equals `linked.peer.device_id` and is an active device in `GET /api/v1/devices`.
6. The signature verifies with the TOFU-pinned key (§10.9).
7. `|time − now| ≤ 600 s`.
8. Handshake rate limits.

Failures reject with `ACCOUNT_MISMATCH`, `PEER_UNKNOWN`, `PEER_KEY_CHANGED`, `BAD_SIGNATURE`, `UNSUPPORTED_SUITE` or `HANDSHAKE_RATE_LIMITED`.

A link may carry at most 3 `client_hello` messages. Each one restarts the transcript.

### 10.2 `target_hello` (target → requester)

```json
{
  "msg": "target_hello",
  "v": 1,
  "link_id": "uuid",
  "ch": "b64u(32)",
  "eph": "b64u(32)",
  "nonce": "b64u(32)",
  "auth": "pin",
  "pin": {
    "method": "SRP6A-2048-SHA256-ARGON2ID13",
    "argon_salt": "b64u(16)",
    "argon_ops": 3,
    "argon_mem": 67108864,
    "srp_salt": "b64u(32)",
    "B": "b64u(256)"
  },
  "policy": { "grant_ttl": 28800, "idle_ttl": 1800 },
  "sig": "b64u(64)"
}
```

- `ch = SHA-256(client_hello body bytes)`.
- `auth` values:

  | `auth` | When | `pin` present |
  |---|---|---|
  | `"none"` | full mode, PIN off | no |
  | `"pin"` | full mode, PIN on | yes |
  | `"resume"` | valid grant | no |

- `sig = Ed25519(target_signing_sk, "atermius-ra-v1 target_hello\x00" || JCS(object without "sig"))`.
- The requester verifies the signature with the pinned target key, and checks `ch`, `link_id` and `eph`.
- **Downgrade protection.** If the requester's cached advert says `pin_required: true` and `auth` is `"none"`, the requester aborts with `PIN_REQUIRED`. For a stale advert, it refreshes the directory once and asks the user.

### 10.3 `pin_proof` and `pin_ok`

Requester → target:
```json
{ "msg": "pin_proof", "A": "b64u(256)", "M1": "b64u(32)" }
```

Target → requester, on success:
```json
{ "msg": "pin_ok", "M2": "b64u(32)" }
```

On failure the target sends `reject` (§10.5) with `PIN_INVALID`, `PIN_LOCKED` or `PIN_HARD_LOCKED`, and a new `client_hello` may follow.

### 10.4 `finished`

Requester first:
```json
{ "msg": "finished", "mac": "b64u(32)" }
```
Then the target sends its own `finished`.

After both Finished messages verify, a full-mode handshake ends with the target sending the encrypted CTRL `grant` (§12).

### 10.5 `reject` (target → requester)

```json
{ "msg": "reject", "code": "PIN_INVALID", "attempts_left": 2, "retry_after": 30 }
```
- `attempts_left` is present for `PIN_INVALID` before the backoff starts.
- `retry_after` (seconds) is present for `PIN_LOCKED` and `HANDSHAKE_RATE_LIMITED`.
- The other codes are §16.1 handshake codes.
- After a `reject`, the target closes the link with `4403` if no new `client_hello` arrives within 30 s, or after the third attempt.

### 10.6 `server_open` / `server_ok` (server-terminated links only)

Server → target:
```json
{ "msg": "server_open", "v": 1, "link_id": "uuid", "token": "t43", "on_behalf_of": "uuid", "protocol": "rdp" }
```

The target checks that the token:
- exists and is unexpired and unused;
- was issued to a grant whose requester is `on_behalf_of`;
- was issued for this `protocol`.

On success it consumes the token and replies:
```json
{ "msg": "server_ok" }
```
Otherwise it sends `reject` with `SERVER_GRANT_INVALID`.

There are no keys, no encryption and no Finished on these links.

### 10.7 Transcript and key schedule

**Transcript.** `th(n)` is the SHA-256 of the concatenation, over the first *n* handshake messages, of `u32be(len(body)) || body`. Count every handshake message from the current `client_hello` onwards, including both Finished messages.

**Shared secret**
- `ss = X25519(eph_sk_self, eph_pk_peer)`.
- Abort with `PROTOCOL_ERROR` if `ss` is all zero.

**Input key material**

| Mode | `ikm` |
|---|---|
| full, `auth: none` | `ss` |
| full, `auth: pin` | `ss` ‖ `K_srp` (32 bytes, §10.8) |
| resume | `ss` ‖ `grant_secret` (32 bytes) |

**Derivation.** `HKDF(ikm, salt, info, L)` is HKDF-SHA256 with extract and expand. `link_salt` is the 16 raw bytes of the `link_id` UUID.

| Value | Derivation |
|---|---|
| `th_h` | The transcript after `target_hello`, or after `pin_ok` when a PIN is used |
| `ms` | `HKDF(ikm, th_h, "atermius-ra-v1 master", 32)` |
| `fk_r` | `HKDF(ms, link_salt, "atermius-ra-v1 finished r", 32)` |
| `fk_t` | `HKDF(ms, link_salt, "atermius-ra-v1 finished t", 32)` |
| requester `finished.mac` | `HMAC-SHA256(fk_r, th_h)` |
| target `finished.mac` | `HMAC-SHA256(fk_t, th(h+1))`, a transcript that includes the requester's Finished |
| `k_r2t` | `HKDF(ms, link_salt, "atermius-ra-v1 key r2t", 32)` |
| `iv_r2t` | `HKDF(ms, link_salt, "atermius-ra-v1 iv r2t", 16)` |
| `k_t2r` | `HKDF(ms, link_salt, "atermius-ra-v1 key t2r", 32)` |
| `iv_t2r` | `HKDF(ms, link_salt, "atermius-ra-v1 iv t2r", 16)` |
| `grant_secret` (full mode only) | `HKDF(ms, link_salt, "atermius-ra-v1 grant", 32)` |

Both sides keep `grant_secret` with the `grant_id`. The requester's copy is the resumption secret.

All MAC comparisons are constant-time.

### 10.8 SRP-6a parameters

These follow pointycastle 4.0.0 `SRP6Util` (BouncyCastle semantics).

- **Group.** RFC 5054 2048-bit `N` with `g = 2`. `PAD(x)` is big-endian, left-padded to 256 bytes.
- **Hash.** `H` is SHA-256.
- **Identity.** `I = UTF-8("atermius-remote-pin-v1:" + account_id + ":" + target_device_id)`.
- **Stretched password.** `P = UTF-8(b64u(Argon2id13(NFKC(pin) as UTF-8, argon_salt, opslimit = argon_ops, memlimit = argon_mem, outlen 32))))`.
- **Derived values**

  | Value | Formula |
  |---|---|
  | `x` | `H(srp_salt ‖ H(I ‖ ":" ‖ P))` |
  | `v` | `g^x mod N`, stored on the target only |
  | `k` | `H(PAD(N) ‖ PAD(g))` |
  | `u` | `H(PAD(A) ‖ PAD(B))` |
  | `B` | `k·v + g^b mod N` |
  | `S` (requester) | `(B − k·g^x)^(a + u·x) mod N` |
  | `S` (target) | `(A·v^u)^b mod N` |
  | `M1` | `H(PAD(A) ‖ PAD(B) ‖ PAD(S))` |
  | `M2` | `H(PAD(A) ‖ PAD(M1) ‖ PAD(S))` |
  | `K_srp` | `H(PAD(S))` |

  `M1`, `M2` and `K_srp` are sent or used as 32-byte big-endian values.
- **Checks.** The requester rejects `B mod N = 0`, and the target rejects `A mod N = 0`. Both reject `u = 0`. Private values `a` and `b` are 256-bit, as in pointycastle.
- **Parameter bounds.** The requester refuses `argon_mem` outside 64 MiB … 256 MiB, or `argon_ops` outside 3 … 10.

### 10.9 Peer key pinning

Each device stores `{device_id → signing_public_key}` the first time it sees a key from `GET /api/v1/devices`, in `remote-peer-keys-v1.json`, scoped by server space and account. A later directory value that differs causes `PEER_KEY_CHANGED`, with no automatic repinning. Unpinning happens only when the peer device is removed from the directory, which means it was revoked.

## 11. Post-handshake AEAD and replay protection

This section applies to device-terminated links once a side's Finished has been sent. That covers every non-HELLO frame (OPEN, ACCEPT, REJECT, DATA, WINDOW, CLOSE, CTRL, PING, PONG and LINK_CLOSE), as well as a LINK_CLOSE sent after the handshake.

```
key   = k_r2t (requester→target) | k_t2r (target→requester)
iv    = iv_r2t | iv_t2r
nonce = iv (16 bytes) || seq (u64 BE, the header's seq)      -- 24 bytes
aad   = "ARL1" (4 ASCII bytes) || link_id (16 raw bytes) || header (14 bytes)
body  = XChaCha20-Poly1305-IETF(key, nonce, aad, plaintext) (ciphertext || 16-byte tag)
```

- **Errors.** An authentication failure, a `seq` that is not exactly the previous value + 1, or an unexpected type is fatal: the receiver sends `LINK_CLOSE{PROTOCOL_ERROR}` (if possible) and closes the WebSocket with `4400`.
- **Frames before the handshake.** A LINK_CLOSE sent before the handshake completes is plaintext, and only its `code` is trusted for display.
- **Replay.** Keys are unique per link and per resume, because a fresh ephemeral key exchange happens each time. Together with strict sequencing, this makes replay or splicing across or within links impossible.

## 12. Link-scope CTRL messages (channel 0, encrypted)

| `t` | Direction | Fields |
|---|---|---|
| `grant` | target → requester | `grant_id` b64u(16), `expires_at` ts, `idle_ttl` int (seconds) |
| `server_grant.request` | requester → target | `protocol` `"rdp"`\|`"vnc"`, `host` string (1–255), `port` int (1–65535) |
| `server_grant` | target → requester | `token` t43, `expires_at` ts |
| `server_grant.denied` | target → requester | `code` (`TARGET_FORBIDDEN`, `FEATURE_OFF`, `LIMIT`) |
| `revoked` | target → requester | `code` (`GRANT_REVOKED`, `REMOTE_ACCESS_OFF`, `PIN_CHANGED`), sent before LINK_CLOSE |

Unknown `t` values on channel 0 are ignored.

## 13. Channel lifecycle messages

**OPEN** (requester → target, encrypted JSON). Every OPEN carries:
- `"kind"` (§14);
- `"window"`, the requester's receive window in bytes: an integer from 4096 to 16,777,216.

Kind-specific fields are listed in §14.

**ACCEPT** (target → requester):
```json
{ "window": 1048576 }
```
plus kind-specific fields. The window rules are the same as for OPEN.

**REJECT:**
```json
{ "code": "…" }
```
The codes are in §16.1.

**CLOSE:**
```json
{ "code": "…" }
```

| Code | Meaning |
|---|---|
| `closed` | Normal close |
| `eof` | Normal end of stream |
| `replaced` | A newer duplicate attach replaced this channel |
| `ended` | The session ended on the target |
| `detached` | The viewer detached |
| `SLOW_CONSUMER`, `FEATURE_OFF`, `GRANT_REVOKED`, `REMOTE_ACCESS_OFF`, `PROTOCOL_ERROR`, `TARGET_UNREACHABLE` | Errors |

**WINDOW.** The body is a u32 BE credit increment.
- A sender may not have more DATA payload bytes outstanding than the credit the receiver has granted. The initial credit is the window from OPEN or ACCEPT.
- Credit is returned once the data has been consumed: written and flushed to the sink, or delivered to the stream subscriber.
- Exceeding the credit gets `CLOSE{PROTOCOL_ERROR}`.

**DATA.** The body is 1 to 32,768 bytes of payload.

**PING / PONG** (channel 0) are optional application-level liveness checks. A PING must be answered within 10 s.

## 14. Channel kinds

### 14.1 `egress.tcp`

OPEN fields:
```json
{ "kind": "egress.tcp", "host": "db.lan", "port": 22, "protocol": "ssh", "window": 1048576 }
```
- `host` is 1–255 characters: a DNS name or an IP literal (IPv6 without brackets).
- `port` is 1–65535.
- `protocol` is `"ssh"`, `"telnet"`, `"vnc"`, `"rdp"` or `"tcp"`. It is used for display only.

Target behaviour:
1. Resolve `host` with the OS resolver (5 s timeout).
2. Try each address in order, skipping forbidden ones. Forbidden addresses are unspecified, multicast, broadcast, `169.254.169.254`, `100.100.100.200` and `fd00:ec2::254`, including IPv4-mapped forms. Port 0 is also forbidden.
3. Connect over TCP with `TCP_NODELAY` and a 15 s timeout.

ACCEPT:
```json
{ "window": 1048576, "address": "10.0.0.5", "family": "ipv4" }
```
`family` is `"ipv4"` or `"ipv6"`.

REJECT codes: `TARGET_FORBIDDEN`, `DNS_FAILED`, `TARGET_UNREACHABLE`, `TARGET_TIMEOUT`, `FEATURE_OFF`, `CHANNEL_LIMIT`.

DATA carries raw TCP bytes in both directions. CTRL `{"t":"eof"}` half-closes the sender's direction. A channel whose direction reached EOF on both sides is closed with CLOSE `eof`.

On a server-terminated link, OPEN is `{"kind":"egress.tcp","window":n}`; the target takes `host`, `port` and `protocol` from the consumed server grant token. Any `host` or `port` field is ignored.

### 14.2 `attach.terminal`

OPEN fields:
```json
{
  "kind": "attach.terminal",
  "session_id": "uuid",
  "mode": "view",
  "columns": 120,
  "rows": 40,
  "encoding": "utf8",
  "window": 262144
}
```
- `mode` is `"view"` or `"control"`.
- `encoding` is `"utf8"` or `"raw"`. Use `raw` only for serial sessions.
- `columns` is 1–500 and `rows` is 1–300.

ACCEPT:
```json
{
  "window": 262144,
  "columns": 120,
  "rows": 40,
  "history_bytes": 52341,
  "sequence": 9912,
  "controller": "none",
  "protocol": "ssh"
}
```
`controller` is `"local"`, `"you"`, `"other"` or `"none"`.

REJECT codes: `SESSION_NOT_FOUND`, `SESSION_NOT_ATTACHABLE`, `FEATURE_OFF` (Session Sync off), `CHANNEL_LIMIT` (more than 4 viewers).

**Target → requester stream**
1. `history_bytes` of DATA, the terminal history snapshot, which is at most 512 KiB.
2. CTRL `{"t":"live","sequence":n}`.
3. Live output DATA.

**Requester → target DATA** is terminal input, at most 8 KiB per frame and at most 64 KiB/s. It is accepted only while the requester holds the controller lease; otherwise it is dropped and answered with CTRL `{"t":"control","state":"denied","code":"CONTROL_BUSY"}`.

**CTRL messages**

| `t` | Direction | Fields |
|---|---|---|
| `resize` | requester → target | `columns`, `rows`. Applied only to the lease holder while A's tab is hidden. |
| `control` | requester → target | `action`: `"request"` or `"release"`; `takeover`: bool |
| `control` | target → requester | `state`: `"granted"`, `"denied"`, `"revoked"` or `"none"`; `holder`: `"local"`, `"you"`, `"other"` or `"none"`; `code`? |
| `size` | target → requester | `columns`, `rows` (authoritative size) |
| `title` | target → requester | `text` (≤ 256) |
| `ended` | target → requester | `exit_code`? (int) — followed by CLOSE `ended` |

### 14.3 `attach.desktop`

OPEN fields:
```json
{
  "kind": "attach.desktop",
  "session_id": "uuid",
  "mode": "view",
  "max_fps": 8,
  "encodings": ["deflate", "raw"],
  "window": 4194304
}
```
`mode` is `"view"` or `"control"`, and `max_fps` is 1–15.

ACCEPT:
```json
{
  "window": 4194304,
  "width": 1920,
  "height": 1080,
  "encoding": "deflate",
  "controller": "none",
  "protocol": "rdp"
}
```

**DATA (target → requester)** consists of binary records. All integers are big-endian.

| Record | Layout |
|---|---|
| `0x01` rect fragment | `u8 0x01, u32 frame, u16 rect, u16 x, u16 y, u16 w, u16 h, u8 enc (0 = raw BGRA, 1 = zlib-deflate BGRA), u32 total_len, u32 offset, bytes…` |
| `0x02` frame end | `u8 0x02, u32 frame, u16 width, u16 height` |

- Fragments of one rect have the same `(frame, rect)` and together cover `[0, total_len)`.
- The receiver composes a frame when `frame end` arrives.
- `total_len` is at most `w·h·4` for `raw`, and at most 64 MiB for `deflate`. The inflated size must equal `w·h·4`.

**CTRL (requester → target)**

| `t` | Fields |
|---|---|
| `ack` | `frame` |
| `refresh` | (none) |
| `key` | `keysym` int, `down` bool |
| `mouse` | `x`, `y`, `buttons` (bit mask) |
| `wheel` | `x`, `y`, `dx`, `dy` |
| `paste` | `text`, at most 64 KiB |
| `control` | as in §14.2 |

Input, `paste` and `control.request` are honoured only for the lease holder.

**CTRL (target → requester)**

| `t` | Fields |
|---|---|
| `size` | `width`, `height` |
| `control` | as in §14.2 |
| `clipboard` | `text`, at most 64 KiB, sent to the lease holder only |
| `ended` | (none) |

**Pacing.** The target sends at most `max_fps` frames per second and keeps at most 2 frames unacknowledged. Dirty regions are coalesced, latest wins.

### 14.4 `attach.files`

OPEN fields:
```json
{ "kind": "attach.files", "session_id": "uuid", "subsystem": "sftp", "window": 1048576 }
```
```json
{ "kind": "attach.files", "session_id": "uuid", "subsystem": "scp", "command": "scp -t -- /tmp/x", "window": 1048576 }
```
For `scp`, `command` must match `^scp( -[rpdtf]+)* -- .{1,4096}$`.

The target opens a **new** subsystem or exec channel on the session's existing SSH connection.

ACCEPT:
```json
{ "window": 1048576 }
```

DATA carries the raw channel bytes in both directions. CTRL `{"t":"exit","status":n}` (target → requester) is followed by CLOSE `eof`.

REJECT codes: `SESSION_NOT_FOUND`, `SESSION_NOT_ATTACHABLE` (not SSH, or not connected), `FEATURE_OFF`.

### 14.5 `spawn.console`

OPEN fields:
```json
{ "kind": "spawn.console", "shell": true, "columns": 120, "rows": 40, "window": 262144 }
```
```json
{ "kind": "spawn.console", "serial": { "port": "/dev/ttyUSB0", "baud": 115200 }, "columns": 120, "rows": 40, "window": 262144 }
```
- Exactly one of `shell` or `serial` is present.
- `baud` is 50–4,000,000.

ACCEPT:
```json
{
  "window": 262144,
  "session_id": "uuid",
  "columns": 120,
  "rows": 40,
  "history_bytes": 0,
  "sequence": 0,
  "controller": "you",
  "protocol": "console"
}
```
`protocol` is `"console"` or `"serial"`. Serial channels use the `raw` encoding.

After ACCEPT the channel behaves exactly like `attach.terminal` in `control` mode.

REJECT codes: `CONSOLE_UNSUPPORTED`, `SERIAL_UNAVAILABLE`, `SERIAL_BUSY`, `FEATURE_OFF`, `CHANNEL_LIMIT` (more than 8 spawned sessions).

### 14.6 `list.serial_ports`

OPEN:
```json
{ "kind": "list.serial_ports", "window": 65536 }
```

ACCEPT:
```json
{ "window": 65536, "ports": [ { "path": "COM3", "label": "USB Serial (COM3)" } ] }
```
The target then sends CLOSE `closed`. At most 64 ports are returned.

### 14.7 `session.end`

OPEN:
```json
{ "kind": "session.end", "session_id": "uuid", "window": 4096 }
```
This is allowed only for a session whose `spawned_by` is the requester's device; otherwise the target rejects with `SESSION_NOT_FOUND`.

ACCEPT:
```json
{ "window": 4096 }
```
The target closes the spawned session and then sends CLOSE `closed`.

## 15. Server desktop bridge `/remote/v1/desktop`

Requires the `remote_access_server_desktop` capability. The client-visible protocol is identical to `/desktop/v1/connect`:

1. The first frame (text) is the raw desktop ticket (`t43`). It must arrive within 10 s.
2. The second frame (text) is a `DesktopHello` JSON:
   ```json
   {
     "protocol": "rdp",
     "certificate_sha256": "64 hex | absent",
     "username": "…",
     "password": "…",
     "width": 1280,
     "height": 800
   }
   ```
   The limits are those of `desktop::handshake`.
3. Then the binary Guacamole stream flows in both directions. Input is filtered by `desktop::valid_input`.

The maximum WebSocket message is 96 KiB.

**Server-side sequence**
1. Create a server-terminated link:
   - send `link.offer{terminator:"server", requester:{kind:"server", device_id:<caller>}}` to the target instance;
   - the target connects its link socket within 20 s, otherwise close `4404`.
2. Send HELLO `server_open{token, on_behalf_of, protocol}`, then wait for `server_ok`. A `reject` closes the bridge with `4403`.
3. Send OPEN on channel 1, `egress.tcp{window: 1 MiB}`, in plaintext, and wait for ACCEPT. A REJECT closes the bridge with `4502`.
4. Bind a TCP listener on the local IP of the server's connection to guacd, on port 0. Run `desktop::handshake(guacd, hello, listener_ip, listener_port)`.
5. Accept exactly one connection, from guacd's peer IP, within 10 s; otherwise close `4502`. Pump its bytes to and from channel 1 using DATA and WINDOW credits.

**Close codes**

| Code | Meaning |
|---|---|
| 1000 | Normal |
| 4400 | Protocol |
| 4401 | Ticket |
| 4403 | Grant rejected, revoked, or Remote Access off |
| 4404 | The target did not connect |
| 4408 | Timeout |
| 4429 | Limits |
| 4502 | Upstream (dial, bridge or guacd) |

## 16. Error codes

### 16.1 In-band codes (handshake `reject`, channel REJECT and CLOSE, LINK_CLOSE)

| Code | Where | Meaning |
|---|---|---|
| `REMOTE_ACCESS_OFF` | handshake, REJECT, LINK_CLOSE | The target turned remote access off |
| `ACCOUNT_MISMATCH` | handshake | The account id differs |
| `PEER_UNKNOWN` | handshake | The requester is not an active account device |
| `PEER_KEY_CHANGED` | handshake (both sides) | The directory key differs from the pinned key |
| `BAD_SIGNATURE` | handshake | Signature or Finished verification failed |
| `UNSUPPORTED_SUITE` | handshake | Unknown `v`, `suite` or PIN method |
| `GRANT_UNKNOWN` | handshake | The resume grant is missing or expired; retry with `mode:"full"` |
| `GRANT_REVOKED` | LINK_CLOSE, CTRL `revoked` | The grant was revoked |
| `PIN_REQUIRED` | requester abort | Downgrade detected (§10.2) |
| `PIN_INVALID` | handshake | Wrong PIN (`attempts_left`) |
| `PIN_LOCKED` | handshake | Backoff active (`retry_after`) |
| `PIN_HARD_LOCKED` | handshake | Local reset required |
| `PIN_CANCELLED` | requester abort | The user cancelled the PIN prompt |
| `HANDSHAKE_RATE_LIMITED` | handshake | Target handshake limits (`retry_after`) |
| `HANDSHAKE_TIMEOUT` | LINK_CLOSE | The handshake took more than 120 s |
| `SERVER_GRANT_INVALID` | handshake (`server_open`) | The token is invalid, used or expired |
| `UNSUPPORTED_KIND` | REJECT | Unknown channel kind |
| `FEATURE_OFF` | REJECT, CLOSE | Session Sync off, or the feature is unavailable on this platform |
| `SESSION_NOT_FOUND` | REJECT | No such session in this instance |
| `SESSION_NOT_ATTACHABLE` | REJECT | The session is a mirror, a remote view, Server Sync, or not connected |
| `TARGET_FORBIDDEN` | REJECT, CTRL | The address is forbidden by the target floor |
| `DNS_FAILED` | REJECT | Resolution failed or timed out |
| `TARGET_UNREACHABLE` | REJECT, CLOSE | The connection was refused or reset |
| `TARGET_TIMEOUT` | REJECT | Connect timeout |
| `SERIAL_BUSY` | REJECT | The port is already open on the target |
| `SERIAL_UNAVAILABLE` | REJECT | The port does not exist or permission was denied |
| `CONSOLE_UNSUPPORTED` | REJECT | No local shell or serial on this platform |
| `CHANNEL_LIMIT` | REJECT | A channel, viewer or spawned-session cap was reached |
| `CONTROL_BUSY` | CTRL `control` | Another remote controller holds the lease |
| `SLOW_CONSUMER` | CLOSE | The viewer's backlog exceeded 512 KiB |
| `PROTOCOL_ERROR` | CLOSE, LINK_CLOSE | Framing, credit or AEAD violation |
| `INTERNAL` | any | Unexpected failure |

### 16.2 HTTP codes

`REMOTE_INVALID_REQUEST`, `REMOTE_ACCESS_DISABLED`, `REMOTE_DEVICE_NOT_FOUND`, `REMOTE_LINK_NOT_FOUND`, `REMOTE_LOOP`, `REMOTE_TARGET_OFFLINE`, `REMOTE_ACCESS_OFF`, `REMOTE_INSTANCE_GONE`, `REMOTE_FEATURE_UNAVAILABLE`, `REMOTE_RATE_LIMITED`, `REMOTE_LIMIT_REACHED`, `REMOTE_BUSY`, `ORIGIN_DENIED`, `PG_SYNC_SCOPE_LIMITED`, `AUTH_REQUIRED` (existing).

**LINK_CLOSE code → WebSocket close code**

| LINK_CLOSE code | Close code |
|---|---|
| `LINK_CLOSED` | 1000 |
| `PROTOCOL_ERROR` | 4400 |
| `REMOTE_ACCESS_OFF`, `GRANT_REVOKED`, any handshake reject | 4403 |
| `HANDSHAKE_TIMEOUT` | 4408 |
| `INTERNAL` | 4500 |

### 16.3 Control error-frame codes

`PROTOCOL_ERROR`, `RATE_LIMITED`, `LIMIT`, `BAD_ADVERT`, `STALE_ADVERT`, `ADVERT_SKEW`, `NOT_PRIMARY`, `NOT_TARGET`, `SESSION_SYNC_OFF`, `STATE_TOO_LARGE`, `SYNC_UNAVAILABLE`, `INTERNAL`.

## 17. Wire limits (summary)

| Item | Limit |
|---|---|
| Control: first frame / message | 4 KiB in 10 s / 64 KiB |
| Control: sockets | 512 global / 32 per user / 8 per device |
| Control: inbound rate | 20/s (burst 60) |
| Control: heartbeat | Ping 40 s; idle 100 s |
| State | 64 sessions per instance, 128 per device; 32 KiB per frame |
| Advert | ≤ 4 KiB JCS; `seq` increasing; skew ±600 s |
| Tickets | 30 s, one use; control 30/min/user and 12/min/session; links 30/min/user and 10/min/pair; desktop 10/min/user |
| Links | 256 global; per user `ATERMIUS_REMOTE_ACCESS_MAX_LINKS_PER_USER` (16); 4 per pair; 32 pending per user; pairing 20 s |
| Link frames | WebSocket message 36,864 B; body ≤ 32,784 B; 16 channels open |
| Link lifetime | 24 h; 120 s with no channel; 16 GiB |
| Link liveness | Ping 30 s; Pong 75 s; write stall 30 s |
| Handshake | 3 attempts per link; 120 s |
| Windows | 4 KiB … 16 MiB per channel and direction |
| Terminal | history ≤ 512 KiB; input ≤ 8 KiB per frame and ≤ 64 KiB/s; 4 viewers |
| Desktop | ≤ 15 fps; 2 frames unacknowledged; paste and clipboard ≤ 64 KiB |
| Desktop bridge | 32 global / 4 per user; accept 10 s |

## 18. Test vectors

`protocol/test-vectors/remote-access-v1.json` is produced by slice C1, verified by the Dart client on native and Web, and reused by the server for the advert signature check. It contains:

- **`advert`**: device Ed25519 seed, advert object, JCS bytes (hex), signature.
- **`handshake_full_pin`**:
  - static seeds for both devices, ephemeral X25519 secrets, nonces, the link id;
  - PIN `"246810"`, argon salt and parameters (ops 3, mem 64 MiB), `srp_salt`, SRP private values `a` and `b`;
  - every handshake message body (hex);
  - `th_h`, `ms`, both Finished MACs, `k_*`, `iv_*`, `grant_secret`.
- **`handshake_resume`**: grant secret, new ephemeral keys and nonces, the messages, the derived keys.
- **`frames`**: three sealed frames per direction (header hex, plaintext hex, body hex), plus one frame with a tampered tag and one with a replayed seq, both expected to fail.
- **`srp`**: `I`, `P`, `x`, `v`, `A`, `B`, `u`, `S`, `M1`, `M2`, `K_srp` for the fixed values above.
