# Remote Access, Connection Sources and Device PIN — Design

Status: design for implementation, 2026-12-04, base `f7adb4c`.
Wire format: [`protocol/REMOTE-ACCESS-PROTOCOL.md`](../protocol/REMOTE-ACCESS-PROTOCOL.md). If the two disagree,
the protocol document wins for bytes on the wire and this document wins for
behaviour.

This document turns the feature request "Client / Server communication architecture and remote collaboration" into
an implementable design. It covers:

- an account-scoped registry of online clients;
- a "Remote Client" connection source;
- on-demand end-to-end encrypted data links between devices of one account;
- a device-local PIN that the server can neither learn nor bypass;
- a "Remote Access & Security" settings section;
- auto start and background running on every platform.

The core principles, restated as engineering rules:

| Principle | Rule |
|---|---|
| Not authorized by default | Remote Access, Remote Session Sync, Auto Start and Background Service are all off on a fresh install. |
| No request, no transfer | When nothing is being accessed, a device holds at most one control WebSocket and sends no state that has not changed. |
| Channels are built on demand | A data link exists only while at least one channel is open on it, plus a 15 s linger. |
| The target decides | Remote Access and the PIN are local to the target device. The server routes, but it cannot authorize. |
| Authentication cannot be bypassed | Every data channel runs inside a handshake that the target verifies with device signatures, and with the PIN when one is set. |
| Frugal | Event-driven state updates, sparse heartbeats, bounded buffers, credit-based flow control and prompt teardown. |

---

## 1. Goals and non-goals

### 1.1 Goals

- **G1.** The server keeps a live registry of the account's devices that have Remote Access enabled. For each it knows online status, platform, name and signed capabilities, and offline status is detected within 100 s.
- **G2.** A device-local "Allow remote access" switch, off by default. When it is off, the device is never offered link requests and never reports session state. When it is turned off, every existing link is closed within 3 s.
- **G3.** A per-host **Connection Source** for SSH, Telnet, RDP and VNC hosts: Local, Server, or Remote Client (a named device). SFTP and SCP follow their SSH host. CONSOLE and serial are reached through a separate "Console on device" entry point.
- **G4.** Through a remote client A, device C can:
  - open a **new connection**: A acts as the network egress, while the protocol engine and the credentials stay on C;
  - start a **console or serial session on A** (A owns the hardware);
  - **attach** to a session that is already running on A, view-only or with control, without ending it on detach.
- **G5.** A state plane that carries session metadata only, never terminal output, frames or file contents.
- **G6.** Data is end-to-end encrypted between C and A, with replay protection. The server forwards opaque frames. Server-terminated paths (the "Server" source, or a server-side engine going through A) are labelled as visible to the server.
- **G7.** An optional, strongly recommended PIN:
  - verified only on A, through an SRP-6a PAKE, so the server never sees the PIN or a verifier;
  - protected by lockout and backoff;
  - unlocks a grant with a TTL that A can revoke.
- **G8.** Auto Start and Background Service on every platform where the OS allows it, decoupled from MCP. Auto Start never grants Remote Access.
- **G9.** A Settings section "Remote Access & Security" with the ten items from the spec and explicit dependency rules (§12).
- **G10.** The core security gates ship with the feature, each with a negative test (§20).

### 1.2 Non-goals for v1

- Multi-node PostgreSQL runtime support. In v1 the capability is not advertised and the routes fail closed (§15).
- Re-encoding desktops with video codecs. Desktop attach uses deflate-compressed dirty rectangles at a reduced frame rate (§9).
- Persistent server-held sessions (Server Sync / cloud SSH) whose TCP egress is a remote client. Only the guacd desktop path may egress through a remote client.
- Remote access for LocalVault (no-server) profiles.
- Waking an offline device with mobile push.
- Organization or vault-shared devices of *other* accounts. Remote access is strictly one account.
- Tuning thresholds, fuzzing and external review. These stay in the hardening stage (MH), as with the other exposed features.

---

## 2. Interpretations of ambiguous spec points

These decisions were made without asking, so each is recorded here.

- **I1 — "Server directly requests the target Client".**
  - The server never has standing authority over a device.
  - The only server-originated request is a **server-terminated link**: a server-side engine (guacd) asks A to dial a target on behalf of the user's device C.
  - It needs a one-use, 60 s **server grant token**. A issues the token to C inside an E2E link that C has already authenticated, with the PIN when one is set. C then hands the token to the server.
  - The server cannot mint, widen or replay the token. A shows these sessions as "via Server" in Active Remote Sessions.
  - The PIN therefore gates server-originated requests too, and the server never learns it.
- **I2 — "New connection through a remote client" means egress mode.**
  - C runs the protocol engine (SSH, Telnet, RFB, FreeRDP) and uses its own vault credentials. A only opens the TCP connection from its own network and pipes bytes.
  - SSH and RDP-TLS therefore stay end-to-end to the target. Credentials never travel to A or the server. CPU on A stays negligible.
  - "Client A is responsible for the actual connection" is satisfied: A makes the network connection.
  - CONSOLE and serial are the exception. The resource exists only on A, so A **spawns** the session and C attaches to it.
- **I3 — "Access a session already established on A".**
  - **Terminals** (SSH, Telnet, local shell, serial): fully supported. A sends the history snapshot and then streams output live. Input follows a controller lease.
  - **Desktops** (RDP, VNC): the best achievable is a mirror. A re-encodes `DesktopSession.frameUpdates` as deflate-compressed BGRA dirty rectangles, at 8 fps by default and at most 15, with input relayed. The native engine's own stream cannot be shared. This is stated in the UI as "reduced frame rate".
  - **SFTP and SCP**: "attach" opens a *new* `sftp` subsystem or `scp` exec channel on A's existing, authenticated SSH connection. C runs its SFTP client over the bridged channel bytes. A's terminal is untouched and no re-authentication is needed.
  - **Server Sync (cloud SSH) tabs on A** are reported as not attachable with `via: server`. C joins those rooms directly through the server, as it does today.
- **I4 — "Empty selection / Local".**
  - An unset source behaves as Local. The one exception: for SSH hosts, the existing account preference "Use Server Sync by default" still applies to unset hosts, because the user configured it explicitly.
  - The editor shows an unset host as "Local (default)" or "Server (default)".
  - The old first-connection dialog that asked "device or cloud" is removed. The dropdown makes the choice explicit, and the spec defines empty as Local.
- **I5 — Web clients.**
  - The browser has no local network. Its "Local" source keeps today's behaviour, which is the server relay or Server Sync, unchanged.
  - The browser can be a **requester only**: SSH and Telnet run E2E in the browser through A; RDP and VNC need the server-terminated desktop bridge.
  - The browser is never a target.
- **I6 — Device Name.**
  - A device-local display name, stored on the device.
  - It is reported as `device_activity.device_name` and inside the signed advert.
  - The enrollment name (`devices.name`, part of signed enrollment material) never changes. No server rename endpoint is added.
- **I7 — Auto Start and Background Service.**
  - Both are device-level settings, independent of Remote Access. Auto Start launches the app hidden (`--background`), so it **requires** Background Service. This keeps the existing MCP rule.
  - Turning either on never changes Remote Access.
  - Both move out of MCP. The MCP page keeps a status row that links to the new section.
- **I8 — Remote Session Sync.**
  - It governs both *reporting* session metadata and *accepting attach requests*.
  - Egress and console spawn need only Remote Access.
  - Turning Remote Access off also turns Session Sync off and stores it as off, so re-enabling Remote Access never silently resumes reporting.
- **I9 — Revoke Remote Access vs turning it off.**
  - "Revoke Remote Access" revokes every grant and closes every link and channel. Requesters must authenticate again, with the PIN if set. The switch stays on.
  - Turning Remote Access off does the same and also stops advertising and reporting.
- **I10 — PIN.**
  - A PIN is 6 to 32 characters after Unicode NFKC normalisation. The numeric keypad is the default input. Setting a PIN where every character is identical is refused.
  - Setting, changing, disabling or resetting the PIN revokes every grant.
- **I11 — "Local trusted authentication" for Reset PIN.**
  - The account password is verified **locally**, by unwrapping the account-key envelope on the device. This is the same check as unlocking the workspace, and the server is not asked.
  - On a device without a usable envelope, the user must sign in again first.
  - Reset also clears a hard lockout.
- **I12 — Authorization validity.** A grant lasts at most 8 h, and lapses after 30 min with no link. Grants live in memory only, on both sides, so restarting either app requires a new handshake.
- **I13 — The egress floor on the target client.**
  - A refuses non-unicast destinations (unspecified, multicast, broadcast), port 0, and the cloud metadata addresses (`169.254.169.254`, `100.100.100.200`, `fd00:ec2::254`, including IPv4-mapped forms).
  - A **allows** loopback and link-local destinations. Reaching services on A itself (local VNC or RDP, SSH to `127.0.0.1`) and LAN gear on link-local addresses is a primary use case. The requester is an authenticated device of the same account and, with a PIN, has proved knowledge of it.
  - The server's own fixed floor (`relay::is_forbidden_ip`) is unchanged and still applies to server-originated TCP.
  - There is no configurable policy, in keeping with the relay-no-policy decision.
- **I14 — Session metadata visible to the server.**
  - The server sees session id, protocol, kind, state, whether the session is attachable, viewer count, start time and the opaque `vault_id`/`host_id` record ids, which it already stores as ciphertext record heads.
  - Host labels, addresses and usernames are never reported. Requesters resolve `host_id` in their own vault.
- **I15 — Several windows on one device.**
  - Each app process is an *instance* with its own random `instance_id`.
  - One instance per device is the elected **primary**, through a cross-process lock. It advertises, serves egress and spawn requests, and keeps the device online.
  - Other instances open a control socket only while they host attachable sessions with Session Sync on, or while a remote-device UI is open. The idle device has one socket.
- **I16 — Conflicts on one session.**
  - The local user on A can always type.
  - At most one *remote* controller lease exists per session. Other remote viewers are view-only, and taking over requires an explicit choice.
  - The PTY size follows A's visible tab. While that tab is hidden, it follows the remote controller.
- **I17 — Ending sessions.**
  - Detaching never ends a session on A.
  - A session that C *spawned* on A ends when C explicitly closes its tab ("End on <device>").
  - If the link drops, the spawned session survives 30 min for reattachment. If A's user focuses it, it becomes an ordinary local tab.
- **I18 — The PIN method.**
  - SRP-6a: RFC 5054 2048-bit group, SHA-256, with an Argon2id-stretched password (64 MiB, 3 passes).
  - pointycastle 4.0.0 is already a dependency and ships SRP-6a. The installed sodium package exposes no ristretto255 or hash-to-curve, so CPace or SPAKE2 would need new crypto code.
  - The SRP session key is mixed into the link keys and the Finished MACs. A server that substitutes device keys (MITM) still has to guess the PIN online against A's lockout.
- **I19 — Key authenticity without a PIN.**
  - Device signing keys come from `GET /api/v1/devices` and are pinned trust-on-first-use per `device_id`; keys never change for a device id. A changed key fails closed with `PEER_KEY_CHANGED`.
  - Without a PIN, the first contact trusts the server's directory, as terminal collaboration does today. The PIN closes that gap.
- **I20 — Multi-node PostgreSQL.** v1 is single-process (the SQLite runtime). The PostgreSQL runtime does not advertise `remote_access` and keeps the routes fail-closed. §15 sketches the v2 path.
- **I21 — iOS** is a full requester. It is a target only while the app is in the foreground: the OS closes the socket in the background and the device shows as offline. Auto Start and Background Service are shown as unsupported.
- **I22 — Android Background Service.** It is the existing MCP foreground service, generalized into one "background agent" service. Its `specialUse` type carries the reasons `mcp` and `remote_access`. It is started at boot only when Auto Start and Background are both on, and it stops itself when there is no reason to stay.
- **I23 — macOS.**
  - Auto Start uses `SMAppService.mainApp` on macOS 13 and later, and a per-user LaunchAgent plist on macOS 12.
  - Background Service adds a menu-bar status item and keeps the app alive with no windows.
- **I24 — Live device list.**
  - "Dynamically update the client list" is met by `device.changed` push events on the control socket.
  - Only clients showing a remote-device UI (editor dropdown, remote devices page, settings) subscribe. Other clients read `GET /api/v1/remote/devices` once, when needed.
- **I25 — Frugality side effects.**
  - While a control socket is connected, the 15 s `PUT /api/v1/devices/activity` loop is suppressed; the server records activity from the control `hello`.
  - When the server advertises `remote_access_sync_hints`, the per-vault notification socket is folded into the control socket (Phase B).
- **I26 — CONSOLE in the Connection Source.** CONSOLE is not a host protocol, so it has no dropdown. Remote consoles start from "Remote devices → New console / Serial port" or from the Add menu's "Console on another device…". They always run on the device that owns the hardware.
- **I27 — Saving a host with an offline remote client** is allowed, with an inline warning. Connecting while the device is unavailable shows an explicit error naming the device and the reason. The app never falls back to Local or Server.
- **I28 — A host whose source names the current device** connects locally. That is the identity case, not a fallback: the manifest syncs to every device, including the source device itself.
- **I29 — MCP.**
  - MCP-driven connections follow host sources like any other connection.
  - PIN prompts are never answerable through MCP (`session_answer_prompt`).
  - The settings section is wrapped in `McpUiProtected`.
- **I30 — Platform notes for SFTP and SCP via Server.** Server Sync has no SFTP. With source Server, an SSH host's terminal uses Server Sync (when `cloud_ssh` is available) and its file tab uses the server relay. Both are "connections initiated from the server environment".

---

## 3. Roles and terms

