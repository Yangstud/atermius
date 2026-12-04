//! Remote access control plane over real sockets (docs/REMOTE-ACCESS-DESIGN.md
//! §4.2–4.3, §7, §23; protocol §§4–6): tickets, Origin, `hello`, adverts, the
//! device directory, `device.changed` scoping, caps, inbound rate, pre-auth
//! admission under a flood, and revocation of live control sockets.

use std::{
    net::{Ipv4Addr, SocketAddr},
    path::PathBuf,
    time::{Duration, Instant},
};

use axum::{
    Router,
    body::Body,
    http::{HeaderMap, Method, Request, StatusCode},
};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use chrono::{SecondsFormat, Utc};
use ed25519_dalek::{Signer, SigningKey};
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tokio::{
    net::{TcpListener, TcpSocket, TcpStream},
    task::JoinHandle,
    time::timeout,
};
use tokio_tungstenite::{
    MaybeTlsStream, WebSocketStream, client_async, connect_async,
    tungstenite::{
        self, Message,
        client::IntoClientRequest,
        http::{HeaderValue, header::ORIGIN},
    },
};
use tower::ServiceExt;
use uuid::Uuid;

use atermius_server::{
    AppState, AuthRateLimits, BackupReplicationEnv, Config, RemoteAccessConfig, open_state, router,
};

const PUBLIC_ORIGIN: &str = "https://app.example.test";
const CONTROL_PATH: &str = "/remote/v1/control";

type Socket = WebSocketStream<MaybeTlsStream<TcpStream>>;

#[derive(Clone)]
struct Identity {
    user_id: String,
    device_id: String,
    session_id: String,
    access_token: String,
    signing: SigningKey,
}

struct TestServer {
    state: AppState,
    app: Router,
    addr: SocketAddr,
    task: JoinHandle<Result<(), std::io::Error>>,
    data_dir: PathBuf,
}

fn enabled() -> RemoteAccessConfig {
    RemoteAccessConfig {
        enabled: true,
        ..RemoteAccessConfig::default()
    }
}

impl TestServer {
    async fn start(remote_access: bool) -> Self {
        let data_dir = std::env::temp_dir().join(format!("atermius-remote-ws-{}", Uuid::new_v4()));
        let database_url = format!("sqlite://{}/atermius.db?mode=rwc", data_dir.display());
        let config = Config {
            data_dir: data_dir.clone(),
            backup_archive_dir: None,
            backup_key_file: None,
            backup_replication_env: BackupReplicationEnv::default(),
            mfa_encryption_key_file: None,
            database_key_file: None,
            backup_retention_count: None,
            registration_open: false,
            guacd_address: None,
            relay_enabled: false,
            terminal_collaboration_enabled: false,
            relay_max_connections_per_user: 4,
            public_origin: Some(PUBLIC_ORIGIN.to_owned()),
            web_dir: None,
            max_object_bytes: 64 * 1024 * 1024,
            max_request_bytes: 1024 * 1024,
            history_retention_days: 90,
            record_restore_retention_days: 30,
            vault_deletion_grace_seconds: 7 * 24 * 60 * 60,
            account_deletion_grace_seconds: 7 * 24 * 60 * 60,
            audit_retention_days: 365,
            object_gc_grace_seconds: 60,
            record_history_limit: 20,
            admin_usernames: Vec::new(),
            auth_rate_limits: AuthRateLimits::default(),
        };
        let state = open_state(&database_url, config)
            .await
            .expect("open isolated database");
        state.remote_access.set_config(if remote_access {
            enabled()
        } else {
            RemoteAccessConfig::default()
        });
        let app = router(state.clone()).await;
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind test server");
        let addr = listener.local_addr().unwrap();
        let server_app = app.clone();
        let task = tokio::spawn(async move {
            axum::serve(
                listener,
                server_app.into_make_service_with_connect_info::<SocketAddr>(),
            )
            .await
        });
        Self {
            state,
            app,
            addr,
            task,
            data_dir,
        }
    }

    async fn stop(self) {
        self.task.abort();
        let _ = self.task.await;
        self.state.db.close().await;
        let _ = tokio::fs::remove_dir_all(self.data_dir).await;
    }

    async fn request(
        &self,
        method: Method,
        path: &str,
        identity: Option<&Identity>,
        body: Option<String>,
    ) -> (StatusCode, HeaderMap, Value) {
        let mut builder = Request::builder()
            .method(method)
            .uri(path)
            .header("x-atermius-capability-marker", "v2")
            .header("content-type", "application/json");
        if let Some(identity) = identity {
            builder = builder.header("authorization", format!("Bearer {}", identity.access_token));
        }
        let request = builder
            .body(body.map(Body::from).unwrap_or_else(Body::empty))
            .unwrap();
        let response = self
            .app
            .clone()
            .oneshot(request)
            .await
            .expect("route response");
        let status = response.status();
        let headers = response.headers().clone();
        let bytes = axum::body::to_bytes(response.into_body(), 1 << 20)
            .await
            .expect("read response");
        let value = if bytes.is_empty() {
            Value::Null
        } else {
            serde_json::from_slice(&bytes).unwrap_or(Value::Null)
        };
        (status, headers, value)
    }

    fn url(&self) -> String {
        format!("ws://{}{CONTROL_PATH}", self.addr)
    }

    async fn capabilities(&self) -> Vec<String> {
        let (status, _, body) = self
            .request(Method::GET, "/api/v1/instance", None, None)
            .await;
        assert_eq!(status, StatusCode::OK);
        body["capabilities"]
            .as_array()
            .unwrap()
            .iter()
            .map(|value| value.as_str().unwrap().to_owned())
            .collect()
    }

    async fn ticket(&self, identity: &Identity, instance_id: &str) -> String {
        let (status, _, body) = self
            .request(
                Method::POST,
                "/api/v1/remote/control-tickets",
                Some(identity),
                Some(json!({"instance_id": instance_id}).to_string()),
            )
            .await;
        assert_eq!(status, StatusCode::CREATED, "{body}");
        body["ticket"].as_str().unwrap().to_owned()
    }

