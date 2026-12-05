# Install and deploy the self-hosted service

[中文](server.md) · [Install overview](../INSTALLATION.en.md) · [README](../../README.md) · [Advanced options](../../deploy/README.md)

## Choose a deployment

| Setup | What it provides |
| --- | --- |
| API only | Native clients connect to the API; no bundled browser UI |
| API + Web | Separate API and nginx images, one browser origin |
| API + Web + HTTPS | Public browser origin through the optional Caddy edge |
| Add desktop/share overlays | guacd and explicitly enabled temporary access |

`server/Dockerfile` builds **only the API**. The Web image is built separately from the root `Dockerfile`. Neither a public hosted service nor a pre-published container image is assumed. Use Docker with Compose **2.24+**; the HTTPS overlays use `!reset`. Docker builds download pinned toolchains/dependencies, so the host does not need Flutter/Rust installed for this route.

## 1. Get the repository

Use a GitHub account with access to the private repository. With GitHub CLI, `gh auth login` and `gh auth setup-git` configure HTTPS credentials; SSH-key Git authentication also works.

```sh
git clone https://github.com/aterm-project/atermius.git
cd atermius
cp deploy/.env.example deploy/.env
chmod 600 deploy/.env
```

Compose resolves paths from `deploy/`: both the API and the Web build context are the repository root `..`, using `server/Dockerfile` and the root `Dockerfile` respectively. Run the commands below from the repository root. For an existing installation, keep the current environment/volumes and use the update section instead of repeating initialization.

## 2. Local same-host trial

Edit `deploy/.env` before starting. For a local browser at port 8081:

```dotenv
ATERMIUS_ADMIN_USERNAMES=admin@example.com
ATERMIUS_PUBLIC_ORIGIN=http://localhost:8081
```