| Term | Meaning |
|---|---|
| **Target (A)** | The device whose network, hardware or sessions are used. Remote Access must be on. |
| **Requester (C)** | The device whose user asks: any client of the same account, including Web. |
| **Instance** | One running app process on a device, identified by `instance_id`. |
| **Primary instance** | The instance holding the device's remote-access lock. It advertises and serves egress and spawn requests. |
| **Control socket** | `/remote/v1/control`: device registration, heartbeat, adverts, state, link offers, device events. |
| **Advert** | A target-signed statement: remote access on or off, session sync, PIN required, features. The server stores it, verifies it and routes on it, but cannot forge it. |
| **Link** | A pair of WebSockets (`/remote/v1/link`), requester side and target side, that the server joins by `link_id`. It multiplexes channels and is E2E encrypted after the handshake. |
| **Channel** | One stream inside a link (`channel_id`), with its own credit window. Kinds: `egress.tcp`, `attach.terminal`, `attach.desktop`, `attach.files`, `spawn.console`, `list.serial_ports`, `session.end`. |
| **Handshake** | Runs at the start of each link: signed ephemeral X25519, an optional SRP-6a PIN, and Finished MACs. |
| **Grant** | The authorization that results from a full handshake. A holds it with a TTL, C holds a resumption secret, and later links resume without the PIN. |
| **Server grant token** | A one-use token from A that lets the server open one server-terminated egress channel on behalf of C (I1). |
| **Terminator** | `device`: the link is E2E from C to A. `server`: the server is the requester endpoint, as for the guacd bridge, and frames are not E2E. |

---

## 4. Architecture

### 4.1 Overview

```
                    ┌────────────────────────── Server (single process, SQLite runtime) ──────────────────────────┐
                    │  Control plane  (remote_access::RemoteHub)                                                │
 C (requester) ─────┤   tickets · control WS · registry(device→instances) · adverts · offers · revocation bus    ├───── A (target)
   control WS*      │  State plane    (in-memory per-instance session metadata, device.changed fan-out)          │     control WS
                    │  Data plane     (remote_link::LinkRegistry)                                                │
   link WS ═════════╡   pairs requester/target link sockets · validates 14-byte headers · forwards opaque        ╞═════ link WS ──► target node
                    │   ciphertext with awaited writes · channel accounting · caps · guacd bridge (server term.)  │      (TCP / PTY / serial / session)
                    └────────────────────────────────────────────────────────────────────────────────────────────┘
  * requester control socket only while a remote-device UI is open (I24)
```

### 4.2 Control plane

- **Transport.** One WebSocket per instance (`/remote/v1/control`).
  - The ticket comes from `POST /api/v1/remote/control-tickets`: one use, 30 s, stored as a hash in memory, sent in the first frame and never in a URL.
  - The socket binds to the **login session** (`session_id`), not to the access token, so it survives access-token refresh (unlike notifications).
- **Session revalidation.** One batched sweeper runs every 2 s over every bound session: `SELECT … FROM sessions JOIN users JOIN devices WHERE session_id IN (…)`. It checks the session is not revoked, refresh has not expired, and the user and device are active.
  - Invalid sessions get `RevocationEvent::SessionInvalid`, and their control and link sockets close within 3 s.
  - The cost is one read query per 2 s for the whole instance, not one per socket.
- **Heartbeat.** The server sends a WebSocket Ping every 40 s. With no Pong or other frame for 100 s, the server closes with `4408`. A client that receives nothing, Pings included, for 100 s reconnects.
- **Reconnect.** Full-jitter backoff `1 + rand(min(60, 2^min(n,6)))` s. On a connectivity change it reconnects immediately. A `4401` close refreshes the session first, through the existing `_refreshSessionForSyncHint` path.
- **Authorization.**
  - Every request is scoped to the user taken from the token; device ids from another account return a uniform 404.
  - A target is accepting only when its latest advert says `remote_access: true` **and** its primary instance has sent that advert on its *current* connection. This avoids stale enabled states after a reconnect.
  - The server never sends a frame that changes device settings, and a client ignores unknown frame types.

### 4.3 State plane

- **Adverts.**
  - Sent when the primary connects and whenever a value in the advert changes.
  - Signed with Ed25519 over JCS with a domain prefix. The server verifies against `devices.signing_public_key`.
  - `seq` is strictly increasing. The latest advert is persisted in `remote_access_devices`, so offline devices still appear with their last state.
- **Session state.**
  - On connect the instance sends `state.snapshot`. Afterwards it sends `state.update` deltas, coalesced over 250 ms, and only while Session Sync is on.
  - The server keeps the state in memory only. Restarting the server or reconnecting a client simply triggers a new snapshot.
  - Limits: 64 sessions per instance, 128 per device, 32 KiB per frame.
- **Fan-out.** `device.changed` goes to subscribed control sockets of the same user only. It is debounced to 250 ms and at most 4 per second per device. There is no polling anywhere in the state plane.

### 4.4 Data plane

- **Link lifecycle.**
  - Requested with `POST /api/v1/remote/links`, which is idempotent by `request_id`.
  - The server checks the account, loops, online status, accepting status and caps. It returns the requester ticket and pushes `link.offer`, with the target ticket, to the chosen target instance.
  - Both sides connect `/remote/v1/link` within 20 s and the server pairs them.
- **Framing.** Binary frames with a 14-byte cleartext header (version, type, channel id, sequence) and an AEAD body. The server enforces:
  - header sanity and the per-direction sequence;
  - channel state (OPEN only from the requester; ACCEPT and REJECT only from the target);
  - at most 16 open channels, the size cap, the lifetime and the byte cap.
  It never sees plaintext on device-terminated links.
- **Forwarding.** Two tasks per link, one per direction. Each reads a frame from one socket and awaits the write to the other, with a 30 s write timeout. There is no queue beyond the frame in flight, so TCP backpressure propagates end to end.
- **Fairness and flow control.**
  - Credits are per channel and end to end (§8.3), so one stalled channel cannot block the others in its link.
  - The server holds no per-channel buffers.
- **Teardown.**
  - A link closes when it has had no open channel for 15 s (client linger) or 120 s (server-enforced).
  - It also closes on a lifetime of 24 h, a byte cap of 16 GiB, revocation, or either socket closing.
  - Either side closing tears down the pair immediately.

### 4.5 Component map

**Server (Rust).**

| Module | Slice | Contents |
|---|---|---|
| `src/remote_contracts.rs` | S1, S2 (identical copy) | Shared types and the `TargetRouter` trait (§21.1). |
| `src/remote_access/` | S1 | `mod.rs`, `config.rs`, `registry.rs` (`RemoteHub`), `tickets.rs`, `control.rs` (WS), `advert.rs`, `state.rs`, `api.rs` (REST), `sweeper.rs`, `audit.rs`, `limits.rs`, `sync_watch.rs` (Phase B). |
| `src/remote_link/` | S2 | `mod.rs` (`LinkRegistry`), `api.rs` (links and desktop-ticket REST), `frame.rs` (header codec and channel state machine), `pump.rs`, `desktop_bridge.rs`, `limits.rs`. |
| `migrations/0062_remote_access.sql` | S1 | The `remote_access_devices` table. |

These existing server modules are reused rather than duplicated:

| Existing piece | Reused for |
|---|---|
| `notifications` | Ticket, first-frame, Origin and bounded-send patterns. |
| `relay` | `relay_io_with_guards` write-timeout discipline and `is_forbidden_ip` (unchanged). |
| `collaboration` | The `ConnectionRef` with mpsc plus watch close. |
| `share_guest::pump` | Awaited-write pumping. |
| `desktop::handshake` | The guacd connect, called with the bridge listener address. |
| `audit::record_account_event_tx` | Audit records. |
| `cloud::RateLimiter` | In-memory sliding-window limits. |

**Client (Dart).** All new code lives under `apps/client/lib/remote_access/`, except where a seam already exists.

| Path | Slice | Contents |
|---|---|---|
| `remote_access/contracts.dart` | all client slices (identical copy) | §21.2 |
| `domain/connection_source.dart` | C3, C7 (identical copy) | §21.3 |
| `remote_access/crypto/*`, `remote_access/pin/*` | C1 | Handshake, SRP, key schedule, frame cipher, grant book, peer key pins, PIN store and lockout. |
| `remote_access/core/*` | C2 | `RemoteAccessController`, control client, link pool and multiplexer, directory, settings store, owner election, API wrapper, error strings. |
| `remote_access/egress/*` | C3 | `RemoteEgressSocket` (an `SSHSocket`), target egress handler, loopback bridge. Routing lives in the openers. |
| `remote_access/attach/*` | C4, C5 | Session reporter, terminal, files and console handlers and clients (C4); desktop attach (C5). |
| `ui/remote_access_*.dart` | C6 | Settings section, PIN dialogs, requester PIN prompt, active sessions view. |
| `ui/connection_source_field.dart`, `ui/remote_devices_page.dart` | C7 | Source dropdown and the remote devices and sessions browser. |
| `platform/app_background*.dart` + native code | C8 | App-level background and auto start; tray and status item; Android background agent and boot receiver. |

These existing client seams are reused rather than duplicated:

| Seam | Used for |
|---|---|
| `SshService(directSocketConnector:)`, with `connectRelaySocket` as the pattern | SSH egress. |
| `RelayTelnetChannel(SSHSocket)` | Telnet egress. |
| `RfbConnection` (one new socket-factory parameter) | VNC egress. |
| `DesktopSession` jump-host loopback tunnel plus `ssh_tunnel_port` (generalized to "route tunnel") | RDP egress. |
| `MirroredTerminal` (history, sequence and `mirroredOutput`) plus `sendTerminalInputFor`/`resizeTerminalFor` | Terminal attach. |
| `MovedTerminalConsole`-style `LocalConsole` adapter (detach-only) | Attached views on C. |
| `DesktopSession.frameUpdates` and `send` | Desktop attach. |
| `SshConnection.client.subsystem('sftp')` / `execute('scp …')` | Files attach. |
| `LoginItem`, `--background`, `resident_beacon`, `McpBackgroundHost` (generalized) | Auto start and background. |
| `McpForegroundService` (generalized) | Android background agent. |
| `ProcessFileLock` and the MCP `owner.lock` election pattern | Primary instance election. |
| `SyncHintSocket` seam | Phase B sync hints over the control socket. |
| `terminal_collaboration_crypto.dart` conventions | Reused, not called. |

---

## 5. Identifiers