    async fn devices(&self, identity: &Identity) -> Vec<Value> {
        let (status, _, body) = self
            .request(Method::GET, "/api/v1/remote/devices", Some(identity), None)
            .await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert!(body["server_time"].is_string());
        body["devices"].as_array().unwrap().clone()
    }

    async fn device(&self, viewer: &Identity, device_id: &str) -> Option<Value> {
        self.devices(viewer)
            .await
            .into_iter()
            .find(|device| device["device_id"] == device_id)
    }

    /// A control socket that completed `hello`/`welcome`.
    async fn control(&self, identity: &Identity, primary: bool, roles: &[&str]) -> Control {
        let instance_id = new_instance_id();
        let ticket = self.ticket(identity, &instance_id).await;
        let mut socket = connect(&self.url(), None)
            .await
            .expect("upgrade control socket");
        send_json(
            &mut socket,
            hello(&ticket, &instance_id, primary, roles, "linux"),
        )
        .await;
        let welcome = next_json(&mut socket).await;
        assert_eq!(welcome["type"], "welcome", "{welcome}");
        Control {
            socket,
            instance_id,
            welcome,
        }
    }
}

struct Control {
    socket: Socket,
    instance_id: String,
    welcome: Value,
}

fn new_instance_id() -> String {
    URL_SAFE_NO_PAD.encode(Uuid::new_v4().as_bytes())
}

fn hello(ticket: &str, instance_id: &str, primary: bool, roles: &[&str], platform: &str) -> Value {
    json!({
        "type": "hello",
        "v": 1,
        "ticket": ticket,
        "instance_id": instance_id,
        "primary": primary,
        "roles": roles,
        "client": {"platform": platform, "version": "1.0.6+7"},
        "device_name": "Test Laptop",
    })
}

async fn connect(url: &str, origins: Option<&[&str]>) -> Result<Socket, tungstenite::Error> {
    let mut request = url.into_client_request().unwrap();
    for origin in origins.unwrap_or_default() {
        request
            .headers_mut()
            .append(ORIGIN, HeaderValue::from_str(origin).unwrap());
    }
    connect_async(request).await.map(|(socket, _)| socket)
}

fn http_status(error: tungstenite::Error) -> (StatusCode, Value) {
    match error {
        tungstenite::Error::Http(response) => {
            let status = StatusCode::from_u16(response.status().as_u16()).unwrap();
            let body = response
                .body()
                .as_deref()
                .and_then(|bytes| serde_json::from_slice(bytes).ok())
                .unwrap_or(Value::Null);
            (status, body)
        }
        other => panic!("expected an HTTP rejection, got {other:?}"),
    }
}

async fn send_json(socket: &mut Socket, value: Value) {
    socket
        .send(Message::Text(value.to_string().into()))
        .await
        .unwrap();
}

/// The next text frame as JSON, within 3 s.
async fn next_json(socket: &mut Socket) -> Value {
    timeout(Duration::from_secs(3), async {
        loop {
            match socket.next().await {
                Some(Ok(Message::Text(text))) => {
                    return serde_json::from_str::<Value>(&text).unwrap();
                }
                Some(Ok(Message::Ping(_) | Message::Pong(_))) => continue,
                other => panic!("expected a text frame, got {other:?}"),
            }
        }
    })
    .await
    .expect("text frame deadline")
}

/// Sends a frame with a fresh id and returns the `ack`/`error` for it.
async fn call(socket: &mut Socket, mut frame: Value) -> Value {
    let id = Uuid::new_v4().to_string();
    frame["id"] = json!(id);
    send_json(socket, frame).await;
    loop {
        let reply = next_json(socket).await;
        if reply["id"] == id {
            return reply;
        }
    }
}

/// Waits for a close frame within `within`, skipping other frames.
async fn expect_close(socket: &mut Socket, code: u16, within: Duration) {
    let frame = timeout(within, async {
        loop {
            match socket.next().await {
                Some(Ok(Message::Close(Some(frame)))) => return frame,
                Some(Ok(Message::Close(None))) | None => {
                    panic!("socket ended without a close code")
                }
                Some(Err(error)) => panic!("socket failed before closing: {error}"),
                Some(Ok(_)) => continue,
            }
        }
    })
    .await
    .unwrap_or_else(|_| panic!("no close {code} within {within:?}"));
    assert_eq!(
        u16::from(frame.code),
        code,
        "close reason {:?}",
        frame.reason
    );
}

/// Waits (≤ 3 s) until every frame of `expected` has arrived; frames in
/// between that are not expected are skipped.
async fn expect_frames(socket: &mut Socket, expected: &[Value]) {
    let mut missing: Vec<&Value> = expected.iter().collect();
    let mut seen = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(3);
    while !missing.is_empty() {
        let left = deadline.saturating_duration_since(Instant::now());
        let frame = match timeout(left, socket.next()).await {
            Ok(Some(Ok(Message::Text(text)))) => serde_json::from_str::<Value>(&text).unwrap(),
            Ok(Some(Ok(Message::Ping(_) | Message::Pong(_)))) => continue,
            other => panic!("expected {missing:?}, saw {seen:?}, then {other:?}"),
        };
        missing.retain(|value| **value != frame);
        seen.push(frame);
    }
}

/// Asserts that no text frame arrives for `quiet`.
async fn expect_quiet(socket: &mut Socket, quiet: Duration) {
    let started = Instant::now();
    while let Some(left) = quiet.checked_sub(started.elapsed()) {
        match timeout(left, socket.next()).await {
            Err(_) => return,
            Ok(Some(Ok(Message::Ping(_) | Message::Pong(_)))) => continue,
            Ok(other) => panic!("expected silence, got {other:?}"),
        }
    }
}