Use your intended administrator username. Registration stays closed by default; the first account uses a bootstrap token. Organization creation defaults to configured instance administrators. HTTP is only for loopback development; another computer or phone needs the HTTPS setup below. (For a development server with a self-signed certificate, native clients have a development-only [Allow insecure connection](../GETTING_STARTED.en.md#development-servers-allow-insecure-connection) switch on the sign-in page; never use it for real data.)

### Generate the database key before the first start

`deploy/.env.example` turns on SQLCipher encryption at rest for new instances with `ATERMIUS_DATABASE_KEY_FILE=/keys/database.key`. The key lives on the separate `atermius-keys` volume mounted at `/keys`, never in `/data`, so a copied data volume, database file or backup snapshot reveals nothing on its own. Create the key once, before the first `up`; a configured but missing key stops startup:

```sh
docker compose --env-file deploy/.env \
  -f deploy/compose.yaml -f deploy/compose.web.yaml \
  run --build --rm --no-deps server database-key-generate --out /keys/database.key
```

The command writes a new random 32-byte file with mode `0600` and never overwrites an existing key. Back it up right away, separately from the data volume and from backup archives ([database encryption runbook](../runbooks/database-encryption.md#back-up-the-key)); without it the database cannot be opened. To run without encryption, set `ATERMIUS_DATABASE_KEY_FILE=` (empty) instead; the admin overview then reports `database_encryption: disabled` and the server logs a warning at startup.

```sh
docker compose --env-file deploy/.env \
  -f deploy/compose.yaml -f deploy/compose.web.yaml config --quiet
docker compose --env-file deploy/.env \
  -f deploy/compose.yaml -f deploy/compose.web.yaml up -d --build
docker compose --env-file deploy/.env \
  -f deploy/compose.yaml -f deploy/compose.web.yaml ps
curl --fail http://127.0.0.1:8080/health/ready
```

Open **http://localhost:8081**. The API is bound on loopback 8080 and Web on loopback 8081. A healthy API alone does not verify the frontend, proxy or browser storage.

For API-only deployments omit `compose.web.yaml`, set the public/API origin to the API endpoint (for example `http://localhost:8080` for this local trial), and use a native client. The API-only image does not contain a browser index or guest/join landing UI.

## 3. Create the first account

On a fresh instance run:

```sh
docker compose --env-file deploy/.env \
  -f deploy/compose.yaml -f deploy/compose.web.yaml exec -T server \
  /usr/local/bin/atermius-server bootstrap
```

Keep the printed one-use token private. In the Web/client server-account flow enter the instance origin, your administrator username, your chosen password and that bootstrap token. Save the recovery material. The allowlisted username must match if you want instance-admin/organization-creation features.

Once consumed, bootstrap is not the normal way to add users. Use the instance's account invitation/registration controls. Organization invitations are a separate membership step and cannot bypass account policy. Use the same active overlay list when running operational `exec` commands on a more advanced stack.

## 4. HTTPS for other machines

Configure DNS and reachability for your own domain, then set:

```dotenv
ATERMIUS_CADDY_DOMAIN=atermius.example.com
ATERMIUS_CADDY_ACME_EMAIL=admin@example.com
ATERMIUS_PUBLIC_ORIGIN=https://atermius.example.com
```

Replace the examples with real operator-owned values. Allow the edge's HTTP/HTTPS ports through the intended firewall. Deploy at the origin root; the public origin has scheme/host/port and no `/api/v1` suffix. Apply the overlays in order:

```sh
docker compose --env-file deploy/.env \
  -f deploy/compose.yaml -f deploy/compose.web.yaml \
  -f deploy/compose.caddy.yaml -f deploy/compose.web-edge.yaml config --quiet
docker compose --env-file deploy/.env \
  -f deploy/compose.yaml -f deploy/compose.web.yaml \
  -f deploy/compose.caddy.yaml -f deploy/compose.web-edge.yaml up -d --build
curl --fail https://atermius.example.com/health/ready
```

The web-edge overlay is essential: it switches Caddy from API-only routing to nginx. It removes the loopback Web publishing; Caddy exposes the application origin. If you use your own TLS proxy instead, preserve same-origin API/WebSocket routing and consult [the edge runbook](../runbooks/https-edge-proxy.md). Check the external certificate and readiness URL; localhost-only health is not public HTTPS acceptance.

## 5. Enable temporary guest access only when needed

Registered-user organizations/Host sharing are SQLite capabilities. Temporary browser SSH/RDP additionally needs guacd and the trusted gateway. Set these in the environment used by the stack:

```dotenv
ATERMIUS_SHARE_LINKS_ENABLED=true
ATERMIUS_SHARE_ALLOW_CIDRS=10.20.0.0/16
ATERMIUS_SHARE_ALLOW_PORTS=22,3389
ATERMIUS_SHARE_DENY_CIDRS=172.16.0.0/12
ATERMIUS_SHARE_VNC_ENABLED=false
```

Use your actual narrow target networks/ports. The policy creates no network route; guacd must be able to reach the target. Keep API/guacd/database networks denied. If your targets overlap the example deny range, design explicit isolation and deny rules instead of simply exposing the whole container network. Loopback, metadata and other forbidden targets remain rejected.

For the Caddy/Web setup above:

```sh
docker compose --env-file deploy/.env \
  -f deploy/compose.yaml -f deploy/compose.web.yaml \
  -f deploy/compose.desktop.yaml -f deploy/compose.share.yaml \
  -f deploy/compose.caddy.yaml -f deploy/compose.web-edge.yaml config --quiet
docker compose --env-file deploy/.env \
  -f deploy/compose.yaml -f deploy/compose.web.yaml \
  -f deploy/compose.desktop.yaml -f deploy/compose.share.yaml \
  -f deploy/compose.caddy.yaml -f deploy/compose.web-edge.yaml up -d --build
```

`share-gateway-key` is a separate persistent key volume outside `/data`. The gateway can decrypt access capsules and observe sessions; it is not zero-knowledge. Losing that key makes existing capsules stale and requires owners to reseal. Do not publish guacd's port. Check `/api/v1/instance` capabilities and then test a dedicated target. See [cloud sharing](../CLOUD-SHARING.md) for policy, owner/guest flows, quotas and revocation.

PostgreSQL cloud routes remain closed. A PostgreSQL sync-core deployment has additional keys/migration/restore prerequisites and is documented in [deployment reference](../../deploy/README.md#postgresql-runtime-and-offline-restore-cutover); it is not a substitute for this SQLite cloud setup.

## 6. Regular browser SSH

This is separate from guest access. Relay is available once `ATERMIUS_RELAY_ENABLED=true` and the exact `ATERMIUS_PUBLIC_ORIGIN` are set: signed-in users can then reach any port on any address except loopback, link-local, unspecified, multicast, broadcast and cloud-metadata addresses, which are always rejected (a fixed, non-configurable rule; while the [remote-access desktop bridge](#remote-access-between-devices) is on, the server's guacd-facing address is refused too). The server opens these connections from its own network position; restrict egress at the network layer if you need to. `ATERMIUS_RELAY_ALLOW_CIDRS` and `ATERMIUS_RELAY_ALLOW_PORTS` are retired and ignored (the server logs one warning at startup if they are set). Regular browser SSH/SFTP uses the byte Relay. Desktop/guest gateway traffic uses guacd and a different trust boundary. Each browser SSH, SFTP, Telnet or remote desktop session holds one Relay connection; an account may hold up to `ATERMIUS_RELAY_MAX_CONNECTIONS_PER_USER` at once (1–256, default 64), the whole instance 256.

## 7. Update, back up and diagnose

Record the exact environment file and **complete overlay list** you used. Reuse that list for `config --quiet`, `up`, `ps`, `logs` and `exec`; omitting an overlay can remove its configuration. `--quiet` validates configuration without printing resolved secrets.

Keep the same data-volume name. Back up through the [instance backup/restore runbook](../runbooks/instance-backup-restore.md), including its separate key requirements. Before updating, stop new traffic as appropriate, update the repository with `git pull --ff-only` from its root, and rebuild/recreate the same stack. Do not overwrite `deploy/.env` or remove volumes as an upgrade procedure.

**Upgrade note: database encryption.** This release adds the `/keys` volume (`ATERMIUS_KEYS_VOLUME_NAME`, default `atermius-keys`) and `ATERMIUS_DATABASE_KEY_FILE`. An existing instance keeps its plaintext database (the admin overview reports encryption as disabled and the server logs one warning) until you follow [enable encryption on an existing instance](../runbooks/database-encryption.md#enable-encryption-on-an-existing-instance): back up, generate the key, stop the server, run `database-encrypt --server-stopped`, start, and back up again. Do not just copy `ATERMIUS_DATABASE_KEY_FILE` from the new `.env.example` into an existing `deploy/.env`: the server refuses to start with `DATABASE_NOT_ENCRYPTED` until the database has been encrypted. Encryption is one-way, and older releases cannot open an encrypted database or its archives. Rebuilding now also compiles SQLCipher and OpenSSL, so the first build takes a few minutes longer. PostgreSQL sync-core data is not covered; use storage-level encryption for PostgreSQL.

**Upgrade note: per-record history limit.** The server now keeps at most 20 revisions of each synced record and prunes older ones at commit time and during hourly maintenance; existing longer histories shrink after the upgrade. Set `ATERMIUS_RECORD_HISTORY_LIMIT` (2 through 1000, default 20) in the server environment to change the deployment default, or change the value at runtime as an instance administrator with `PUT /api/v1/admin/sync-policy`. PostgreSQL sync-core deployments apply `server/migrations/postgres/0042_instance_sync_policy.sql` before starting this release.

**Upgrade note for instance security.** PostgreSQL deployments apply pending migrations through `server/migrations/postgres/0045_cli_device_access.sql` before starting the new server. SQLite applies its migrations at startup. The updated GUI supplies device-code approval and the Admin security settings.

Use `ps`, `/health/ready`, the external Web page and sanitized server logs to separate API, proxy, policy and target failures. Copying files out of a running SQLite volume is not a complete instance-backup procedure. Optional MFA, object storage, provider push and monitoring remain in the [deployment reference](../../deploy/README.md).

To move from the pre-merge side-by-side `server` + `web` checkouts: take a backup with the runbook first, copy the old `deploy/.env` into the new clone's `deploy/.env` (keep `chmod 600`), keep the same data-volume name, Compose project name (if you set one explicitly) and complete overlay list, then rebuild the same stack from the new clone. Do not run bootstrap again on an existing instance.

For a Rust developer build only:

```sh
rustup toolchain install 1.94.1
cargo +1.94.1 build --locked --manifest-path server/Cargo.toml --jobs 8
cargo +1.94.1 test --locked --manifest-path server/Cargo.toml --jobs 2 -- --test-threads=2
```

The source CI uses Rust 1.94.1. Full native client/platform acceptance and public production deployment are separate from these checks.

## Cloud-owned SSH sessions

Set `ATERMIUS_CLOUD_SSH_ENABLED=true` and the client's exact `ATERMIUS_PUBLIC_ORIGIN` in `deploy/.env` (HTTPS outside local development), then rebuild/restart the API and Web images. The instance advertises `cloud_ssh`; the host editor's **Connection source** then offers **Server** for SSH hosts (Server Sync), and running cloud hosts are shown first in the ordinary Home list with a cloud badge and tinted background. No guacd, tmux or system SSH binary is required. Cloud SSH uses Relay's destination-address restrictions independently of the Relay enable flag.

Cloud SSH reaches hosts from the server container. Both the host and container need working IPv6 egress for IPv6 targets; host connectivity alone is insufficient. Append `-f deploy/compose.cloud-egress.yaml` to the existing Compose file list (omit `deploy/` when running inside it). Set `ATERMIUS_CLOUD_EGRESS_IPV4_SUBNET` and `ATERMIUS_CLOUD_EGRESS_IPV6_SUBNET` to non-overlapping networks. On older Docker versions, also verify IPv6 forwarding and outbound NAT. Keep destination validation enabled. Private target addresses still require a route from the server.

Device exits leave cloud windows running; a server process restart ends them. This SQLite-only feature lets the server use SSH credentials and process terminal contents; see [feature boundaries](../FEATURES.md#server-sync-ssh--服务端同步-ssh). Existing reverse proxies must forward `/cloud-ssh/` with WebSocket Upgrade; the repository nginx configuration includes it.

## Remote access between devices

Remote access lets a signed-in device of an account connect hosts through another device of the same account, open consoles and serial ports on it, and view or control its sessions. Device-to-device traffic is end-to-end encrypted; the server routes it and cannot authorize it. It is off by default. Set in `deploy/.env`:

```dotenv
ATERMIUS_REMOTE_ACCESS_ENABLED=true
# Optional: browser RDP/VNC through a device, run by this server's guacd.
ATERMIUS_REMOTE_ACCESS_SERVER_DESKTOP=false
# Simultaneous device links per account, 1–64.
ATERMIUS_REMOTE_ACCESS_MAX_LINKS_PER_USER=16
```

`ATERMIUS_PUBLIC_ORIGIN` must be the exact client origin. Rebuild/restart with your complete overlay list; the instance then advertises `remote_access`. A malformed value keeps the feature off and logs a startup warning. Remote access needs the SQLite runtime: on PostgreSQL the capability is never advertised and `/api/v1/remote/*` returns `503 PG_SYNC_SCOPE_LIMITED`.

Existing reverse proxies must forward `/remote/` with WebSocket Upgrade (`/remote/v1/control`, `/remote/v1/link`, `/remote/v1/desktop`); the repository nginx configuration includes it, and Caddy forwards everything. Device links can stay open for hours and are pinged every 30 seconds, so keep proxy read timeouts above a minute.

`ATERMIUS_REMOTE_ACCESS_SERVER_DESKTOP=true` also needs guacd (add `-f deploy/compose.desktop.yaml`) and advertises `remote_access_server_desktop`. Only browsers use it, and the server then sees those desktops and their logins. **While the bridge is on, the server's guacd-facing address joins the fixed Relay destination floor**: Relay and `/desktop/v1/connect` refuse that address on every port. Relay to the server host's other addresses keeps working.

User guide, trust model, limits and audit events: [Remote access](../REMOTE-ACCESS.md).