| Id | Format | Allocated by | Scope / uniqueness | Visible to server |
|---|---|---|---|---|
| `account_id` / `user_id` | existing UUID | server | global | yes |
| `device_id` | existing UUID (`devices`) | enrollment | global; authenticated from the token, never caller-supplied for "self" | yes |
| `instance_id` | 16 random bytes, b64url (22 chars) | client, per process start | per device; a reconnect with the same id replaces the older socket (`4409`) | yes |
| `connection_id` | UUID v4 | server | per control socket | yes |
| `request_id` | UUID v4 | client | per HTTP link request; idempotent for 60 s per user | yes |
| `session_id` | UUID v4 (= A's tab id) | target | per device; the global reference is `(device_id, session_id)` | yes (opaque) |
| `link_id` | UUID v4 | server | global; bound into the key schedule and the AAD | yes |
| `channel_id` | u32, odd, requester-allocated, 1..2^31−1, never reused within a link; `0` = link scope | requester | per link | yes (header) |
| `grant_id` | 16 random bytes, b64url | target | per target device; in memory | yes (inside `client_hello` on resume, which is opaque) |
| `server grant token` | 32 random bytes, b64url (43 chars) | target | one use, 60 s | yes, by design (the server presents it) |
| tickets | 32 random bytes, b64url (43 chars) | server | one use, 30 s, stored only as SHA-256 | sent in the first frame or `link.offer` only |

---

## 6. Trust model

| Path | Server sees | A sees | Notes |
|---|---|---|---|
| C → A egress (SSH, SFTP, SCP) | link metadata, sizes and timing | TCP ciphertext of SSH | SSH is E2E between C and the target. A learns the destination host and port, which is necessary. |
| C → A egress (Telnet, VNC) | link metadata | plaintext Telnet or RFB bytes | Telnet and RFB have no encryption of their own. A is the user's own device. The server sees nothing (E2E link). |
| C → A egress (RDP, native engine) | link metadata | TLS ciphertext | The engine pins the certificate on C. |
| C attaches to an A session | link metadata | everything; it is A's session | E2E between C and A. |
| Server source (relay, cloud SSH, desktop gateway) | relay: SSH ciphertext. Cloud SSH and guacd: **plaintext and credentials**. | n/a | Existing, labelled behaviour. |
| Server-terminated via A (guacd bridge) | **plaintext and credentials**, as with the Server source | TCP to the target | Labelled "via Server". Needs a server grant token from A (I1). |
| Directory keys | serves them | — | TOFU pinned per `device_id` (I19). With a PIN, a MITM needs the PIN. |

**Attackers considered.**

- **Malicious or compromised server.**
  - It cannot open channels without a handshake that A verifies.
  - It cannot learn the PIN: SRP-6a means an impostor gets one online guess per attempt, and A's lockout limits those.
  - It cannot read device-terminated data.
  - It *can* deny service, drop links, observe metadata, and substitute keys on the first contact of a device pair that has no PIN.
- **Another account.** Uniform 404s, no routes, and A checks the account id in `client_hello`.
- **A stolen requester device of the same account.** Revoking the device on the Devices page revokes its sessions. The server closes its links within 3 s and sends `peer.revoked` to targets, which drop its grants. Without the PIN it gets nowhere on PIN-protected targets.
- **Network attacker.** TLS on every hop, plus E2E for device-terminated links.
- **Local attacker on A.** Out of scope beyond file permissions: the PIN record is a 0600 file. Its contents are an SRP verifier, an Argon2id-stretched secret.

---

## 7. Lifecycles

All diagrams use `→` for the direction of a message, with `==` for a WebSocket and `--` for HTTP. On the server side, `R` is the registry (S1) and `L` the link registry (S2).

### 7.1 Device online, heartbeat, reconnect, offline

```
A (primary instance)                         Server                                   C (devices UI open)
 | -- POST /api/v1/remote/control-tickets {instance_id} -->|  rate-limit; ticket(32B) → sha256 in memory, ttl 30 s
 | <-- 201 {ticket, expires_at, connect_path} -------------|
 | == WSS /remote/v1/control  (Origin: exact or absent) ==>|  semaphore(512), per-user 32, per-device 8
 | == hello{v:1,ticket,instance_id,primary:true,roles,client} =>| consume ticket (one use) → bind session_id
 | <= welcome{connection_id,heartbeat_seconds:40,limits} ===|  R.insert(device, instance); device online
 |                                                          |  device_activity upsert(platform,name)  (replaces 15 s PUT)
 | == advertise{advert(seq=n+1),signature} ================>|  verify Ed25519+JCS, seq>stored, skew ≤ 10 min
 | <= ack ==================================================|  UPSERT remote_access_devices; accepting=true
 |                                                          | == device.changed{device} ==========================>|
 | == state.snapshot{sessions} (only if session_sync) =====>|  store in memory; debounce 250 ms
 |                                                          | == device.changed ==================================>|
 |     … idle: server Ping every 40 s, client auto-Pong; no application frames …
 |  (network lost)                                          |  no Pong for 100 s → close 4408; R.remove(instance)
 |                                                          |  last instance gone → online=false, last_online_at=now
 |                                                          | == device.changed{online:false} ====================>|
 | reconnect: backoff 1+rand(min(60,2^n)) s; new ticket; hello; advertise; snapshot
```

- Duplicate `instance_id`: the new socket wins and the old one is closed with `4409 REPLACED`.
- Secondary instances connect with `primary: false`. They never advertise, but they report sessions. The device is accepting while the primary's current-connection advert allows it.
- If the primary exits, a secondary takes the lock within 15 s (lock attempts every 15 s while Remote Access is on), connects as primary and advertises.

### 7.2 Enabling Remote Access

```
User on A: Settings › Remote Access ON
 A: settings.remote_access=true (device-local file, scoped to server+account) — Auto Start untouched
 A: if PIN off → Set-PIN dialog (Skip allowed; warning row remains while PIN off)
 A: elect primary (file lock) → control socket (7.1) → advertise{remote_access:true, pin_required, features}
 Server: audit remote_access.advert_updated; device.changed to subscribers
 C: dropdown/remote devices list shows A "Online"
```

### 7.3 Disabling Remote Access: immediate revocation

```
User on A: Remote Access OFF (any window of A)
 A (every instance, synchronously before any network await):
   accepting=false → decline any pending offer; abort in-flight handshakes
   for each inbound link: send LINK_CLOSE{code:REMOTE_ACCESS_OFF} → close WS 4403
   grants.revokeAll(); serverGrantTokens.clear()
   attach/spawn channels closed; spawned sessions stay as ordinary local tabs
   settings.remote_access=false, session_sync=false (persisted; other instances see the file change ≤1 s)
 A → Server (if online): advertise{remote_access:false} ; state.clear
 Server: accepting=false; RevocationEvent::TargetDisabled(A) → L closes any remaining link with A as target (4403) ≤1 s
         persist advert; device.changed → subscribers; audit remote_access.advert_updated
 A: control socket closed unless another role needs it (requester UI open)
 C: link closed 4403 / LINK_CLOSE REMOTE_ACCESS_OFF → tab shows "Remote access was turned off on <A>"; no fallback
 Offline case: local enforcement is immediate; the next connection sends the disabled advert before anything else,
               and the server treats a new connection as non-accepting until an advert arrives.
```

### 7.4 State reporting

```
A tab opens/changes/closes ─► SessionReporter (C4) collects RemoteSessionInfo for tabs whose transport this
                              process owns (not moved mirrors, not remote-attached views, not local-profile)
                           ─► coalesce 250 ms ─► state.update{upsert[],remove[]} (only if RA on && Session Sync on)
Server: merge per instance; device.changed (debounced) only to subscribed sockets of the same user
C (subscribed): RemoteDirectory updates the dropdown / remote devices page
Session Sync OFF → state.clear; attach channels closed (code FEATURE_OFF); egress unaffected
```

### 7.5 Link establishment and handshake

```
C                                 Server                                        A (target instance)
 -- POST /api/v1/remote/links {target_device_id, target_instance_id?, request_id} ->
    checks: same user (else 404) · target≠self (409 REMOTE_LOOP) · online (409 REMOTE_TARGET_OFFLINE)
            accepting (409 REMOTE_ACCESS_OFF) · instance exists (409 REMOTE_INSTANCE_GONE) · caps (429)
 <- 201 {link_id, ticket, connect_path, target{device_id,instance_id}, expires_at}
                                  == link.offer{link_id, ticket_t, requester{C}, terminator:device} ==> (A: RA on? else link.decline)
 == WSS /remote/v1/link {type:link,ticket} ==>        <== WSS /remote/v1/link {type:link,ticket_t} ==
 <= linked{link_id,role:requester,peer:A} ==          == linked{link_id,role:target,peer:C} =>
 HELLO client_hello{mode:full|resume, eph_C, nonce_C, ids, sig_C} ───────────────────────► verify sig_C with C's pinned
                                                                                            directory key; account; link_id;
                                                                                            C == linked.peer; rate limits
 ◄─────────────────────── HELLO target_hello{eph_A, nonce_A, ch, auth, [pin{argon,srp salt,B}], sig_A}
 verify sig_A (pinned A key)
 [auth=pin] prompt PIN (pane-scoped) → Argon2id → SRP
 HELLO pin_proof{A, M1} ─────────────────────────────────────────────────────────────────► verify M1; on failure: counters,
                                                                                            reject{PIN_INVALID|PIN_LOCKED,…}
 ◄─────────────────────────────────────────────────────────────── HELLO pin_ok{M2}
 verify M2
 HELLO finished{mac_r} ──────────────────────────────────────────────────────────────────► verify
 ◄─────────────────────────────────────────────────────────────── HELLO finished{mac_t}
 ◄──────────────────────────────────── CTRL ch0 (AEAD) {t:grant, grant_id, expires_at, idle_ttl}   (full mode only)
 link ready — OPEN/ACCEPT/DATA/WINDOW/CLOSE all AEAD-sealed
```

- **Resume.** `client_hello{mode: resume, grant_id}`. A checks that the grant exists, is bound to this requester device, and is not expired or revoked.
  - On success, A answers `target_hello{auth: resume}`. Fresh ephemeral keys and the grant secret together derive new link keys, with no PIN.
  - Otherwise A sends `reject{GRANT_UNKNOWN}` and C sends a full `client_hello` on the same link.
  - A link allows at most 3 `client_hello` messages.
- **Timeout.** A handshake must finish within 120 s, which leaves time for PIN entry. Otherwise A closes with `4408`.

### 7.6 Client C opens a NEW connection via Client A (egress)

```
C: user connects host H (source = device:A)
 C: H.source.deviceId == self? → local (I28)
 C: directory.availability(A) ∉ {available} → explicit error, no connection (I27)
 C: LinkPool.get(A, primary)  → reuse an authenticated link or run 7.5 (PIN prompt inside H's pane)
 C ─ OPEN ch=2k+1 {kind:egress.tcp, host, port, protocol:"ssh", window:1 MiB} ─► A
 A: handler egress.tcp: RA on? grant valid? channels ≤ caps? resolve host on A (5 s) → floor (I13) on every
    address tried → TCP connect (15 s, TCP_NODELAY)
 A ─ ACCEPT {window:1 MiB, address} ─► C        (or REJECT {code: TARGET_FORBIDDEN|DNS_FAILED|TARGET_UNREACHABLE|…})
 C: RemoteEgressSocket(channel) is an SSHSocket → SshService(directSocketConnector) → SSH handshake E2E with
    target; host-key verification, credentials, jump chain (hop 0 only), port forwards and SFTP all stay on C
 bytes: DATA both ways with credits; A pauses the TCP read when C's credit is 0; A grants credit after flush
 C closes tab → SSH close → CLOSE ch ─► A closes TCP → CLOSE ack; link lingers 15 s, then LINK_CLOSE
 A: the channel appears in Active Remote Sessions ("SSH egress to H:22 from <C>") while open
```

Per protocol:

| Protocol | How C runs it over the egress channel |
|---|---|
| Telnet | `TelnetSession.attach(RelayTelnetChannel(RemoteEgressSocket))`. |
| VNC | `RfbConnection.connect(..., socket: () => RemoteEgressSocket)`. |
| RDP | A loopback listener on C (`127.0.0.1:0`, exactly one accept) bridged to the egress channel, with `ssh_tunnel_port=<port>` in the engine config. This needs `RdpFeatures.sshTunnel`, otherwise the error is `desktopJumpUpdateEngine`. The RDP certificate pin still uses the real host name. |
| SFTP / SCP | The file tab opens its own SSH connection over a new egress channel, or reuses C's SSH tab connection. |

### 7.7 C starts a console or serial session on A

```
C: Remote devices › A › "New console" | "Serial port…" (ports from OPEN list.serial_ports)
 C ─ OPEN {kind:spawn.console, shell:true | serial:{port,baud}, columns, rows, window} ─► A
 A: RA on, grant valid, feature console/serial, ≤8 spawned sessions; opens the tab via openConsoleTab(userStarted:false)
    tagged spawned_by=C (visible on A, with a "remote" badge); serial port busy → REJECT SERIAL_BUSY
 A ─ ACCEPT {session_id, columns, rows, history_bytes:0, controller:"you"} ─► C   (then behaves as attach.terminal, 7.8)
 C closes tab explicitly → OPEN {kind:session.end, session_id} → A closes the spawned tab
 link lost → spawned session kept 30 min detached; A's user focusing it converts it to a normal local tab
```

### 7.8 C attaches to an EXISTING session on A, and detach

```
C: Remote devices › A › session S (from state) › View | Control
 C: LinkPool.get(A, instance=S.instance_id)
 C ─ OPEN {kind:attach.terminal, session_id:S, mode:"view"|"control", columns, rows, window:256 KiB, encoding} ─► A
 A: RA on, Session Sync on (else REJECT FEATURE_OFF), S attachable and owned by this instance, ≤4 viewers;
    duplicate attach from the same requester device → the older channel gets CLOSE{replaced}
    subscribe to tab.terminal.mirroredOutput FIRST, then snapshot history+sequence (no gap)
 A ─ ACCEPT {columns, rows, history_bytes, sequence, controller} ─► C
 A ─ DATA history chunks … CTRL {t:live, sequence} … DATA live output …
 control: C ─ CTRL {t:control, action:request, takeover:false}; A grants if no remote controller, else denied
          (C may ask takeover:true after user confirmation; the previous controller gets {state:revoked})
 input:   C ─ DATA bytes (only while holding the lease) → A sendTerminalInputFor(S, text)
 resize:  authoritative size = A's visible tab; while hidden, the remote controller's CTRL resize applies
 detach:  C closes the attached tab → CLOSE ch → A unsubscribes. A's session is NEVER closed by detach,
          link loss, revocation or Remote Access off. Asserted by tests (§23).
 S ends on A → CTRL {t:ended} + CLOSE to every viewer; C shows "Session ended on <A>"
```

- **Desktop attach** (`attach.desktop`) works the same way. A subscribes to `frameUpdates`, re-encodes dirty rectangles (§9), and relays input only from the lease holder.
- **Files attach** (`attach.files`) opens a new `sftp` subsystem or `scp` exec channel on S's `SshConnection.client`. Closing it never affects S.

### 7.9 Server-origin connections

**(a) Connection Source = Server.** This is existing infrastructure, now explicit per host.

| Protocol | Server source mechanism | Capability |
|---|---|---|
| SSH terminal | Server Sync: `cloud_ssh`, a server-held PTY that receives credentials | `cloud_ssh` |
| SSH without `cloud_ssh`, and SFTP/SCP | relay (`/relay/v1/connect`); SSH stays E2E and the server dials TCP | `relay` |
| Telnet | relay | `relay` |
| RDP / VNC | server guacd (`/desktop/v1/connect`); credentials pass through the server | `server_desktop` (new string for an existing path) |

**(b) A server-side engine through remote client A.** This is the guacd bridge, used by Web and by Linux without the RDP engine.

```
C (browser)                         Server                                          A
 (link C↔A authenticated, 7.5, PIN if set)
 C ─ CTRL ch0 {t:server_grant.request, protocol:"rdp", host, port} ─────────────────► A checks floor; stores
 ◄──────────────────────────────────────────────────────────── CTRL {t:server_grant, token, expires_at}  (one use, 60 s)
 -- POST /api/v1/remote/desktop-tickets {target_device_id, target_instance_id?, server_grant:token, protocol} ->
 <- 201 {ticket, connect_path:"/remote/v1/desktop", expires_at}
 == WSS /remote/v1/desktop: frame1=ticket, frame2=DesktopHello{protocol, certificate_sha256?, username, password, w, h}
                                    L: server-terminated link: link.offer{terminator:server, requester{kind:server, on behalf of C}}
                                    == link (target side) ◄── A connects
                                    HELLO server_open{token, on_behalf_of:C} ─────────► A: token valid, one use,
                                                                                        issued to a grant of C
                                    ◄────────────────────────────────────────────────── HELLO server_ok
                                    OPEN ch1 {kind:egress.tcp} (plaintext; target from token) → A dials → ACCEPT
                                    bind one-shot listener on the local IP used to reach guacd, port 0;
                                    desktop::handshake(guacd, hello, listener_ip, listener_port)
                                    accept exactly one TCP connection from guacd's IP within 10 s → pump ⇄ ch1
 ◄═══ Guacamole stream (as /desktop/v1/connect) ═══
 A: Active Remote Sessions shows "RDP via Server for <C>"; Remote Access off / revoke closes it ≤3 s
```

### 7.10 PIN set, change, reset and disable

All PIN operations happen on A, in the UI, and never touch the network. Each one revokes every grant.

```
Set (PIN Protection ON): dialog "New PIN" ×2 (PasswordField, numeric keyboard) → validate (I10)
   argon_salt=rand16, srp_salt=rand32; P = b64u(Argon2id(NFKC(pin), argon_salt, ops 3, mem 64 MiB, 32 B))
   x = SRP6Util.calculateX(SHA-256, N, srp_salt, I, P); v = g^x mod N
   write remote-pin-v1.json {enabled, srp_salt, verifier, argon_salt, ops, mem, failures:0, ...} atomically,
   0600, under the process lock → grants.revokeAll() → advertise{pin_required:true}
Change: "Current PIN" verified locally (counts toward lockout) → "New PIN" ×2 → as Set → revokeAll
Disable: current PIN (local verify) OR account password (local verify, I11) → record {enabled:false}, verifier wiped
   → revokeAll → advertise{pin_required:false}
Reset (forgot PIN / hard lock): account password verified locally (I11) → wipe verifier + counters → revokeAll
   → optional "New PIN" dialog (skippable → PIN off) → advertise
The server is never contacted for any PIN operation; it only receives the next advert (pin_required flag).
```

### 7.11 Lockout and backoff (enforced on A, persisted)

| Consecutive failures | Effect |
|---|---|
| 1–4 | Rejected immediately (`PIN_INVALID`, `attempts_left` before backoff). |
| 5th and later | Locked for `30 s × 2^(n−5)`, capped at 60 min (`PIN_LOCKED`, `retry_after`). Handshakes during the lock are rejected *before* SRP, so they do not count. |
| 20 consecutive, or 50 within a rolling 24 h | **Hard lock** (`PIN_HARD_LOCKED`). Only a local Reset PIN on A clears it. The advert carries `pin_locked: true`, and requesters show "PIN locked on <A>". |

- A success resets the consecutive counter.
- The counters live in the PIN record, written atomically under the process lock, so they survive restarts.
- Rate limits on A independent of the PIN:
  - at most 10 concurrent handshakes;
  - at most 30 handshakes per minute in total;
  - at most 10 per minute per requester device.
- The server adds coarse limits: link creation at 30 per minute per user and 10 per minute per pair.
- Every lock and hard lock shows an AppNotice on A ("Several wrong PIN attempts from <device>").

### 7.12 Grant TTL and revocation

- A grant has an absolute lifetime of 8 h and an idle lifetime of 30 min (no open link). A holds at most 32 grants and evicts the oldest idle one first.
- A grant is revoked by:
  - Settings › Active Remote Sessions › Revoke (one grant);
  - Revoke Remote Access (all grants);
  - Remote Access off;
  - any PIN state change;
  - `peer.revoked{device_id}` from the server (requester device revoked or signed out): drop that device's grants;
  - expiry.
- On revocation, A closes every link of the grant (`LINK_CLOSE GRANT_REVOKED`, then WebSocket `4403`), and later resumes fail with `GRANT_UNKNOWN`.
- C keeps its resumption secrets in memory only, and drops them on sign-out, on `GRANT_UNKNOWN`, or on expiry.

---

## 8. Data plane mechanics

### 8.1 Framing and multiplexing

- One link multiplexes up to 16 channels.
- Requesters allocate odd channel ids. The ids are visible to the server, so it can do accounting, caps and teardown without seeing contents.
- The frame types are HELLO, OPEN, ACCEPT, REJECT, DATA, WINDOW, CLOSE, CTRL, PING, PONG and LINK_CLOSE. The exact layout is in the protocol document, §8.
- `LinkPool` on C keeps at most one link per target instance per process, and reuses it for every channel to that instance.
- The server allows 4 concurrent links per (requester device, target device, terminator), which covers several windows on C.

### 8.2 End-to-end encryption and replay protection

- **Keys.** After the handshake each direction has its own key and a 16-byte IV prefix, derived with HKDF from the master secret and salted with the `link_id`.
- **Cipher.** XChaCha20-Poly1305-IETF from sodium. The nonce is `iv_dir || seq_be64`. The AAD is `"ARL1" || link_id(16) || header(14)`.
- **Ordering and replay.** `seq` starts at 0 per direction per link, counts every binary frame including HELLO, and must be exactly the previous value plus 1.
  - Any gap, duplicate, reorder or failed tag is fatal: `LINK_CLOSE`, then close `4400`.
  - The server also checks seq continuity, which stops a misbehaving client early, but it cannot forge frames.
  - Because keys are per link and fresh ephemeral keys are mixed in on resume, a recorded link can never be replayed into a new one.
- **Server-terminated links** have no E2E encryption: the server is the endpoint. The same header and sequence rules apply.

### 8.3 Flow control and backpressure

- **Credits.** Each channel has a per-direction receive window, announced in OPEN and ACCEPT:

  | Channel kind | Window |
  |---|---|
  | terminal | 256 KiB |
  | egress | 1 MiB |
  | files | 1 MiB |
  | desktop | 4 MiB |

  A sender may have at most `window` bytes of DATA payload unacknowledged. The receiver returns credit with WINDOW frames once data has been *consumed*: written to the TCP socket and flushed on A, or read by the stream subscriber on C. Exceeding the credit resets the channel with `PROTOCOL_ERROR`.
- **Egress on A.** When credit runs out, A pauses its TCP read subscription. TCP backpressure then reaches the target.
- **Terminal output on A.** It never blocks A's session. When a viewer's credit is exhausted, A buffers up to 512 KiB for that viewer. Beyond that the viewer is closed with `SLOW_CONSUMER`, and C can reattach and get a fresh snapshot. This is the live-window broker discipline.
- **Desktop on A.** Latest-wins: dirty regions are merged while waiting, and there are at most 2 unacknowledged frames.
- **Server.** Writes are awaited, one frame is in flight per direction, the write timeout is 30 s, and there is no per-link queue. A stalled reader stalls its writer's socket, never the server's memory.

### 8.4 Conflict handling

| Situation | Rule |
|---|---|
| Terminal input | A's local keyboard is always live. At most one remote controller lease per session. A `takeover` request needs explicit user confirmation on C, and the previous holder is notified. |
| Terminal size | It follows A's visible tab. When A's tab is hidden, it follows the remote controller. Viewers render at the authoritative size. |
| Desktop input | Same lease as terminals. Remote resolution changes are not allowed, because A's view owns the size. |
| Two requesters spawning on the same serial port | The second gets `SERIAL_BUSY` and the UI offers to attach to the existing session. |
| Duplicate attach from the same requester device | The newer channel replaces the older (`CLOSE{replaced}`). |
| Settings change during use | Applied immediately (§7.3, §7.4, §7.10). |
| Files | No locking. SFTP operations are atomic per request, and the existing `renameNoReplace` semantics prevent clobbering. |

### 8.5 Loop and duplicate-route prevention

- The server rejects requester == target with `409 REMOTE_LOOP`. C treats `device:<self>` as Local (I28).
- The egress handler on A **never** looks at host connection sources. It dials directly, never chains through another device or the server, and never opens a link itself.
- Remote-attached views and moved-window mirrors are never reported or attachable, so the attach depth is 1 and attach rings are impossible.
- An idempotent `request_id` and the 4-links-per-pair cap stop duplicate links. `LinkPool` reuses links.
- A duplicate control instance replaces the older one (`4409`).
- No frame carries a forwarding address. The topology is always requester ⇄ server ⇄ target.

### 8.6 Timeouts and resource recycling

| Phase | Timeout |
|---|---|
| Control first frame | 10 s |
| Link pairing | 20 s |
| Handshake | 120 s |
| Egress DNS | 5 s |
| Egress connect | 15 s |
| Bridge accept | 10 s |
| Link with no channels | 15 s (client linger) / 120 s (server) |
| Link lifetime | 24 h |
| Grant idle | 30 min |
| Spawned session detached | 30 min |

- Every channel, link or control close releases its semaphore permits, counters and subscriptions in `Drop` guards on the server and in `finally` blocks on the client.
- Nothing remote-related is persisted on the server except the advert row and audit events.

---

## 9. Per-protocol adapters

| Protocol | New connection via A (requester C) | Target-side handler (A) | Attach to A's session | Server source |
|---|---|---|---|---|
| SSH | `RemoteEgressSocket` as `SshService(directSocketConnector)`; jump hop 0 only | `egress.tcp` | `attach.terminal` via `MirroredTerminal` + `sendTerminalInputFor`/`resizeTerminalFor` | Server Sync (`cloud_ssh`) / relay |
| SFTP | SFTP over SSH over egress | `egress.tcp` | `attach.files{subsystem:sftp}`: `client.subsystem('sftp')` bridged; C runs `SftpClient.overStream` (new constructor in the local dartssh2 fork) | relay |
| SCP | `scp -t/-f` exec over SSH over egress | `egress.tcp` | `attach.files{subsystem:scp, command}`: `client.execute(...)` bridged | relay |
| TELNET | `RelayTelnetChannel(RemoteEgressSocket)` | `egress.tcp` | `attach.terminal` | relay |
| CONSOLE (shell) | `spawn.console{shell}` (A runs the PTY) | `spawn.console` (Windows, Linux, macOS) | `attach.terminal` | n/a |
| CONSOLE (serial) | `spawn.console{serial}`; ports from `list.serial_ports` | `spawn.console`: Windows COM, macOS `/dev/cu.*`, **Linux `/dev/tty{S,USB,ACM,AMA}*`, `/dev/serial/by-id/*`, `/dev/pts/*` (new)**, Android USB | `attach.terminal{encoding:raw}`: byte-exact through the new `LocalConsoleRawBytes` | n/a |
| VNC | `RfbConnection` with a socket factory | `egress.tcp` | `attach.desktop` | server guacd |
| RDP | Loopback bridge plus `ssh_tunnel_port`. Web and Linux without the engine use the server-terminated bridge (7.9b) | `egress.tcp` | `attach.desktop` | server guacd |

**Terminal adapter on C.** `RemoteAttachedConsole implements LocalConsole`:

- `output` decodes DATA as UTF-8 (`allowMalformed`), or keeps the raw bytes for serial.
- `input` sends DATA, but only while C holds the lease. Otherwise input is dropped and the tab shows "View only".
- `resize` sends CTRL.
- `close()` only **detaches**, unlike `MovedTerminalConsole.close` (`requestUserClose`).

A normal tab hosts it, with `TerminalTabSession.remote = RemoteTabBinding{deviceId, sessionId, mode, spawned}`, a remote badge in the tab bar, and a menu with "Take control", "Release control" and "Detach", plus "End on <device>" when spawned.

**Desktop attach codec (C5).**

- A merges the dirty regions from `frameUpdates`, then for each region in each frame:
  1. crops it from the composed BGRA framebuffer;
  2. compresses it with zlib (`ZLibCodec(level: 1)`, `dart:io` on A);
  3. fragments it into payloads of at most 32 KiB;
  4. sends them, followed by a `frame_end` record.
- Throughput limits: at most `max_fps` frames per second (default 8, maximum 15) and at most 2 unacknowledged frames.
- On C, `RemoteMirroredDesktop` implements the same surface as `MirroredDesktopSession`, so `DesktopView` renders unchanged. Web decodes with `package:archive` `ZLibDecoder`, which is already a dependency.
- Input messages mirror the existing desktop-window broker messages (key, mouse, wheel, paste).

---

## 10. Account isolation and authorization checklist

**Server.**

- Every REST handler starts with `auth::authenticate`. Target lookup is `WHERE user_id = auth.user_id AND device_id = ? AND status = 'active'`; a miss is a uniform 404 `REMOTE_DEVICE_NOT_FOUND`.
- Link and desktop tickets are bound to `(user_id, device_id, session_id, role, link_id)`. Consuming a ticket rechecks that the session is active.
- `link.offer` is delivered only to control sockets whose bound user equals the link's user.
- `device.changed` reaches only sockets of the same user. `GET /remote/devices` returns only the caller's devices.
- `DELETE /remote/links/{id}` is allowed only for the link's participants, and returns 404 to everyone else.
- Adverts are accepted only from the device they name, signed with that device's key.

**Target (A).**

- `client_hello.account_id` must equal A's account.
- `requester_device_id` must equal `linked.peer.device_id`, must be active in `GET /api/v1/devices`, and its signature must verify with the TOFU-pinned key.
- `link_id` must match the link.
- Each OPEN is checked against Remote Access, the grant, the feature, Session Sync (for attach), caps and the floor.
- `server_open` tokens must be one use, unexpired, and issued to a grant whose requester is `on_behalf_of`.

**Requester (C).**

- The `target_hello` signature must verify with A's pinned key, `ch` must match, and `link_id` must match.
- Advert signatures are verified before showing `pin_required` or features.

---

## 11. Platforms: requester, target, auto start, background

| Platform | Requester | Target | Auto Start | Background Service |
|---|---|---|---|---|
| Windows | yes, every protocol | yes: egress, shell, COM serial, attach (terminal, desktop, files) | HKCU `Run` value `Atermius` → `--background` (existing `WindowsLoginItem`) | Tray plus hide-on-close (existing runner) |
| Linux | yes. RDP needs `ATERMIUS_RDP_LIBRARY`, otherwise the server bridge | yes: egress, shell, **serial (new)**, attach | XDG autostart `.desktop` → `--background` (existing) | StatusNotifierItem tray (existing) |
| macOS | yes | yes: egress, shell, `/dev/cu.*` serial, attach | **new**: `SMAppService.mainApp` (13 and later) or a LaunchAgent plist (12), through `atermius/login_item` | **new**: `NSStatusItem` menu (Open / Quit) and no termination after the last window closes |
| Android | yes | yes while the process lives: egress, USB serial, attach (no local shell) | **new**: `BOOT_COMPLETED` receiver → background agent FGS → cached `FlutterEngine` running `main(['--background'])` | **generalized** background agent foreground service (`specialUse`), started while Remote Access or MCP needs it |
| iOS | yes | foreground only; the device shows offline in the background | not supported (OS) | not supported (OS); the settings row shows "Only while Atermius is open" |
| Web | yes. SSH and Telnet run E2E in the browser; RDP and VNC need `remote_access_server_desktop`; terminal and desktop attach work | no (no raw TCP, PTY or background) | n/a | n/a |

**Background host (C8).**

- `AppBackgroundController` owns `app-background-v1.json` (`{background, auto_start}`), stored device-locally and never synced.
- Migration on the first read when the file is absent:
  - `background = mcp.enabled && mcp.resident`, so existing MCP users keep their tray;
  - `auto_start = mcp.startAtLogin`.
- `McpBackgroundHost` becomes `AppBackgroundHost` with the same runner bridge:
  - Hide-to-tray on close: `background && trayConfirmed`.
  - `--background` start stays hidden: `background && trayConfirmed`. Otherwise the window shows after 30 s, as today.
  - Tray strings become generic (`appTray*`).
- `McpService.resident` and `startAtLogin` delegate to the controller. The MCP page loses its two switches and gains a status row, "Background: On/Off › Remote Access & Security".
- Android: `BackgroundAgentService` (formerly `McpForegroundService`) is driven by Dart `BackgroundAgent.acquire(reason)` / `release(reason)`.
  - Its notification lists the active reasons. The notification's Stop action ends every reason for the current run only: MCP stops listening and remote access goes offline until the next launch. The stored settings are untouched.
  - `MainActivity.keepEngineOnBack` uses `BackgroundAgentLease.active()`.
- Boot: `BootReceiver` reads `SharedPreferences("atermius_background")`, which Dart mirrors whenever the settings change.
  - If `auto_start && background`, it starts the service with reason `boot`. The service creates and caches the engine, and Dart restores the stored session (native remembered key).
  - Remote Access starts if enabled. If no reason remains after 60 s, the service stops itself.

---

## 12. Settings › Remote Access & Security

Section id `remote-access`, icon `Icons.settings_remote_outlined`. It sits after `mcp` in the account settings and is wrapped in `McpUiProtected`. The page is plain: controls, status lines and one-line warnings only.

**Cards and items, in order:**

1. **Remote access**
   - Remote Access `[switch]`, with a status line: Online / Connecting / Offline (retrying) / Not available on this server / Not supported on this device / Only while Atermius is open (iOS, or Android without Background).
   - Warning line while on with PIN off: "PIN protection is off".
   - Remote Session Sync `[switch]`.
   - Device Name `[text field + Save]`.
2. **PIN**
   - PIN Protection `[switch]`, with status Off / On / Locked until hh:mm / Locked: reset required.
   - Change PIN `[button]`.
   - Reset PIN `[button]`.
3. **Sessions**
   - Active Remote Sessions `[list]`, one row per inbound link: requester device · channels (kind, protocol, host label resolved locally) · since · PIN-verified marker · `[Disconnect]` `[Revoke]`. The empty state reads "No remote sessions".
   - Revoke Remote Access `[button, destructive, confirm dialog]`.
4. **Startup**
   - Background Service `[switch]`.
   - Auto Start `[switch]`.

**Dependency rules.** The UI enforces them and the controller re-checks them, so MCP or scripts cannot bypass them.

| Item | Enabled when | Default | Side effects / invariants |
|---|---|---|---|
| Remote Access | account workspace; `remote_access` capability; platform can be a target (not Web) | off | ON: prompts to set a PIN (skippable). OFF: 7.3, and Session Sync is forced off. Never changed by Auto Start, Background, the server or MCP. |
| Remote Session Sync | Remote Access on | off | OFF: `state.clear` and attach channels closed. Cannot be on while Remote Access is off. |
| Auto Start | Background Service on and `autoStartSupported` | off | Never touches Remote Access. Turning Background off turns Auto Start off. |
| Background Service | `backgroundSupported` | off (migrated from MCP) | OFF: Auto Start off; Android releases the `remote_access` reason (Remote Access then works only while the app is open). |
| PIN Protection | account workspace (configurable even while Remote Access is off) | off | ON: set PIN. OFF: current PIN or account password. Revokes all grants; advert updated. |
| Change PIN | PIN on and not hard-locked | — | Current PIN, then new PIN twice. Revokes all grants. |
| Reset PIN | PIN on (including when locked) | — | Account password verified locally (I11). Wipes the verifier and counters, revokes all grants, then optionally sets a new PIN. |
| Active Remote Sessions | Remote Access on (otherwise the list is empty and hidden) | — | Disconnect closes one link. Revoke drops a grant and its links. |
| Revoke Remote Access | at least one grant or link exists | — | Revokes every grant and closes every link. Remote Access stays on. |
| Device Name | account workspace | OS hostname or model | 1–64 characters, no control characters. Reported in device activity and the next advert. Local only, never synced to other devices. |

- In local-profile settings, only the Startup card is shown (`remote-access` section with device-level items).
- iPhone navigator: bucket "Security", tint indigo, `iosValue` "On"/"Off" from Remote Access.
- Every dialog uses `showAppDialog`. PIN fields are plain `PasswordField`s with no `canReveal`. Notices use `AppNotices`.

---

## 13. Edit page: Connection Source

### 13.1 Model and compatibility (`domain/connection_source.dart`, §21.3)

- **New manifest key.** `connection_source` ∈ {`local`, `server`, `device:<uuid>`}. It is stored in the encrypted host manifest, synced, and field-merged; C7 adds it to `_hostEditorManifestEntries`.
- **Legacy key.** `ssh_connection_mode` ∈ {`cloud`, `device`} (SSH only).
- **Reading:**
  1. Parse `connection_source`.
  2. Compute the legacy projection of the parsed value: local → `device`, server → `cloud`, `device:X` → none.
  3. If the legacy key is present and differs from that projection, an older client edited it more recently, so the legacy value wins: `cloud` → Server, `device` → Local.
  4. If neither key is present, the source is unset.
- **Writing:**
  - Local or Server on SSH: write `connection_source` and the matching legacy key.
  - `device:X`: write `connection_source` and **remove** the legacy key, so older clients see "unset" and ask, never using cloud.
  - Unset: remove both keys.
  - Non-SSH hosts: write only `connection_source`.
- `HostRecord.prefersCloudSsh` stays as a derived getter (server → true, local → false, device → null), so older call sites keep compiling.

### 13.2 Dropdown behaviour

- **Where it appears.**
  - `DropdownButtonFormField` with key `${prefix}_connection_source`, which replaces `${prefix}_cloud_ssh`. On iPhone it is an `IosPickerRow`.
  - Shown for SSH, Telnet, RDP and VNC in account workspaces. Hidden in the local-profile editor.
- **Items:**
  - **Local**: always present. On Web it is labelled "Local (browser via server)" (I5).
  - **Server**: enabled only when the server supports it for the protocol (§7.9a). Otherwise it is disabled and labelled "Not available on this server".
  - **Remote clients**: only when the `remote_access` capability is present. Each entry is a device with an advert, excluding the current device and Web devices. Each shows a platform icon, the name (advert name, then activity name, then enrollment name) and a status dot:

    | Status | Dot | Selectable |
    |---|---|---|
    | Available | green | yes |
    | Offline | grey | yes, with a warning |
    | Remote access off | — | no ("Remote access is off") |
    | PIN locked | — | yes, with a warning |

  - A saved `device:X` that is not in the directory shows as "Unknown device" with a warning, and stays selected until changed.
- **Live updates.** While the editor is open it holds a `RemoteDirectory.subscribe()` handle, so the list updates live through the control socket.
- **Unset hosts** display "Local (default)" or "Server (default)" (I4).
- **Helper line** (one line) below the dropdown:
  - Server: `cloudSshTrustNotice`, the existing text.
  - Remote client: "End-to-end encrypted between this device and <name>".
  - RDP or VNC through a remote client from Web or Linux without the engine: "Desktop runs on the server via <name>".

### 13.3 Connect behaviour (no silent fallback)

- `connectHostWithSource(host)` replaces `connectHostWithCloudChoice`:
  - Server source for SSH with `cloud_ssh` → `openServerSyncTab`.
  - Anything else → `openTerminalTab`, whose openers route by `HostConnectionSource.ofHost` (C3).
- Before opening a remote-client connection, the controller checks availability from the directory, refreshing it once if older than 10 s. If unavailable, the tab opens in an **error state**: "<Device> is offline" / "…has turned off remote access" / "…PIN is locked" / "…is no longer available". The tab offers "Retry" and "Edit host". There is no connection attempt through another source.
- Server source without the capability gives an explicit error ("Server connections aren't available on this server").
- Menus: the existing "Connect via cloud" action stays as an explicit one-off override. Host cards show a device badge (`Icons.devices_outlined`) next to the existing cloud badge, and tabs connected through a device show the same badge.

---

## 14. Limits

### 14.1 Server

| Limit | Value |
|---|---|
| Control sockets | 512 global (own semaphore), 32 per user, 8 per device |
| Control first frame | 10 s, ≤ 4 KiB |
| Control message | ≤ 64 KiB |
| Control inbound rate | 20 frames/s sustained, burst 60 → `4429` |
| Control outbound | queue of 64 messages, 1 s send timeout → close `4408` |
| Heartbeat | Ping every 40 s; idle close at 100 s |
| Sessions | 64 per instance, 128 per device; `state.*` frame ≤ 32 KiB |
| `device.changed` | debounce 250 ms, ≤ 4/s per device; 16 subscribed sockets per user |
| Tickets (in memory) | 30 s TTL capped by the session's refresh expiry; ≤ 4096 outstanding globally. Control 30/min per user and 12/min per session; links 30/min per user and 10/min per pair; desktop 10/min per user |
| Advert | ≤ 4 KiB, `seq` strictly increasing, `issued_at` within ±10 min |
| Links | 256 global (pairs; own semaphore); per user `ATERMIUS_REMOTE_ACCESS_MAX_LINKS_PER_USER` (default 16, range 1..64); 4 per (requester, target, terminator); 32 pending per user |
| Link pairing | 20 s |
| Link frame | WebSocket message ≤ 36,864 B; body ≤ 32,784 B (32 KiB + 16-byte tag) |
| Link channels | ≤ 16 open |
| Link lifetime / no-channel idle / bytes | 24 h / 120 s / 16 GiB |
| Link write timeout | 30 s per frame; Ping every 30 s, Pong timeout 75 s |
| Session sweeper | every 2 s, IN-lists of ≤ 500 ids |
| Desktop bridges | 32 global, 4 per user; accept 10 s; WebSocket message ≤ 96 KiB (as `/desktop`) |
| `request_id` idempotency | 60 s, 256 entries per user |

### 14.2 Client

| Limit | Value |
|---|---|
| Grants (A) | 8 h absolute, 30 min idle, ≤ 32 |
| Handshakes (A) | ≤ 10 concurrent, ≤ 30/min total, ≤ 10/min per requester; 3 `client_hello` per link; 120 s |
| PIN | 6–32 characters (NFKC); lockout per §7.11 |
| Channels | 16 per link, 64 per device (A) |
| Viewers | 4 remote viewers per session, 1 remote controller |
| Windows | terminal 256 KiB, egress 1 MiB, files 1 MiB, desktop 4 MiB; per-viewer terminal backlog 512 KiB |
| Desktop attach | default 8 fps, max 15; ≤ 2 unacknowledged frames; paste ≤ 64 KiB |
| Spawned sessions | ≤ 8 per device; detached TTL 30 min |
| Server grant tokens | 60 s, one use, ≤ 8 outstanding |
| Egress | DNS 5 s, connect 15 s |
| Reporter | coalesce 250 ms |
| Link linger | 15 s |

---

## 15. Multi-node behaviour

- **v1: single node.**
  - The PostgreSQL runtime does not advertise `remote_access`, `remote_access_server_desktop` or `remote_access_sync_hints`.
  - `/api/v1/remote/*` stays outside `pg_sync_route_is_supported`, so it returns 503 `PG_SYNC_SCOPE_LIMITED`.
  - `/remote` is excluded from the SPA fallback (`pg_web_fallback_request_is_supported`), so `/remote/v1/*` is never served as a page.
  - Tests in `pg_sync_scope_tests` pin this.
  - The SQLite runtime is single-process by construction (`acquire_runtime_lock`), so in-memory registries are authoritative.
  - This matches collaboration, cloud SSH and share links (ADR A1).
- **v2 sketch (not built).**
  - `remote_device_leases(device_id, instance_id, node_id, lease_expires_at)`, renewed every 10 s, as with `relay_connection_leases`.
  - A payload-carrying `pg_notify('atermius_remote_v1', json ≤ 4 KiB)` for `link.offer` and `device.changed` across nodes.
  - Data links need both sockets on one node. The offer would carry a node-scoped `connect_path` (`/remote/v1/link?node=<id>` routed by the proxy), or nodes would forward to each other over mTLS.
  - Gated by a new capability string and PostgreSQL migration `0046`.

---

## 16. Migrations

- **SQLite `server/migrations/0062_remote_access.sql`** (additive):

```sql
CREATE TABLE remote_access_devices (
    device_id TEXT PRIMARY KEY REFERENCES devices(device_id) ON DELETE CASCADE,
    user_id TEXT NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
    advert_json TEXT NOT NULL,            -- canonical JSON (JCS), ≤ 4096 bytes
    advert_signature TEXT NOT NULL,       -- b64url Ed25519
    advert_seq INTEGER NOT NULL CHECK (advert_seq >= 1),
    remote_access_enabled INTEGER NOT NULL CHECK (remote_access_enabled IN (0, 1)),
    last_online_at TEXT,
    updated_at TEXT NOT NULL
);
CREATE INDEX idx_remote_access_devices_user ON remote_access_devices(user_id);
```

- When a device is revoked, its row is deleted in the same transaction (an S1 hook in `auth::revoke_device`). Account deletion cascades.
- There is no PostgreSQL migration in v1, and `pg_sync_runtime.rs` keeps `schema_version = 45`.
- Client:
  - `app-background-v1.json` (migrated from `mcp-listen-v1.json`, which keeps its fields for older builds);
  - `remote-access-v1.json`, `remote-pin-v1.json` and `remote-peer-keys-v1.json` (new, device-local, scoped by server space and account);
  - no Drift schema change.

---

## 17. Capabilities and environment variables

| Capability | Advertised when |
|---|---|
| `remote_access` | `ATERMIUS_REMOTE_ACCESS_ENABLED=true` && `ATERMIUS_PUBLIC_ORIGIN` set && `!pg_sync_only` |
| `remote_access_server_desktop` | `remote_access` && `ATERMIUS_REMOTE_ACCESS_SERVER_DESKTOP=true` && `ATERMIUS_GUACD_ADDRESS` set |
| `remote_access_sync_hints` | `remote_access` (Phase B; added only once S1 implements `sync.watch`) |
| `server_desktop` | `relay` available && `ATERMIUS_GUACD_ADDRESS` set (describes the existing `/desktop/v1/connect`; no behaviour change) |

| Env var | Values | Default |
|---|---|---|
| `ATERMIUS_REMOTE_ACCESS_ENABLED` | `true` / `false` | `false` |
| `ATERMIUS_REMOTE_ACCESS_SERVER_DESKTOP` | `true` / `false` | `false` |
| `ATERMIUS_REMOTE_ACCESS_MAX_LINKS_PER_USER` | 1..64 | 16 |

- A malformed value (anything other than `true`, `false` or empty, or an out-of-range number) closes the feature, logs a startup warning, and leaves the capability unadvertised. It never widens anything (ADR A2).
- The client gates every UI on these capabilities. Older servers therefore hide Remote Client options and server-only sources.

---

## 18. Backward compatibility

- **Old clients on a new server** see no change. They ignore unknown capabilities and never receive remote frames.
- **New clients on an old server** have no `remote_access`, so:
  - the Remote Client options and the device list are hidden;
  - Settings shows "Not available on this server" for the Remote Access items;
  - Startup items still work.
- **Host manifests** follow §13.1. Existing `cloud` and `device` keep their meaning. `device:X` reads as unset on old clients, which then ask, never use cloud.
- **MCP** behaviour is preserved by the migration (§11). `mcp-listen-v1.json` keeps `resident` and `startAtLogin` for downgrade.
- **The notification socket** keeps working. Phase B folds it into the control socket only when `remote_access_sync_hints` is advertised. On any error the client falls back to `/api/v1/notifications`.
- **Existing per-protocol paths** are unchanged: native SSH and Telnet are direct, Web goes through the relay or Server Sync, desktops go through the gateway.

---

## 19. Observability and audit

**Server audit events.** Recorded through `audit::record_account_event_tx`. They carry metadata only: no target, ticket, token, PIN, payload or advert body.

| Action | Resource | When |
|---|---|---|
| `remote_access.advert_updated` | device | `remote_access`, `session_sync` or `pin_required` changed |
| `remote_access.link_opened` | link | pairing completed (actor = requester device) |
| `remote_access.link_closed` | link | closed (reason in the structured log, not the audit row) |
| `remote_access.link_declined` | link | the target declined, or pairing timed out |
| `remote_access.server_desktop_opened` | link | bridge established |

- **Logs** (`tracing`) carry `link_id`, `connection_id`, device ids, close codes, byte counts and durations. They **never** carry tickets, tokens, advert signatures, host names, addresses, Authorization headers, PINs or payloads. G9 sentinel scans enforce this (§20).
- **Admin metrics.** `/api/v1/admin/metrics` gains `remote_access` with `{control_connections, online_devices, accepting_devices, active_links, pending_links, server_desktop_bridges, link_bytes_total}`.
- **Client.**
  - A keeps an in-memory ring of the last 100 inbound events (connected, PIN failed, revoked), which the Active Remote Sessions view shows.
  - AppNotices on A: "<device> connected remotely" (on the first authenticated link per grant) and lockout notices.
  - Debug logs carry ids and codes only.

---

## 20. Security gates shipped with the feature

Each gate needs a negative test. G-numbers refer to `docs/cloud-collaboration-design/ACCEPTANCE-TESTS.md`.

| Gate | Requirement | Negative tests (owner) |
|---|---|---|
| G1/G2 object authorization | foreign `device_id`, `link_id` or ticket → uniform 404 or 4401 | cross-account link create, delete and desktop ticket; foreign link ticket (S1, S2, T1) |
| Target consent | no offer to a non-accepting device; A refuses when Remote Access is off; the server cannot open a channel without A's handshake | stale advert after reconnect not routed (S1); forged `client_hello` and a server-injected link without a valid signature are rejected by A (C1, C2 with a fake server) |
| G4/G16 revocation ≤ 3 s | Remote Access off, device revoke, sign-out, session revoke and Revoke all close links | S1, S2 timing tests; T1 E2E |
| G5 Origin | wrong Origin on control, link and desktop WebSockets → 403; absent Origin allowed | S1, S2 |
| G8 hash-only tickets, one use | ticket replay rejected; memory holds the hash only | S1, S2 |
| G9 no secret leakage | sentinel PIN, password and ticket never appear in server logs, DB or audit | T1 (log and DB scan); C1 (no PIN in client logs or crash text) |
| G10 SSRF floor | server floor unchanged; client floor blocks metadata IPs, multicast and port 0 | C3 unit tests; T1 |
| G14 caps | per-user, per-device and global control caps; link caps; pairing timeout; frame size; inbound rate | S1, S2 |
| PIN brute force | lockout schedule, hard lock, persistence across restarts | C1 unit tests; T1 E2E |
| Replay | duplicate, gap or reordered seq; tag failure | S2 (server check), C1/C2 (client) |
| Loop | self link → 409; attached views not attachable | S1, C4 |

Threshold calibration, fuzzing (frame parser, handshake JSON) and external review are deferred to MH.

---

## 21. Shared interfaces for parallel implementation

Every slice that needs a file below adds it **byte-identical** to the block here, in the same path. Identical additions merge cleanly. Any change goes through this document first.

### 21.1 `server/src/remote_contracts.rs` (slices S1, S2)

Both slices insert `mod remote_contracts;` into `server/src/lib.rs` on the line directly after `mod redaction_capabilities;`.

```rust
//! Remote-access contracts shared by `remote_access` (control and state
//! planes) and `remote_link` (data plane). Byte-identical copy of
//! docs/REMOTE-ACCESS-DESIGN.md §21.1; change it only there.
#![allow(dead_code)]

use axum::http::StatusCode;
use serde::{Deserialize, Serialize};
use tokio::sync::{broadcast, watch};
use uuid::Uuid;

pub(crate) const CONTROL_CONNECT_PATH: &str = "/remote/v1/control";
pub(crate) const LINK_CONNECT_PATH: &str = "/remote/v1/link";
pub(crate) const DESKTOP_CONNECT_PATH: &str = "/remote/v1/desktop";

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Terminator {
    Device,
    Server,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum RequesterKind {
    Device,
    Server,
}

/// The authenticated caller. Always taken from the access token or the
/// consumed ticket, never from a request body.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Principal {
    pub user_id: String,
    pub device_id: String,
    pub session_id: String,
}

/// A target instance that may receive a `link.offer` now.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct AcceptingTarget {
    pub user_id: String,
    pub device_id: String,
    pub instance_id: String,
    pub advert_seq: i64,
    pub features: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub(crate) struct OfferRequester {
    pub device_id: String,
    pub instance_id: Option<String>,
    pub kind: RequesterKind,
}

/// Delivered to the target instance as the `link.offer` control frame.
#[derive(Clone, Debug)]
pub(crate) struct LinkOffer {
    pub link_id: Uuid,
    pub requester: OfferRequester,
    pub terminator: Terminator,
    pub target: AcceptingTarget,
    /// Raw one-use target ticket. It appears only inside this frame.
    pub target_ticket: String,
    /// Unix seconds.
    pub expires_at: i64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum RouteError {
    Disabled,
    NotFound,
    Loop,
    Offline,
    RemoteAccessOff,
    InstanceGone,
    FeatureMissing,
    Limit,
    Busy,
}

impl RouteError {
    pub(crate) fn code(self) -> &'static str {
        match self {
            RouteError::Disabled => "REMOTE_ACCESS_DISABLED",
            RouteError::NotFound => "REMOTE_DEVICE_NOT_FOUND",
            RouteError::Loop => "REMOTE_LOOP",
            RouteError::Offline => "REMOTE_TARGET_OFFLINE",
            RouteError::RemoteAccessOff => "REMOTE_ACCESS_OFF",
            RouteError::InstanceGone => "REMOTE_INSTANCE_GONE",
            RouteError::FeatureMissing => "REMOTE_FEATURE_UNAVAILABLE",
            RouteError::Limit => "REMOTE_LIMIT_REACHED",
            RouteError::Busy => "REMOTE_BUSY",
        }
    }

    pub(crate) fn status(self) -> StatusCode {
        match self {
            RouteError::Disabled | RouteError::Busy => StatusCode::SERVICE_UNAVAILABLE,
            RouteError::NotFound => StatusCode::NOT_FOUND,
            RouteError::Limit => StatusCode::TOO_MANY_REQUESTS,
            RouteError::Loop
            | RouteError::Offline
            | RouteError::RemoteAccessOff
            | RouteError::InstanceGone
            | RouteError::FeatureMissing => StatusCode::CONFLICT,
        }
    }
}

/// Broadcast by `RemoteHub` (capacity 256). Link pumps close affected links
/// within one second of receiving an event. A control socket going away is
/// deliberately NOT an event: live links outlive control reconnects.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum RevocationEvent {
    TargetDisabled { user_id: String, device_id: String },
    DeviceRevoked { user_id: String, device_id: String },
    SessionInvalid { session_id: String },
    AccountClosed { user_id: String },
    Shutdown,
}

/// Registration with the 2 s session sweeper. `revoked` becomes `true` once
/// the bound login session is invalid. Dropping the watch unregisters it.
pub(crate) struct SessionWatch {
    pub revoked: watch::Receiver<bool>,
    pub guard: Box<dyn std::any::Any + Send + Sync>,
}

/// Implemented by `remote_access::RemoteHub` (S1), used by `remote_link` (S2).
/// All methods are synchronous and non-blocking (in-memory registry).
pub(crate) trait TargetRouter: Send + Sync + 'static {
    /// The feature is enabled and advertised (`remote_access`).
    fn enabled(&self) -> bool;
    /// Same-user, non-loop, online, accepting and feature checks.
    /// `target_instance_id = None` selects the primary instance.
    fn resolve_target(
        &self,
        requester: &Principal,
        target_device_id: &str,
        target_instance_id: Option<&str>,
        terminator: Terminator,
    ) -> Result<AcceptingTarget, RouteError>;
    /// Queues `link.offer` on the target instance's control socket with
    /// `try_send`. A full or closed queue returns `Offline`.
    fn deliver_offer(&self, offer: LinkOffer) -> Result<(), RouteError>;
    fn revocations(&self) -> broadcast::Receiver<RevocationEvent>;
    fn watch_session(&self, session_id: &str) -> SessionWatch;
    /// Informs the hub, for metrics and `link.closed` fan-out to both sides.
    fn link_closed(&self, link_id: Uuid, user_id: &str, reason: &str);
}
```

**Additional S1 → S2 names**, documented rather than shared:

- `state.config.remote_access_enabled: bool`, `remote_access_server_desktop: bool` and `remote_access_max_links_per_user: usize` (`Config` in `lib.rs`).
- `state.remote_access: Arc<remote_access::RemoteHub>` (`AppState`), where `RemoteHub: TargetRouter`.

**S2 → lib.rs names:**

- `state.remote_links: Arc<remote_link::LinkRegistry>`, built by `LinkRegistry::new(state.remote_access.clone() as Arc<dyn TargetRouter>, &config)`.
- Handlers: `remote_link::api::create_link`, `delete_link`, `list_links`, `create_desktop_ticket`, `remote_link::connect` and `remote_link::connect_desktop`.
- `LinkRegistry::stats() -> LinkStats`, used by admin metrics.

### 21.2 `apps/client/lib/remote_access/contracts.dart` (every client slice that uses any of it)

```dart
// Remote-access contracts shared by every client slice. Byte-identical copy
// of docs/REMOTE-ACCESS-DESIGN.md §21.2; change it only there.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

abstract final class RemoteAccessProtocol {
  static const capability = 'remote_access';
  static const serverDesktopCapability = 'remote_access_server_desktop';
  static const syncHintsCapability = 'remote_access_sync_hints';
  static const serverDesktopGatewayCapability = 'server_desktop';
  static const controlPath = 'remote/v1/control';
  static const linkPath = 'remote/v1/link';
  static const desktopPath = 'remote/v1/desktop';
  static const frameVersion = 1;
  static const headerBytes = 14;
  static const maxFramePayload = 32768;
  static const maxOpenChannelsPerLink = 16;
}

abstract final class RemoteChannelKind {
  static const egressTcp = 'egress.tcp';
  static const attachTerminal = 'attach.terminal';
  static const attachDesktop = 'attach.desktop';
  static const attachFiles = 'attach.files';
  static const spawnConsole = 'spawn.console';
  static const listSerialPorts = 'list.serial_ports';
  static const sessionEnd = 'session.end';
}

abstract final class RemoteFeature {
  static const egress = 'egress';
  static const console = 'console';
  static const serial = 'serial';
  static const attachTerminal = 'attach_terminal';
  static const attachDesktop = 'attach_desktop';
  static const attachFiles = 'attach_files';
  static const serverDesktop = 'server_desktop';
}

/// Stable codes shared by HTTP errors, handshake rejects, channel REJECT
/// and LINK_CLOSE. UI text is mapped in C2's remote_access_l10n.dart.
abstract final class RemoteErrorCode {
  static const disabled = 'REMOTE_ACCESS_DISABLED';
  static const deviceNotFound = 'REMOTE_DEVICE_NOT_FOUND';
  static const loop = 'REMOTE_LOOP';
  static const targetOffline = 'REMOTE_TARGET_OFFLINE';
  static const remoteAccessOff = 'REMOTE_ACCESS_OFF';
  static const instanceGone = 'REMOTE_INSTANCE_GONE';
  static const featureUnavailable = 'REMOTE_FEATURE_UNAVAILABLE';
  static const limitReached = 'REMOTE_LIMIT_REACHED';
  static const rateLimited = 'REMOTE_RATE_LIMITED';
  static const busy = 'REMOTE_BUSY';
  static const targetTimeout = 'REMOTE_TARGET_TIMEOUT';
  static const accountMismatch = 'ACCOUNT_MISMATCH';
  static const peerUnknown = 'PEER_UNKNOWN';
  static const peerKeyChanged = 'PEER_KEY_CHANGED';
  static const badSignature = 'BAD_SIGNATURE';
  static const unsupportedSuite = 'UNSUPPORTED_SUITE';
  static const grantUnknown = 'GRANT_UNKNOWN';
  static const grantRevoked = 'GRANT_REVOKED';
  static const pinRequired = 'PIN_REQUIRED';
  static const pinInvalid = 'PIN_INVALID';
  static const pinLocked = 'PIN_LOCKED';
  static const pinHardLocked = 'PIN_HARD_LOCKED';
  static const pinCancelled = 'PIN_CANCELLED';
  static const handshakeRateLimited = 'HANDSHAKE_RATE_LIMITED';
  static const handshakeTimeout = 'HANDSHAKE_TIMEOUT';
  static const unsupportedKind = 'UNSUPPORTED_KIND';
  static const featureOff = 'FEATURE_OFF';
  static const sessionNotFound = 'SESSION_NOT_FOUND';
  static const sessionNotAttachable = 'SESSION_NOT_ATTACHABLE';
  static const targetForbidden = 'TARGET_FORBIDDEN';
  static const targetUnreachable = 'TARGET_UNREACHABLE';
  static const dnsFailed = 'DNS_FAILED';
  static const serialBusy = 'SERIAL_BUSY';
  static const serialUnavailable = 'SERIAL_UNAVAILABLE';
  static const consoleUnsupported = 'CONSOLE_UNSUPPORTED';
  static const channelLimit = 'CHANNEL_LIMIT';
  static const controlBusy = 'CONTROL_BUSY';
  static const serverGrantInvalid = 'SERVER_GRANT_INVALID';
  static const slowConsumer = 'SLOW_CONSUMER';
  static const protocolError = 'PROTOCOL_ERROR';
  static const linkClosed = 'LINK_CLOSED';
  static const internal = 'INTERNAL';
}

class RemoteAccessException implements Exception {
  const RemoteAccessException(
    this.code, {
    this.retryAfter,
    this.attemptsLeft,
    this.deviceId,
  });

  final String code;
  final Duration? retryAfter;
  final int? attemptsLeft;
  final String? deviceId;

  @override
  String toString() => 'RemoteAccessException($code)';
}

enum RemoteSessionProtocol { ssh, telnet, rdp, vnc, console, serial }

enum RemoteSessionKind { host, quick, console }

enum RemoteSessionState { connecting, connected, reconnecting, disconnected }

enum RemoteSessionVia { local, server, device }

@immutable
class RemoteSessionInfo {
  const RemoteSessionInfo({
    required this.sessionId,
    required this.protocol,
    required this.kind,
    required this.state,
    required this.attachable,
    required this.via,
    required this.startedAt,
    this.instanceId,
    this.vaultId,
    this.hostId,
    this.viewers = 0,
    this.remoteController = false,
    this.spawnedBy,
  });

  final String sessionId;
  final RemoteSessionProtocol protocol;
  final RemoteSessionKind kind;
  final RemoteSessionState state;
  final bool attachable;
  final RemoteSessionVia via;
  final DateTime startedAt;
  /// Filled in from the server view; null in a target's own report.
  final String? instanceId;
  final String? vaultId;
  final String? hostId;
  final int viewers;
  final bool remoteController;
  final String? spawnedBy;

  Map<String, Object?> toJson() => {
    'session_id': sessionId,
    'protocol': protocol.name,
    'kind': kind.name,
    'state': state.name,
    'attachable': attachable,
    'via': via.name,
    'started_at': startedAt.toUtc().toIso8601String(),
    'vault_id': vaultId,
    'host_id': hostId,
    'viewers': viewers,
    'remote_controller': remoteController,
    'spawned_by': spawnedBy,
  };

  static RemoteSessionInfo fromJson(Map<String, Object?> json) {
    T pick<T extends Enum>(List<T> values, Object? name) =>
        values.firstWhere(
          (value) => value.name == name,
          orElse: () => throw const FormatException('remote session enum'),
        );
    return RemoteSessionInfo(
      sessionId: json['session_id']! as String,
      protocol: pick(RemoteSessionProtocol.values, json['protocol']),
      kind: pick(RemoteSessionKind.values, json['kind']),
      state: pick(RemoteSessionState.values, json['state']),
      attachable: json['attachable']! as bool,
      via: pick(RemoteSessionVia.values, json['via']),
      startedAt: DateTime.parse(json['started_at']! as String),
      instanceId: json['instance_id'] as String?,
      vaultId: json['vault_id'] as String?,
      hostId: json['host_id'] as String?,
      viewers: (json['viewers'] as int?) ?? 0,
      remoteController: (json['remote_controller'] as bool?) ?? false,
      spawnedBy: json['spawned_by'] as String?,
    );
  }
}

enum RemoteDeviceAvailability {
  available,
  offline,
  remoteAccessOff,
  pinLocked,
  unknownDevice,
}

@immutable
class RemoteDeviceView {
  const RemoteDeviceView({
    required this.deviceId,
    required this.name,
    required this.platform,
    required this.online,
    required this.remoteAccessEnabled,
    required this.sessionSync,
    required this.pinRequired,
    required this.pinLocked,
    required this.features,
    required this.sessions,
    required this.isSelf,
    this.lastOnlineAt,
    this.primaryInstanceId,
    this.advertVerified = false,
  });

  final String deviceId;
  final String name;
  final String platform;
  final bool online;
  final bool remoteAccessEnabled;
  final bool sessionSync;
  final bool pinRequired;
  final bool pinLocked;
  final Set<String> features;
  final List<RemoteSessionInfo> sessions;
  final bool isSelf;
  final DateTime? lastOnlineAt;
  final String? primaryInstanceId;
  /// True once the advert signature was verified with the pinned key.
  final bool advertVerified;

  RemoteDeviceAvailability get availability {
    if (!remoteAccessEnabled) return RemoteDeviceAvailability.remoteAccessOff;
    if (!online) return RemoteDeviceAvailability.offline;
    if (pinLocked) return RemoteDeviceAvailability.pinLocked;
    return RemoteDeviceAvailability.available;
  }
}

@immutable
class RemoteTargetRef {
  const RemoteTargetRef(this.deviceId, {this.instanceId});
  final String deviceId;
  /// Null selects the target's primary instance (egress, spawn).
  final String? instanceId;
}

abstract interface class RemoteDirectorySubscription {
  void cancel();
}

/// Account devices that ever advertised remote access (C2). Notifies on
/// change.
abstract interface class RemoteDirectory implements Listenable {
  bool get serverSupported;
  List<RemoteDeviceView> get devices;
  RemoteDeviceView? device(String deviceId);
  DateTime? get fetchedAt;
  Future<void> refresh();
  /// Keeps a control socket subscribed to `device.changed` until cancelled.
  RemoteDirectorySubscription subscribe();
}

/// One multiplexed, flow-controlled stream inside an authenticated link.
/// The same interface is used on the requester and the target side.
abstract interface class RemoteChannel {
  int get id;
  String get kind;
  /// Decrypted ACCEPT payload (requester side) or OPEN payload (target side).
  Map<String, Object?> get info;
  /// Incoming DATA payloads. Credit is returned only after a listener has
  /// received a chunk. A paused subscription stops returning credit, which
  /// gives backpressure.
  Stream<Uint8List> get data;
  /// Completes when the payload is within credit and handed to the link
  /// writer. Splits payloads larger than [RemoteAccessProtocol.maxFramePayload].
  Future<void> send(Uint8List bytes);
  /// Channel-scoped CTRL messages (JSON objects with a `t` field).
  Stream<Map<String, Object?>> get control;
  Future<void> sendControl(Map<String, Object?> message);
  /// Completes with the close reason code when the channel is closed.
  Future<String> get done;
  bool get isClosed;
  Future<void> close([String reason = 'closed']);
}

@immutable
class RemotePinRequest {
  const RemotePinRequest({
    required this.deviceId,
    required this.deviceName,
    this.lastError,
    this.attemptsLeft,
    this.retryAfter,
  });

  final String deviceId;
  final String deviceName;
  /// Null on the first prompt, otherwise a [RemoteErrorCode] (PIN_INVALID…).
  final String? lastError;
  final int? attemptsLeft;
  final Duration? retryAfter;
}

/// Returns the PIN, or null when the user cancelled. Must be pane-scoped:
/// the opener passes the prompt of the tab that is connecting.
typedef RemotePinPrompt = Future<String?> Function(RemotePinRequest request);

/// Requester-side API (C2) used by egress/attach adapters and UI.
abstract interface class RemoteAccessRequester {
  RemoteDirectory get directory;

  /// Reuses or creates an authenticated link (prompting for the PIN when
  /// needed) and opens one channel. Throws [RemoteAccessException].
  Future<RemoteChannel> openChannel(
    RemoteTargetRef target,
    Map<String, Object?> open, {
    RemotePinPrompt? pinPrompt,
    Future<void>? cancel,
  });

  /// Asks the target for a one-use server grant token (§7.9b).
  Future<String> requestServerGrant(
    RemoteTargetRef target, {
    required String protocol,
    required String host,
    required int port,
    RemotePinPrompt? pinPrompt,
  });
}

/// Target side: an OPEN that passed link authentication.
@immutable
class RemoteInboundOpen {
  const RemoteInboundOpen({
    required this.linkId,
    required this.grantId,
    required this.requesterDeviceId,
    required this.serverTerminated,
    required this.params,
  });

  final String linkId;
  /// Null for server-terminated links (authorized by a server grant token).
  final String? grantId;
  final String requesterDeviceId;
  final bool serverTerminated;
  /// Decrypted OPEN payload, including `kind`.
  final Map<String, Object?> params;
}

@immutable
class RemoteChannelAcceptance {
  const RemoteChannelAcceptance({
    required this.info,
    required this.window,
    required this.run,
  });

  /// ACCEPT payload, excluding `window`, which is set from [window].
  final Map<String, Object?> info;
  final int window;
  /// Drives the accepted channel until it ends. Must not end a pre-existing
  /// local session when the channel closes.
  final Future<void> Function(RemoteChannel channel) run;
}

/// Target-side handler registered per channel kind (C3, C4 and C5 register).
abstract interface class RemoteChannelHandler {
  String get kind;
  /// Accepts, or throws [RemoteAccessException] (code goes into REJECT).
  Future<RemoteChannelAcceptance> accept(RemoteInboundOpen open);
}

/// Target side: sessions this instance reports (C4 implements).
abstract interface class RemoteSessionSource implements Listenable {
  List<RemoteSessionInfo> get sessions;
}

@immutable
class RemoteInboundChannelView {
  const RemoteInboundChannelView({
    required this.channelId,
    required this.kind,
    required this.openedAt,
    this.protocol,
    this.sessionId,
    this.hostLabel,
    this.controlling = false,
  });

  final int channelId;
  final String kind;
  final DateTime openedAt;
  final String? protocol;
  final String? sessionId;
  /// Resolved locally on A; never sent to the server.
  final String? hostLabel;
  final bool controlling;
}

@immutable
class RemoteInboundLinkView {
  const RemoteInboundLinkView({
    required this.linkId,
    required this.requesterDeviceId,
    required this.requesterName,
    required this.authenticatedAt,
    required this.pinVerified,
    required this.serverTerminated,
    required this.channels,
    this.grantId,
  });

  final String linkId;
  final String requesterDeviceId;
  final String requesterName;
  final DateTime authenticatedAt;
  final bool pinVerified;
  final bool serverTerminated;
  final List<RemoteInboundChannelView> channels;
  final String? grantId;
}

enum RemotePinState { off, on, locked, hardLocked }

@immutable
class RemotePinStatus {
  const RemotePinStatus({
    required this.state,
    this.lockedUntil,
    this.consecutiveFailures = 0,
  });

  final RemotePinState state;
  final DateTime? lockedUntil;
  final int consecutiveFailures;

  bool get enabled => state != RemotePinState.off;
}

/// Target-side PIN verifier record and lockout (C1). Never reachable from
/// the network except through the SRP handshake inside C1.
abstract interface class RemotePinAuthority {
  Future<RemotePinStatus> status();
  /// Throws FormatException when the PIN violates the policy (I10).
  Future<void> setPin(String pin);
  /// Local verification for Change/Disable. Counts toward the lockout.
  Future<bool> verify(String pin);
  Future<void> disable();
  /// Wipes the verifier and the counters. Callers must have completed
  /// local trusted authentication first (I11).
  Future<void> reset();
}

/// Transport for HELLO bodies (C2 provides it, C1 consumes it).
abstract interface class RemoteHandshakeTransport {
  /// The next HELLO body from the peer. Throws [RemoteAccessException]
  /// when the link closes.
  Future<Uint8List> receiveHello();
  void sendHello(Uint8List body);
}

@immutable
class RemoteLinkContext {
  const RemoteLinkContext({
    required this.linkId,
    required this.accountId,
    required this.selfDeviceId,
    required this.peerDeviceId,
  });

  /// Canonical lowercase UUID.
  final String linkId;
  final String accountId;
  final String selfDeviceId;
  final String peerDeviceId;
}

/// Seals and opens post-handshake frames of one link (C1).
abstract interface class RemoteFrameCipher {
  /// [header] is the 14-byte frame header. Returns the frame body.
  Uint8List seal(Uint8List header, Uint8List plaintext);
  /// Verifies the tag and returns the plaintext. Throws
  /// [RemoteAccessException] with [RemoteErrorCode.protocolError].
  Uint8List open(Uint8List header, Uint8List body);
}

@immutable
class RemoteSecuredLink {
  const RemoteSecuredLink({
    required this.cipher,
    required this.pinVerified,
    required this.resumed,
    this.grantId,
    this.grantExpiresAt,
  });

  final RemoteFrameCipher cipher;
  final bool pinVerified;
  final bool resumed;
  final String? grantId;
  final DateTime? grantExpiresAt;
}

@immutable
class RemoteGrantView {
  const RemoteGrantView({
    required this.grantId,
    required this.requesterDeviceId,
    required this.issuedAt,
    required this.expiresAt,
    required this.lastUsedAt,
    required this.pinVerified,
  });

  final String grantId;
  final String requesterDeviceId;
  final DateTime issuedAt;
  final DateTime expiresAt;
  final DateTime lastUsedAt;
  final bool pinVerified;
}

/// Target-side grants in memory (C1).
abstract interface class RemoteGrantBook implements Listenable {
  List<RemoteGrantView> get active;
  bool isValid(String grantId, String requesterDeviceId);
  void touch(String grantId);
  void revoke(String grantId);
  void revokeDevice(String requesterDeviceId);
  void revokeAll();
  /// Grant ids as they are revoked or expire.
  Stream<String> get revoked;
}

/// Link handshake engine (C1). C2 runs it once per link before any
/// non-HELLO frame. Signing and peer keys are bound at construction.
abstract interface class RemoteLinkSecurity {
  Future<RemoteSecuredLink> requester({
    required RemoteLinkContext context,
    required RemoteHandshakeTransport transport,
    required String peerName,
    RemotePinPrompt? pinPrompt,
  });

  Future<RemoteSecuredLink> target({
    required RemoteLinkContext context,
    required RemoteHandshakeTransport transport,
  });

  RemoteGrantBook get grants;

  /// Requester side: forget cached resumption secrets for [peerDeviceId].
  void forgetResumption(String peerDeviceId);
}

enum RemoteAccessConnectionState { off, unavailable, connecting, online, offline }

/// Settings surface (C2 implements, C6 renders).
abstract interface class RemoteAccessSettingsApi implements Listenable {
  /// Account workspace, `remote_access` capability, platform can be target.
  bool get available;
  /// Null when available, otherwise a [RemoteErrorCode] or
  /// 'PLATFORM_UNSUPPORTED' / 'NO_ACCOUNT'.
  String? get unavailableReason;
  bool get foregroundOnly;
  bool get remoteAccessEnabled;
  bool get sessionSyncEnabled;
  RemoteAccessConnectionState get connectionState;
  RemotePinStatus get pinStatus;
  String get deviceName;
  List<RemoteInboundLinkView> get inboundLinks;
  Future<void> setRemoteAccessEnabled(bool enabled);
  Future<void> setSessionSyncEnabled(bool enabled);
  Future<void> setDeviceName(String name);
  Future<void> enablePin(String newPin);
  Future<void> changePin(String currentPin, String newPin);
  /// Exactly one of [currentPin] or [accountPassword] must be given.
  Future<void> disablePin({String? currentPin, String? accountPassword});
  /// Throws RemoteAccessException('PASSWORD_INVALID') on a bad password.
  Future<void> resetPin({required String accountPassword, String? newPin});
  Future<void> disconnectLink(String linkId);
  Future<void> revokeGrant(String grantId);
  Future<void> revokeAll();
}

/// Device-level startup settings (C8 implements, C6 renders).
abstract interface class AppBackgroundSettingsApi implements Listenable {
  bool get backgroundSupported;
  bool get autoStartSupported;
  bool get background;
  bool get autoStart;
  /// Null, or 'ios_foreground_only' / 'web_unsupported' /
  /// 'android_notification_required'.
  String? get platformNote;
  Future<bool> setBackground(bool enabled);
  /// Refused (returns false) while [background] is false.
  Future<bool> setAutoStart(bool enabled);
}
```

### 21.3 `apps/client/lib/domain/connection_source.dart` (slices C3, C7)

```dart
// Host connection source (Local / Server / Remote Client). Byte-identical
// copy of docs/REMOTE-ACCESS-DESIGN.md §21.3; change it only there.
import 'package:flutter/foundation.dart';

import 'models.dart';

enum HostConnectionSourceKind { local, server, device }

@immutable
final class HostConnectionSource {
  const HostConnectionSource._(this.kind, this.deviceId);

  static const local = HostConnectionSource._(
    HostConnectionSourceKind.local,
    null,
  );
  static const server = HostConnectionSource._(
    HostConnectionSourceKind.server,
    null,
  );

  factory HostConnectionSource.device(String deviceId) {
    final id = deviceId.trim().toLowerCase();
    if (!_uuid.hasMatch(id)) {
      throw const FormatException('invalid connection source device');
    }
    return HostConnectionSource._(HostConnectionSourceKind.device, id);
  }

  static final _uuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  );

  static const manifestKey = 'connection_source';
  static const legacySshKey = 'ssh_connection_mode';

  final HostConnectionSourceKind kind;
  final String? deviceId;

  String get storageValue => switch (kind) {
    HostConnectionSourceKind.local => 'local',
    HostConnectionSourceKind.server => 'server',
    HostConnectionSourceKind.device => 'device:$deviceId',
  };

  /// The legacy `ssh_connection_mode` value this source projects to.
  String? get legacyValue => switch (kind) {
    HostConnectionSourceKind.local => 'device',
    HostConnectionSourceKind.server => 'cloud',
    HostConnectionSourceKind.device => null,
  };

  static HostConnectionSource? parse(Object? value) {
    if (value is! String) return null;
    if (value == 'local') return local;
    if (value == 'server') return server;
    if (value.startsWith('device:')) {
      try {
        return HostConnectionSource.device(value.substring(7));
      } on FormatException {
        return null;
      }
    }
    return null;
  }

  static HostConnectionSource? _fromLegacy(Object? value) => switch (value) {
    'cloud' => server,
    'device' => local,
    _ => null,
  };

  /// Explicitly stored source after legacy reconciliation (§13.1). Null
  /// means unset (behaves as Local, or as the SSH account default).
  static HostConnectionSource? ofHost(HostRecord host) {
    final manifest = host.manifest;
    final stored = parse(manifest?[manifestKey]);
    if (host.protocol != HostProtocol.ssh) return stored;
    final legacy = manifest?[legacySshKey];
    if (legacy != null && legacy != stored?.legacyValue) {
      return _fromLegacy(legacy) ?? stored;
    }
    return stored;
  }

  /// Returns [host] with [source] written (null clears both keys).
  static HostRecord write(HostRecord host, HostConnectionSource? source) {
    final settings = {...?host.manifest};
    settings.remove(manifestKey);
    settings.remove(legacySshKey);
    if (source != null) {
      settings[manifestKey] = source.storageValue;
      final legacy = source.legacyValue;
      if (host.protocol == HostProtocol.ssh && legacy != null) {
        settings[legacySshKey] = legacy;
      }
    }
    return host.copyWith(manifest: settings, clearManifest: settings.isEmpty);
  }

  @override
  bool operator ==(Object other) =>
      other is HostConnectionSource &&
      other.kind == kind &&
      other.deviceId == deviceId;

  @override
  int get hashCode => Object.hash(kind, deviceId);

  @override
  String toString() => storageValue;
}
```

### 21.4 Client wiring contract (not shared verbatim)

**C2 defines `RemoteAccessHost`** in `lib/remote_access/core/remote_access_host.dart`. The C2 edit to `app_controller.dart` creates the adapter `_AppRemoteAccessHost`. Its members:

- `ApiClient? api`
- `String? accountId`, `String? deviceId`, `String? serverSpaceId`
- `DeviceIdentity? deviceIdentity`
- `Set<String> serverCapabilities`
- `bool accountWorkspace`
- `Future<List<Map<String, dynamic>>> accountDevices()`
- `Future<bool> verifyAccountPasswordLocally(String password)`
- `String defaultDeviceName()`
- `void showNotice(String text, {bool error})`
- `Future<void> refreshSession()`

**`AppController` gains** (C2 edits):

- `final RemoteAccessController remoteAccess`, which implements `RemoteAccessRequester` and `RemoteAccessSettingsApi`;
- `remoteAccess.start()` and `stop()` on workspace stage changes, sign-out and capability changes;
- `bool get remoteAccessAvailable`;
- `Future<bool> verifyAccountPasswordLocally(String)`, which wraps `crypto.unwrapAccountKey` with the cached KDF parameters.

**Handler registration.** Each slice adds one line in `AppController._installRemoteAccessHandlers()`, which C2 creates:

| Slice | Registers |
|---|---|
| C3 | `registerHandler(EgressTcpHandler(...))` |
| C4 | `registerHandler(...)` for `attach.terminal`, `attach.files`, `spawn.console`, `list.serial_ports` and `session.end`, plus `remoteAccess.sessionSource = SessionReporter(this)` |
| C5 | `registerHandler(DesktopAttachHandler(...))` |

---

## 22. Implementation slices

The machine-readable plan is in the workflow output. In summary:

| Id | Title | Depends on |
|---|---|---|
| S1 | Server control and state planes | — |
| S2 | Server data plane (links) and the guacd bridge | S1 (codes against §21.1) |
| C1 | Client crypto, handshake, PIN store and vectors | — |
| C2 | Client core: controller, control socket, link multiplexer, directory, settings | C1 (codes against §21.2) |
| C3 | Client egress and source routing for every protocol | C2 |
| C4 | Client terminal, console and serial attach, files attach, session reporter, Linux serial | C2 |
| C5 | Client desktop attach | C2 |
| C6 | Settings UI: Remote Access & Security, PIN dialogs, active sessions | C2, C8 |
| C7 | Connection Source UI, model and remote devices browser | C2 |
| C8 | Background and auto start on every platform (decoupled from MCP) | — |
| T1 | End-to-end tests | all |
| D1 | Docs and deploy configuration | — (finalized last) |

**Merge order:** S1 → S2 → C1 → C2 → C8 → C3 → C4 → C5 → C6 → C7 → D1 → T1.

**Shared generated files.** Slices append their ARB keys at the end of all four catalogs. On merge, keep both blocks and run `flutter gen-l10n`.

---

## 23. Test plan

**Rust (S1, S2).** WebSocket tests in `server/tests/remote_access_*_ws.rs`, modelled on `terminal_collaboration_ws.rs`.

- Registration and heartbeat timeout to offline, using tokio time pause.
- Advert signature, seq and skew checks.
- `device.changed` fan-out is same-user only.
- Cross-account 404s.
- Origin rules.
- Ticket replay.
- Pairing timeout.
- Header, seq and channel-state violations close the link.
- Caps.
- Revocation within 3 s for Remote Access off, device revoke, sign-out and session revoke.
- Loop.
- Idempotent `request_id`.
- Bridge listener accepts only guacd's IP. A fake guacd and a fake target client are used.
- The PostgreSQL scope stays fail-closed.

**Dart unit (C1–C8).**

- Crypto vectors, round trip and tamper.
- SRP against pointycastle with fixed randoms.
- Lockout schedule and persistence.
- Handshake state machine with a fake transport, including a hostile server: substituted keys, replayed HELLO, reordered frames, server-injected OPEN.
- Mux credit accounting and slow consumers.
- Source mapping table.
- Editor dropdown and the iOS picker.
- Settings dependency rules.
- Background migration from `mcp-listen-v1.json`.
- Linux termios open on a socat pty pair.
- Desktop codec round trip.

**Dart real-server E2E (T1)** in `apps/client/test/remote_access_real_server_test.dart`.

- `TestServer` runs with `ATERMIUS_REMOTE_ACCESS_ENABLED=true`. The parties are A and B (same account, enrolled through approval) and X (another account).
- Scenarios:
  - A turns on Remote Access and a PIN.
  - B uses source `device:A` for SSH to a temporary sshd on 127.0.0.1 (loopback is allowed by I13), checking the wrong-PIN lockout first and then the correct PIN.
  - SFTP list and SCP upload over B → A egress; files attach to A's SSH tab.
  - Telnet via the in-process server.
  - VNC egress to the in-process RFB fake.
  - RDP egress bridge to a TCP echo server, exercising the loopback bridge (the engine is verified only when `ATERMIUS_RDP_LIBRARY` is present).
  - Console spawn on A (`CONSOLE_ACCEPTANCE`).
  - Serial: A opens one end of a `socat` pty pair, the test writes bytes into the other end, and B sees them byte-exact.
  - B attaches to A's SSH tab, types under the lease, detaches, and A's tab is still connected.
  - A turns Remote Access off and B's channels close within 3 s.
  - X cannot see or link A.
- Assertions:
  - Idle: over 30 s there are 0 application frames on the control sockets and no links.
  - A scan of the server's stdout and stderr and of the SQLite file finds no PIN, password or ticket sentinel.

**Python black-box (T1).** `integration/test_remote_access.py` covers G1, G5, G8, G9 and G14 over HTTP and raw WebSockets, plus OpenAPI body contracts.

**Packaged and device checks (T1 scripts, run by the release workflow, not by the user).**

- Linux AppImage under Xvfb (`release-tools/linux-window-e2e`): auto start through XDG with `--background` and MCP off; the tray; reconnect after a server restart.
- Android VM 172.19.100.4: the background agent foreground service survives Back; reboot through `adb reboot`; the device comes online within 60 s when auto start is on.
- Windows `Run` key under the existing auto-update e2e.
- macOS and iOS: compile probes only (`ios-compile-probe` branch); runtime unverified.

---

## 24. Rollout

1. Merge the slices behind the server flag, which defaults to off. Release a client: the UI stays hidden without the capability, so shipping is safe.
2. Enable on the development instance (172.19.99.1) and the preview machine with `ATERMIUS_REMOTE_ACCESS_ENABLED=true`, plus `ATERMIUS_REMOTE_ACCESS_SERVER_DESKTOP=true` where guacd runs. Run T1 against it.
3. Add the `/remote/` WebSocket location to nginx and the service worker `NETWORK_ONLY` list (D1). Purge the Cloudflare cache after the web bundle changes.
4. Enable on the production instance after it passes. Record the change in the release-tools instance manual.
5. Phase B: `remote_access_sync_hints` folds notifications into the control socket and suppresses device-activity polling.
6. MH: threshold tuning, fuzzing of the frame parser and handshake JSON, external review, and evaluation of multi-node PostgreSQL (v2).

---

## 25. Open risks

- **SRP on Web.** SRP-6a with the 2048-bit group uses Dart `BigInt` on Web. dart2js may need about 1 s per handshake, and Argon2id with 64 MiB about 1 s more. This is acceptable once per grant; it should be measured in C1.
- **Android boot start.** Starting a cached `FlutterEngine` from a boot-started `specialUse` foreground service must be verified on Android 14 and 15. If OEM policy blocks it, auto start degrades to the next manual launch, and the status says so.
- **macOS.** `SMAppService` and `NSStatusItem` cannot be tested on this machine (compile probe only).
- **iOS** is a foreground-only target. Users may expect background availability; the status line says otherwise.
- **Desktop attach** frame rate and CPU on low-end Android targets. The default is 8 fps and the stream is view-first.
- **Directory trust without a PIN** (I19). The first contact trusts the server. Mitigated by TOFU pinning and by warning while the PIN is off.
- **The guacd bridge** assumes guacd can reach the server address it was contacted from. Typical Docker networks satisfy this. If not, the bridge times out and the capability flag stays off by default.
- **Multi-window targets.** Sessions in secondary windows need that window's control socket. If the window process is hung, attach fails with `REMOTE_INSTANCE_GONE`.
- **Linux serial** needs FFI termios structure layouts (glibc x86_64 and aarch64). Other libc variants are unverified.
- **`app_controller.dart`** is touched by several slices. Merges must keep each slice's hook lines intact.