struct AdvertFlags {
    seq: i64,
    remote_access: bool,
    locked: bool,
    session_sync: bool,
    issued_at: chrono::DateTime<Utc>,
}

impl AdvertFlags {
    fn on(seq: i64) -> Self {
        Self {
            seq,
            remote_access: true,
            locked: false,
            session_sync: false,
            issued_at: Utc::now(),
        }
    }
}

fn advert_value(identity: &Identity, flags: &AdvertFlags) -> Value {
    json!({
        "format": "atermius-remote-advert-v1",
        "account_id": identity.user_id,
        "device_id": identity.device_id,
        "seq": flags.seq,
        "issued_at": flags.issued_at.to_rfc3339_opts(SecondsFormat::Secs, true),
        "remote_access": flags.remote_access,
        "locked": flags.locked,
        "session_sync": flags.session_sync,
        "pin_required": true,
        "pin_locked": false,
        "features": ["attach_terminal", "egress"],
        "device_name": "Office PC",
        "platform": "linux",
        "app_version": "1.0.6+7",
    })
}

fn sign(signing: &SigningKey, advert: &Value) -> String {
    let jcs = serde_jcs::to_string(advert).unwrap();
    let mut message = b"atermius-remote-advert-v1\x00".to_vec();
    message.extend_from_slice(jcs.as_bytes());
    URL_SAFE_NO_PAD.encode(signing.sign(&message).to_bytes())
}

fn advertise_frame(identity: &Identity, flags: &AdvertFlags) -> Value {
    let advert = advert_value(identity, flags);
    let signature = sign(&identity.signing, &advert);
    json!({"type": "advertise", "advert": advert, "signature": signature})
}

async fn seed_user(state: &AppState, label: &str) -> Identity {
    let user_id = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO users(user_id,username,created_at) VALUES(?,?,?)")
        .bind(&user_id)
        .bind(format!("{label}-{}@example.test", Uuid::new_v4()))
        .bind(Utc::now().to_rfc3339_opts(SecondsFormat::Millis, true))
        .execute(&state.db)
        .await
        .unwrap();
    seed_device(state, &user_id, label).await
}

async fn seed_device(state: &AppState, user_id: &str, label: &str) -> Identity {
    let device_id = Uuid::new_v4().to_string();
    let session_id = Uuid::new_v4().to_string();
    let access_token = format!("remote-test-{label}-{}", Uuid::new_v4());
    let signing = SigningKey::from_bytes(&Sha256::digest(device_id.as_bytes()).into());
    let now = Utc::now();
    let created_at = now.to_rfc3339_opts(SecondsFormat::Millis, true);
    sqlx::query("INSERT INTO devices(device_id,user_id,name,signing_public_key,encryption_public_key,created_at) VALUES(?,?,?,?,?,?)")
        .bind(&device_id)
        .bind(user_id)
        .bind(label)
        .bind(URL_SAFE_NO_PAD.encode(signing.verifying_key().to_bytes()))
        .bind(URL_SAFE_NO_PAD.encode([0x31; 32]))
        .bind(&created_at)
        .execute(&state.db)
        .await
        .unwrap();
    sqlx::query("INSERT INTO sessions(session_id,user_id,device_id,family_id,access_hash,refresh_hash,access_expires_at,refresh_expires_at,created_at) VALUES(?,?,?,?,?,?,?,?,?)")
        .bind(&session_id)
        .bind(user_id)
        .bind(&device_id)
        .bind(Uuid::new_v4().to_string())
        .bind(hex::encode(Sha256::digest(access_token.as_bytes())))
        .bind(hex::encode(Sha256::digest(format!("refresh-{access_token}").as_bytes())))
        .bind((now + chrono::Duration::minutes(30)).to_rfc3339_opts(SecondsFormat::Millis, true))
        .bind((now + chrono::Duration::days(30)).to_rfc3339_opts(SecondsFormat::Millis, true))
        .bind(&created_at)
        .execute(&state.db)
        .await
        .unwrap();
    Identity {
        user_id: user_id.to_owned(),
        device_id,
        session_id,
        access_token,
        signing,
    }
}

/// A second login session of the same device.
async fn seed_session(state: &AppState, identity: &Identity) -> Identity {
    let session_id = Uuid::new_v4().to_string();
    let access_token = format!("remote-test-session-{}", Uuid::new_v4());
    let now = Utc::now();
    sqlx::query("INSERT INTO sessions(session_id,user_id,device_id,family_id,access_hash,refresh_hash,access_expires_at,refresh_expires_at,created_at) VALUES(?,?,?,?,?,?,?,?,?)")
        .bind(&session_id)
        .bind(&identity.user_id)
        .bind(&identity.device_id)
        .bind(Uuid::new_v4().to_string())
        .bind(hex::encode(Sha256::digest(access_token.as_bytes())))
        .bind(hex::encode(Sha256::digest(format!("refresh-{access_token}").as_bytes())))
        .bind((now + chrono::Duration::minutes(30)).to_rfc3339_opts(SecondsFormat::Millis, true))
        .bind((now + chrono::Duration::days(30)).to_rfc3339_opts(SecondsFormat::Millis, true))
        .bind(now.to_rfc3339_opts(SecondsFormat::Millis, true))
        .execute(&state.db)
        .await
        .unwrap();
    Identity {
        session_id,
        access_token,
        ..identity.clone()
    }
}

#[tokio::test]
async fn remote_access_flag_off_answers_503_and_hides_the_capability() {
    let server = TestServer::start(false).await;
    let user = seed_user(&server.state, "off").await;
    assert!(
        !server
            .capabilities()
            .await
            .contains(&"remote_access".to_owned())
    );
    let (status, _, body) = server
        .request(Method::GET, "/api/v1/remote/devices", Some(&user), None)
        .await;
    assert_eq!(
        (status, body["error"]["code"].as_str()),
        (
            StatusCode::SERVICE_UNAVAILABLE,
            Some("REMOTE_ACCESS_DISABLED")
        )
    );
    let (status, _, body) = server
        .request(
            Method::POST,
            "/api/v1/remote/control-tickets",
            Some(&user),
            Some(json!({"instance_id": new_instance_id()}).to_string()),
        )
        .await;
    assert_eq!(
        (status, body["error"]["code"].as_str()),
        (
            StatusCode::SERVICE_UNAVAILABLE,
            Some("REMOTE_ACCESS_DISABLED")
        )
    );
    let (status, body) = http_status(
        connect(&server.url(), None)
            .await
            .err()
            .expect("upgrade refused"),
    );
    assert_eq!(
        (status, body["error"]["code"].as_str()),
        (
            StatusCode::SERVICE_UNAVAILABLE,
            Some("REMOTE_ACCESS_DISABLED")
        )
    );

    // Turning the flag on exposes the capability and the routes.
    server.state.remote_access.set_config(enabled());
    assert!(
        server
            .capabilities()
            .await
            .contains(&"remote_access".to_owned())
    );
    assert!(server.devices(&user).await.is_empty());
    let (status, _, _) = server
        .request(Method::GET, "/api/v1/remote/devices", None, None)
        .await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    server.stop().await;
}

#[tokio::test]
async fn remote_access_tickets_origin_and_hello_are_enforced() {
    let server = TestServer::start(true).await;
    let user = seed_user(&server.state, "hello").await;

    for body in [
        "{}".to_owned(),
        "not json".to_owned(),
        json!({"instance_id": "short"}).to_string(),
        json!({"instance_id": new_instance_id(), "extra": 1}).to_string(),
        json!({"instance_id": format!("{}=", &new_instance_id()[..21])}).to_string(),
    ] {
        let (status, _, reply) = server
            .request(
                Method::POST,
                "/api/v1/remote/control-tickets",
                Some(&user),
                Some(body.clone()),
            )
            .await;
        assert_eq!(
            (status, reply["error"]["code"].as_str()),
            (StatusCode::BAD_REQUEST, Some("REMOTE_INVALID_REQUEST")),
            "{body}"
        );
    }
    let (status, _, _) = server
        .request(
            Method::POST,
            "/api/v1/remote/control-tickets",
            None,
            Some(json!({"instance_id": new_instance_id()}).to_string()),
        )
        .await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);

    let instance_id = new_instance_id();
    let (status, _, issued) = server
        .request(
            Method::POST,
            "/api/v1/remote/control-tickets",
            Some(&user),
            Some(json!({"instance_id": instance_id}).to_string()),
        )
        .await;
    assert_eq!(status, StatusCode::CREATED);
    assert_eq!(issued["connect_path"], CONTROL_PATH);
    let ticket = issued["ticket"].as_str().unwrap().to_owned();
    assert_eq!(URL_SAFE_NO_PAD.decode(&ticket).unwrap().len(), 32);
    let expires_at =
        chrono::DateTime::parse_from_rfc3339(issued["expires_at"].as_str().unwrap()).unwrap();
    let lifetime = expires_at.timestamp() - Utc::now().timestamp();
    assert!((28..=31).contains(&lifetime), "{lifetime}");

    // Origin: a wrong or repeated Origin is refused before the upgrade.
    for origins in [
        &["https://attacker.example.test"][..],
        &[PUBLIC_ORIGIN, PUBLIC_ORIGIN][..],
        &["null"][..],
    ] {
        let (status, body) = http_status(
            connect(&server.url(), Some(origins))
                .await
                .err()
                .expect("origin refused"),
        );
        assert_eq!(
            (status, body["error"]["code"].as_str()),
            (StatusCode::FORBIDDEN, Some("ORIGIN_DENIED")),
            "{origins:?}"
        );
    }
    // The exact Origin is accepted (Web), and so is none (native).
    let mut socket = connect(&server.url(), Some(&[PUBLIC_ORIGIN]))
        .await
        .expect("exact origin");
    send_json(
        &mut socket,
        hello(
            &ticket,
            &instance_id,
            true,
            &["target", "requester"],
            "linux",
        ),
    )
    .await;
    let welcome = next_json(&mut socket).await;
    assert_eq!(welcome["type"], "welcome");
    assert_eq!(welcome["v"], 1);
    assert_eq!(welcome["account_id"], user.user_id);
    assert_eq!(welcome["device_id"], user.device_id);
    assert_eq!(welcome["heartbeat_seconds"], 40);
    assert_eq!(
        welcome["limits"],
        json!({"max_message_bytes": 65536, "max_sessions_per_instance": 64, "state_min_interval_ms": 250})
    );
    assert!(Uuid::parse_str(welcome["connection_id"].as_str().unwrap()).is_ok());

    // The hello recorded the device's activity name.
    let name: Option<String> =
        sqlx::query_scalar("SELECT device_name FROM device_activity WHERE device_id=?")
            .bind(&user.device_id)
            .fetch_optional(&server.state.db)
            .await
            .unwrap()
            .flatten();
    assert_eq!(name.as_deref(), Some("Test Laptop"));

    // Replay of the consumed ticket: 4401.
    let mut replay = connect(&server.url(), None).await.expect("upgrade");
    send_json(
        &mut replay,
        hello(&ticket, &instance_id, false, &["requester"], "linux"),
    )
    .await;
    expect_close(&mut replay, 4401, Duration::from_secs(3)).await;

    // A ticket is bound to the instance it was issued for.
    let other_ticket = server.ticket(&user, &new_instance_id()).await;
    let mut wrong_instance = connect(&server.url(), None).await.expect("upgrade");
    send_json(
        &mut wrong_instance,
        hello(
            &other_ticket,
            &new_instance_id(),
            false,
            &["requester"],
            "linux",
        ),
    )
    .await;
    expect_close(&mut wrong_instance, 4401, Duration::from_secs(3)).await;

    // An unknown ticket of valid shape: 4401.
    let mut unknown = connect(&server.url(), None).await.expect("upgrade");
    send_json(
        &mut unknown,
        hello(
            &URL_SAFE_NO_PAD.encode([7_u8; 32]),
            &new_instance_id(),
            false,
            &["requester"],
            "linux",
        ),
    )
    .await;
    expect_close(&mut unknown, 4401, Duration::from_secs(3)).await;

    // Malformed hellos: 4400; an oversized first frame: 1009; binary: 4400.
    let fresh = server.ticket(&user, &instance_id).await;
    for bad in [
        json!({"type": "hello", "v": 1}),
        {
            let mut value = hello(&fresh, &instance_id, false, &["observer"], "linux");
            value["roles"] = json!(["observer"]);
            value
        },
        {
            let mut value = hello(&fresh, &instance_id, false, &["requester"], "linux");
            value["v"] = json!(2);
            value
        },
        {
            let mut value = hello(&fresh, &instance_id, false, &["requester"], "linux");
            value["unexpected"] = json!(true);
            value
        },
        hello(
            &fresh,
            &instance_id,
            false,
            &["requester", "requester"],
            "linux",
        ),
        hello(&fresh, &instance_id, false, &["requester"], "plan9"),
    ] {
        let mut socket = connect(&server.url(), None).await.expect("upgrade");
        send_json(&mut socket, bad.clone()).await;
        expect_close(&mut socket, 4400, Duration::from_secs(3)).await;
    }
    let mut oversized = connect(&server.url(), None).await.expect("upgrade");
    let mut big = hello(&fresh, &instance_id, false, &["requester"], "linux");
    big["device_name"] = json!("x".repeat(5000));
    send_json(&mut oversized, big).await;
    expect_close(&mut oversized, 1009, Duration::from_secs(3)).await;
    let mut binary = connect(&server.url(), None).await.expect("upgrade");
    binary
        .send(Message::Binary(vec![0; 8].into()))
        .await
        .unwrap();
    expect_close(&mut binary, 4400, Duration::from_secs(3)).await;
    // The ticket used by none of the malformed hellos is still valid.
    let mut good = connect(&server.url(), None).await.expect("upgrade");
    send_json(
        &mut good,
        hello(&fresh, &instance_id, false, &["requester"], "linux"),
    )
    .await;
    assert_eq!(next_json(&mut good).await["type"], "welcome");

    // After welcome: a message over 64 KiB closes with 1009.
    good.send(Message::Text("x".repeat(70_000).into()))
        .await
        .unwrap();
    expect_close(&mut good, 1009, Duration::from_secs(3)).await;

    // The later hello reused the first socket's instance id: the first
    // socket was replaced (4409), one socket per instance.
    expect_close(&mut socket, 4409, Duration::from_secs(3)).await;
    server.stop().await;
}

#[tokio::test]
async fn remote_access_ticket_issuance_is_rate_limited_per_session_and_user() {
    let server = TestServer::start(true).await;
    let first = seed_user(&server.state, "rate").await;
    let second = seed_session(&server.state, &first).await;
    let third = seed_session(&server.state, &first).await;
    let post = |identity: Identity| {
        let server = &server;
        async move {
            server
                .request(
                    Method::POST,
                    "/api/v1/remote/control-tickets",
                    Some(&identity),
                    Some(json!({"instance_id": new_instance_id()}).to_string()),
                )
                .await
        }
    };
    for _ in 0..12 {
        assert_eq!(post(first.clone()).await.0, StatusCode::CREATED);
    }
    let (status, headers, body) = post(first.clone()).await;
    assert_eq!(
        (status, body["error"]["code"].as_str()),
        (StatusCode::TOO_MANY_REQUESTS, Some("REMOTE_RATE_LIMITED"))
    );
    let retry_after: u64 = headers["retry-after"].to_str().unwrap().parse().unwrap();
    assert!((1..=60).contains(&retry_after), "{retry_after}");
    for _ in 0..12 {
        assert_eq!(post(second.clone()).await.0, StatusCode::CREATED);
    }
    for _ in 0..6 {
        assert_eq!(post(third.clone()).await.0, StatusCode::CREATED);
    }
    // 30 per user per minute across all of the user's sessions.
    let (status, headers, body) = post(third.clone()).await;
    assert_eq!(
        (status, body["error"]["code"].as_str()),
        (StatusCode::TOO_MANY_REQUESTS, Some("REMOTE_RATE_LIMITED"))
    );
    assert!(headers.contains_key("retry-after"));
    // Another user is unaffected.
    let other = seed_user(&server.state, "rate-other").await;
    assert_eq!(post(other).await.0, StatusCode::CREATED);
    server.stop().await;
}

#[tokio::test]
async fn remote_access_adverts_drive_the_directory_and_accepting() {
    let server = TestServer::start(true).await;
    let target = seed_user(&server.state, "target").await;
    let viewer = seed_device(&server.state, &target.user_id, "viewer").await;
    let stranger = seed_user(&server.state, "stranger").await;

    let mut primary = server.control(&target, true, &["target"]).await;
    // Online without an advert: not listed yet (the directory lists adverts).
    assert!(server.device(&viewer, &target.device_id).await.is_none());

    let reply = call(
        &mut primary.socket,
        advertise_frame(&target, &AdvertFlags::on(1)),
    )
    .await;
    assert_eq!(reply["type"], "ack", "{reply}");
    let listed = server
        .device(&viewer, &target.device_id)
        .await
        .expect("listed after advert");
    assert_eq!(listed["self"], false);
    assert_eq!(listed["name"], "Office PC");
    assert_eq!(listed["platform"], "linux");
    assert_eq!(listed["online"], true);
    assert_eq!(listed["accepting"], true);
    assert_eq!(listed["advert"]["seq"], 1);
    assert_eq!(listed["advert"]["pin_required"], true);
    assert_eq!(listed["instances"][0]["instance_id"], primary.instance_id);
    assert_eq!(listed["instances"][0]["primary"], true);
    assert!(listed["instances"][0]["connected_at"].is_string());
    assert_eq!(listed["sessions"], json!([]));
    // The stored advert verifies with the device key as served.
    let served_signature = listed["advert_signature"].as_str().unwrap();
    assert_eq!(served_signature, sign(&target.signing, &listed["advert"]));
    let own = server.device(&target, &target.device_id).await.unwrap();
    assert_eq!(own["self"], true);

    // Rejected adverts.
    let mut forged = advertise_frame(&target, &AdvertFlags::on(2));
    forged["signature"] = json!(sign(&stranger.signing, &forged["advert"]));
    assert_eq!(
        call(&mut primary.socket, forged).await["code"],
        "BAD_ADVERT"
    );
    let mut tampered = advertise_frame(&target, &AdvertFlags::on(2));
    tampered["advert"]["locked"] = json!(true);
    assert_eq!(
        call(&mut primary.socket, tampered).await["code"],
        "BAD_ADVERT"
    );
    let mut foreign_account = AdvertFlags::on(2);
    foreign_account.seq = 2;
    let mut foreign = advert_value(&target, &foreign_account);
    foreign["account_id"] = json!(stranger.user_id);
    let signature = sign(&target.signing, &foreign);
    assert_eq!(
        call(
            &mut primary.socket,
            json!({"type": "advertise", "advert": foreign, "signature": signature})
        )
        .await["code"],
        "BAD_ADVERT"
    );
    let stale = call(
        &mut primary.socket,
        advertise_frame(&target, &AdvertFlags::on(1)),
    )
    .await;
    assert_eq!(
        (stale["code"].as_str(), stale["current_seq"].as_i64()),
        (Some("STALE_ADVERT"), Some(1))
    );
    let mut skewed = AdvertFlags::on(2);
    skewed.issued_at = Utc::now() - chrono::Duration::minutes(11);
    assert_eq!(
        call(&mut primary.socket, advertise_frame(&target, &skewed)).await["code"],
        "ADVERT_SKEW"
    );
    skewed.issued_at = Utc::now() + chrono::Duration::minutes(11);
    assert_eq!(
        call(&mut primary.socket, advertise_frame(&target, &skewed)).await["code"],
        "ADVERT_SKEW"
    );
    assert_eq!(
        server.device(&viewer, &target.device_id).await.unwrap()["advert"]["seq"],
        1
    );

    // Only the primary target instance may advertise.
    let mut secondary = server.control(&target, false, &["target"]).await;
    assert_eq!(
        call(
            &mut secondary.socket,
            advertise_frame(&target, &AdvertFlags::on(2))
        )
        .await["code"],
        "NOT_PRIMARY"
    );
    let mut requester = server.control(&viewer, true, &["requester"]).await;
    assert_eq!(
        call(
            &mut requester.socket,
            advertise_frame(&viewer, &AdvertFlags::on(1))
        )
        .await["code"],
        "NOT_TARGET"
    );

    // Session Sync: state needs session_sync in the current advert.
    let entry = json!({
        "session_id": Uuid::new_v4(),
        "protocol": "ssh",
        "kind": "host",
        "state": "connected",
        "attachable": true,
        "via": "local",
        "started_at": "2026-12-04T10:00:00Z",
        "host_id": Uuid::new_v4(),
        "viewers": 0,
        "remote_controller": false,
        "label_ct": "A".repeat(64),
    });
    let refused = call(
        &mut primary.socket,
        json!({"type": "state.snapshot", "sessions": [entry.clone()]}),
    )
    .await;
    assert_eq!(refused["code"], "SESSION_SYNC_OFF");
    let mut sync_on = AdvertFlags::on(2);
    sync_on.session_sync = true;
    assert_eq!(
        call(&mut primary.socket, advertise_frame(&target, &sync_on)).await["type"],
        "ack"
    );
    let accepted = call(
        &mut primary.socket,
        json!({"type": "state.snapshot", "sessions": [entry.clone()]}),
    )
    .await;
    assert_eq!(accepted["type"], "ack", "{accepted}");
    let listed = server.device(&viewer, &target.device_id).await.unwrap();
    assert_eq!(listed["sessions"][0]["label_ct"], entry["label_ct"]);
    assert_eq!(listed["sessions"][0]["instance_id"], primary.instance_id);

    // Other accounts see none of it.
    assert!(server.devices(&stranger).await.is_empty());

    // Offline: listed with its last advert, not accepting, no sessions.
    drop(secondary);
    primary.socket.close(None).await.unwrap();
    while primary.socket.next().await.is_some() {}
    let offline = wait_for(&server, &viewer, &target.device_id, |device| {
        device["online"] == false
    })
    .await;
    assert_eq!(offline["accepting"], false);
    assert_eq!(offline["advert"]["seq"], 2);
    assert_eq!(offline["sessions"], json!([]));
    assert!(offline["last_online_at"].is_string());

    // Reconnect: online but not accepting until it advertises again.
    let mut again = server.control(&target, true, &["target"]).await;
    let reconnected = server.device(&viewer, &target.device_id).await.unwrap();
    assert_eq!(
        (
            reconnected["online"].as_bool(),
            reconnected["accepting"].as_bool()
        ),
        (Some(true), Some(false))
    );
    assert_eq!(
        call(
            &mut again.socket,
            advertise_frame(&target, &AdvertFlags::on(3))
        )
        .await["type"],
        "ack"
    );
    assert_eq!(
        server.device(&viewer, &target.device_id).await.unwrap()["accepting"],
        true
    );
    // locked:true is not accepting.
    let mut locked = AdvertFlags::on(4);
    locked.locked = true;
    assert_eq!(
        call(&mut again.socket, advertise_frame(&target, &locked)).await["type"],
        "ack"
    );
    let listed = server.device(&viewer, &target.device_id).await.unwrap();
    assert_eq!(
        (
            listed["accepting"].as_bool(),
            listed["advert"]["locked"].as_bool()
        ),
        (Some(false), Some(true))
    );
    let mut off = AdvertFlags::on(5);
    off.remote_access = false;
    assert_eq!(
        call(&mut again.socket, advertise_frame(&target, &off)).await["type"],
        "ack"
    );
    assert_eq!(
        server.device(&viewer, &target.device_id).await.unwrap()["accepting"],
        false
    );
    let (stored_seq, enabled_flag): (i64, i64) = sqlx::query_as(
        "SELECT advert_seq,remote_access_enabled FROM remote_access_devices WHERE device_id=?",
    )
    .bind(&target.device_id)
    .fetch_one(&server.state.db)
    .await
    .unwrap();
    assert_eq!((stored_seq, enabled_flag), (5, 0));
    let audited: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM audit_events WHERE action='remote_access.advert_updated' AND resource_id=?")
        .bind(&target.device_id)
        .fetch_one(&server.state.db)
        .await
        .unwrap();
    assert!(audited >= 3, "{audited}");
    server.stop().await;
}

async fn wait_for(
    server: &TestServer,
    viewer: &Identity,
    device_id: &str,
    ready: impl Fn(&Value) -> bool,
) -> Value {
    let deadline = Instant::now() + Duration::from_secs(3);
    loop {
        if let Some(device) = server.device(viewer, device_id).await
            && ready(&device)
        {
            return device;
        }
        assert!(Instant::now() < deadline, "device state did not settle");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

#[tokio::test]
async fn remote_access_device_changed_never_reaches_another_account() {
    let server = TestServer::start(true).await;
    let target = seed_user(&server.state, "changes").await;
    let watcher = seed_device(&server.state, &target.user_id, "watcher").await;
    let stranger = seed_user(&server.state, "outsider").await;
    let mut watching = server.control(&watcher, true, &["requester"]).await;
    let mut outsider = server.control(&stranger, true, &["requester"]).await;
    for socket in [&mut watching.socket, &mut outsider.socket] {
        assert_eq!(
            call(socket, json!({"type": "subscribe", "topics": ["devices"]})).await["type"],
            "ack"
        );
    }
    assert_eq!(
        call(
            &mut watching.socket,
            json!({"type": "subscribe", "topics": ["sessions"]})
        )
        .await["code"],
        "PROTOCOL_ERROR"
    );
    let mut primary = server.control(&target, true, &["target"]).await;
    assert_eq!(
        call(
            &mut primary.socket,
            advertise_frame(&target, &AdvertFlags::on(1))
        )
        .await["type"],
        "ack"
    );

    let changed = next_json(&mut watching.socket).await;
    assert_eq!(changed["type"], "device.changed");
    assert_eq!(changed["device"]["device_id"], target.device_id);
    assert_eq!(changed["device"]["accepting"], true);
    assert_eq!(changed["device"]["self"], false);
    expect_quiet(&mut outsider.socket, Duration::from_millis(1500)).await;

    // Going offline is announced to the same account only.
    primary.socket.close(None).await.unwrap();
    let offline = next_json(&mut watching.socket).await;
    assert_eq!(
        (
            offline["type"].as_str(),
            offline["device"]["online"].as_bool()
        ),
        (Some("device.changed"), Some(false))
    );
    expect_quiet(&mut outsider.socket, Duration::from_millis(800)).await;
    server.stop().await;
}

#[tokio::test]
async fn remote_access_per_device_cap_and_inbound_rate_close_with_4429() {
    let server = TestServer::start(true).await;
    let device = seed_user(&server.state, "caps").await;
    let mut held = Vec::new();
    for _ in 0..8 {
        held.push(server.control(&device, false, &["requester"]).await);
    }
    let instance_id = new_instance_id();
    let ticket = server.ticket(&device, &instance_id).await;
    let mut ninth = connect(&server.url(), None).await.expect("upgrade");
    send_json(
        &mut ninth,
        hello(&ticket, &instance_id, false, &["requester"], "linux"),
    )
    .await;
    expect_close(&mut ninth, 4429, Duration::from_secs(3)).await;
    // Reconnecting an existing instance replaces it (4409) instead.
    let replaced_instance = held[0].instance_id.clone();
    let ticket = server.ticket(&device, &replaced_instance).await;
    let mut replacement = connect(&server.url(), None).await.expect("upgrade");
    send_json(
        &mut replacement,
        hello(&ticket, &replaced_instance, false, &["requester"], "linux"),
    )
    .await;
    assert_eq!(next_json(&mut replacement).await["type"], "welcome");
    expect_close(&mut held[0].socket, 4409, Duration::from_secs(3)).await;

    // Inbound rate: 20 frames/s with a burst of 60.
    let other = seed_user(&server.state, "chatty").await;
    let mut chatty = server.control(&other, false, &["requester"]).await;
    for _ in 0..90 {
        let frame = json!({"type": "unsubscribe", "id": Uuid::new_v4(), "topics": ["devices"]});
        if chatty
            .socket
            .send(Message::Text(frame.to_string().into()))
            .await
            .is_err()
        {
            break;
        }
    }
    expect_close(&mut chatty.socket, 4429, Duration::from_secs(3)).await;
    server.stop().await;
}

/// 600 unauthenticated sockets from one client network (127.0.1.0/24) hold
/// at most 8 pre-auth slots; an authenticated `hello` from another network
/// (127.0.0.1) is neither refused nor delayed, and the idle sockets are
/// closed by the first-frame deadline.
#[tokio::test]
async fn remote_access_preauth_flood_from_one_network_does_not_block_others() {
    let server = TestServer::start(true).await;
    let user = seed_user(&server.state, "flood").await;
    let addr = server.addr;
    let url = server.url();
    let mut attempts = Vec::new();
    for index in 0..600_u32 {
        let url = url.clone();
        attempts.push(tokio::spawn(async move {
            let local = Ipv4Addr::new(127, 0, 1, (index % 250 + 1) as u8);
            let socket = TcpSocket::new_v4().unwrap();
            socket.bind(SocketAddr::from((local, 0))).unwrap();
            let stream = socket.connect(addr).await.unwrap();
            let request = url.into_client_request().unwrap();
            match client_async(request, MaybeTlsStream::Plain(stream)).await {
                Ok((socket, _)) => Ok(socket),
                Err(error) => Err(http_status(error)),
            }
        }));
    }
    let mut held = Vec::new();
    let mut refused = 0;
    for attempt in attempts {
        match attempt.await.unwrap() {
            Ok(socket) => held.push(socket),
            Err((status, body)) => {
                assert_eq!(
                    (status, body["error"]["code"].as_str()),
                    (StatusCode::SERVICE_UNAVAILABLE, Some("REMOTE_BUSY"))
                );
                refused += 1;
            }
        }
    }
    assert!(
        held.len() <= 8,
        "one client network holds at most 8 pre-auth slots, got {}",
        held.len()
    );
    assert!(!held.is_empty());
    assert_eq!(held.len() + refused, 600);

    // While the flood's sockets still hold their slots, another network
    // authenticates promptly.
    let started = Instant::now();
    let control = server.control(&user, true, &["requester"]).await;
    let elapsed = started.elapsed();
    assert!(
        elapsed < Duration::from_secs(1),
        "authenticated hello took {elapsed:?}"
    );
    assert_eq!(control.welcome["device_id"], user.device_id);

    // The flood's sockets never sent a first frame: 4408 within 10 s.
    for mut socket in held {
        expect_close(&mut socket, 4408, Duration::from_secs(12)).await;
    }
    // Their slots are free again.
    let socket = TcpSocket::new_v4().unwrap();
    socket
        .bind(SocketAddr::from((Ipv4Addr::new(127, 0, 1, 7), 0)))
        .unwrap();
    let stream = socket.connect(addr).await.unwrap();
    assert!(
        client_async(
            url.into_client_request().unwrap(),
            MaybeTlsStream::Plain(stream)
        )
        .await
        .is_ok()
    );
    server.stop().await;
}

#[tokio::test]
async fn remote_access_revocations_close_control_sockets_within_3s() {
    let server = TestServer::start(true).await;
    let admin = seed_user(&server.state, "admin").await;
    let revoked = seed_device(&server.state, &admin.user_id, "revoked").await;
    let signed_out = seed_device(&server.state, &admin.user_id, "signedout").await;
    let swept = seed_device(&server.state, &admin.user_id, "swept").await;
    let mut watcher = server.control(&admin, true, &["target", "requester"]).await;
    assert_eq!(
        call(
            &mut watcher.socket,
            json!({"type": "subscribe", "topics": ["devices"]})
        )
        .await["type"],
        "ack"
    );

    // Device revoke: its control socket closes with 4403, its stored advert
    // goes, and the account's targets hear peer.revoked.
    let mut victim = server.control(&revoked, true, &["target"]).await;
    assert_eq!(
        call(
            &mut victim.socket,
            advertise_frame(&revoked, &AdvertFlags::on(1))
        )
        .await["type"],
        "ack"
    );
    let changed = next_json(&mut watcher.socket).await;
    assert_eq!(changed["type"], "device.changed");
    let started = Instant::now();
    let (status, _, body) = server
        .request(
            Method::POST,
            &format!("/api/v1/devices/{}/revoke", revoked.device_id),
            Some(&admin),
            None,
        )
        .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    expect_close(&mut victim.socket, 4403, Duration::from_secs(3)).await;
    assert!(started.elapsed() < Duration::from_secs(3));
    expect_frames(
        &mut watcher.socket,
        &[
            json!({"type": "peer.revoked", "device_id": revoked.device_id, "reason": "device_revoked"}),
            json!({"type": "device.removed", "device_id": revoked.device_id}),
        ],
    )
    .await;
    let rows: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM remote_access_devices WHERE device_id=?")
            .bind(&revoked.device_id)
            .fetch_one(&server.state.db)
            .await
            .unwrap();
    assert_eq!(rows, 0);
    assert!(server.device(&admin, &revoked.device_id).await.is_none());

    // Sign-out: 4401 within 3 s and peer.revoked with reason signed_out.
    let mut leaving = server.control(&signed_out, false, &["requester"]).await;
    let started = Instant::now();
    let (status, _, body) = server
        .request(
            Method::POST,
            &format!("/api/v1/devices/{}/sign-out", signed_out.device_id),
            Some(&admin),
            None,
        )
        .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    expect_close(&mut leaving.socket, 4401, Duration::from_secs(3)).await;
    assert!(started.elapsed() < Duration::from_secs(3));
    expect_frames(
        &mut watcher.socket,
        &[json!({"type": "peer.revoked", "device_id": signed_out.device_id, "reason": "signed_out"})],
    )
    .await;

    // A session revoked behind the server's back is caught by the sweeper.
    let mut sweeping = server.control(&swept, false, &["requester"]).await;
    sqlx::query("UPDATE sessions SET revoked_at=? WHERE session_id=?")
        .bind(Utc::now().to_rfc3339())
        .bind(&swept.session_id)
        .execute(&server.state.db)
        .await
        .unwrap();
    expect_close(&mut sweeping.socket, 4401, Duration::from_secs(3)).await;

    // A closed account: 4403 for every socket of it.
    sqlx::query("UPDATE users SET status='disabled' WHERE user_id=?")
        .bind(&admin.user_id)
        .execute(&server.state.db)
        .await
        .unwrap();
    expect_close(&mut watcher.socket, 4403, Duration::from_secs(3)).await;
    server.stop().await;
}
