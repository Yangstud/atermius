//! Remote access data plane over real sockets (docs/REMOTE-ACCESS-DESIGN.md
//! §4.4, §7.5, §7.9b, §23; protocol §§4.3–4.6, 9, 15): link requests and
//! tickets, pairing, frame rules, LINK_CLOSE, revocation, pre-auth admission
//! under a flood, the Web-only server desktop bridge with a fake guacd and a
//! fake target, the bridge floor and the capability strings.

use std::{
    net::{IpAddr, Ipv4Addr, SocketAddr, UdpSocket},
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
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
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpSocket, TcpStream},
    sync::mpsc,
    task::JoinHandle,
    time::timeout,
};
use tokio_tungstenite::{
    MaybeTlsStream, WebSocketStream, client_async, connect_async,
    tungstenite::{
        self, Message,
        client::IntoClientRequest,
        http::{HeaderValue, header::ORIGIN},
        protocol::{CloseFrame, frame::coding::CloseCode},
    },
};
use tower::ServiceExt;
use uuid::Uuid;

use atermius_server::{
    AppState, AuthRateLimits, BackupReplicationEnv, Config, RemoteAccessConfig, open_state, router,
};

const PUBLIC_ORIGIN: &str = "https://app.example.test";

type Socket = WebSocketStream<MaybeTlsStream<TcpStream>>;

const HELLO: u8 = 0x01;
const OPEN: u8 = 0x02;
const ACCEPT: u8 = 0x03;
const DATA: u8 = 0x05;
const WINDOW: u8 = 0x06;
const CTRL: u8 = 0x08;
const LINK_CLOSE: u8 = 0x0F;

#[derive(Clone)]
struct Identity {
    user_id: String,
    device_id: String,
    session_id: String,
    access_token: String,
    signing: SigningKey,
}

#[derive(Clone, Default)]
struct Options {
    remote_access: bool,
    server_desktop: bool,
    relay: bool,
    guacd: Option<String>,
}

impl Options {
    fn links() -> Self {
        Self {
            remote_access: true,
            ..Self::default()
        }
    }
}

struct TestServer {
    state: AppState,
    app: Router,
    addr: SocketAddr,
    task: JoinHandle<Result<(), std::io::Error>>,
    data_dir: PathBuf,
}

fn access(remote_access: bool, server_desktop: bool) -> RemoteAccessConfig {
    RemoteAccessConfig {
        enabled: remote_access,
        server_desktop,
        ..RemoteAccessConfig::default()
    }
}

impl TestServer {
    async fn start(options: Options) -> Self {
        let data_dir =
            std::env::temp_dir().join(format!("atermius-remote-link-{}", Uuid::new_v4()));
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
            guacd_address: options.guacd.clone(),
            relay_enabled: options.relay,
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
        state
            .remote_access
            .set_config(access(options.remote_access, options.server_desktop));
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
        body: Option<Value>,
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
            .body(
                body.map(|body| Body::from(body.to_string()))
                    .unwrap_or_else(Body::empty),
            )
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

    fn url(&self, path: &str) -> String {
        format!("ws://{}{path}", self.addr)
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

    /// A control socket that completed `hello`/`welcome`.
    async fn control(&self, identity: &Identity, roles: &[&str]) -> Socket {
        let instance_id = new_instance_id();
        let (status, _, body) = self
            .request(
                Method::POST,
                "/api/v1/remote/control-tickets",
                Some(identity),
                Some(json!({"instance_id": instance_id})),
            )
            .await;
        assert_eq!(status, StatusCode::CREATED, "{body}");
        let mut socket = connect(&self.url("/remote/v1/control"), None)
            .await
            .unwrap();
        send_json(
            &mut socket,
            json!({
                "type": "hello",
                "v": 1,
                "ticket": body["ticket"],
                "instance_id": instance_id,
                "primary": true,
                "roles": roles,
                "client": {"platform": "linux", "version": "1.0.6+7"},
                "device_name": "Test",
            }),
        )
        .await;
        let welcome = next_json(&mut socket).await;
        assert_eq!(welcome["type"], "welcome", "{welcome}");
        socket
    }

    /// The target's primary control socket, advertising remote access.
    async fn target(&self, identity: &Identity, features: &[&str]) -> Socket {
        let mut socket = self.control(identity, &["target"]).await;
        let ack = call(
            &mut socket,
            advertise_frame(identity, 1, true, false, features),
        )
        .await;
        assert_eq!(ack["type"], "ack", "{ack}");
        socket
    }

    async fn create_link(
        &self,
        requester: &Identity,
        target: &Identity,
        request_id: &str,
    ) -> (StatusCode, HeaderMap, Value) {
        self.request(
            Method::POST,
            "/api/v1/remote/links",
            Some(requester),
            Some(json!({
                "target_device_id": target.device_id,
                "target_instance_id": null,
                "requester_instance_id": null,
                "request_id": request_id,
            })),
        )
        .await
    }

    async fn audit_actions(&self, link_id: &str) -> Vec<String> {
        sqlx::query_scalar("SELECT action FROM audit_events WHERE resource_type='link' AND resource_id=? ORDER BY event_id")
            .bind(link_id)
            .fetch_all(&self.state.db)
            .await
            .unwrap()
    }
}

fn new_instance_id() -> String {
    URL_SAFE_NO_PAD.encode(Uuid::new_v4().as_bytes())
}

async fn connect(url: &str, origin: Option<&str>) -> Result<Socket, tungstenite::Error> {
    let mut request = url.into_client_request().unwrap();
    if let Some(origin) = origin {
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

async fn next_json(socket: &mut Socket) -> Value {
    timeout(Duration::from_secs(5), async {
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

/// The next `link.offer` on a target's control socket.
async fn next_offer(control: &mut Socket) -> Value {
    loop {
        let frame = next_json(control).await;
        if frame["type"] == "link.offer" {
            return frame;
        }
    }
}

/// Waits for a close frame within `within`, skipping other frames.
async fn expect_close(socket: &mut Socket, code: u16, within: Duration) -> String {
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
    frame.reason.to_string()
}

fn advertise_frame(
    identity: &Identity,
    seq: i64,
    remote_access: bool,
    locked: bool,
    features: &[&str],
) -> Value {
    let advert = json!({
        "format": "atermius-remote-advert-v1",
        "account_id": identity.user_id,
        "device_id": identity.device_id,
        "seq": seq,
        "issued_at": Utc::now().to_rfc3339_opts(SecondsFormat::Secs, true),
        "remote_access": remote_access,
        "locked": locked,
        "session_sync": false,
        "pin_required": true,
        "pin_locked": false,
        "features": features,
        "device_name": "Office PC",
        "platform": "linux",
        "app_version": "1.0.6+7",
    });
    let jcs = serde_jcs::to_string(&advert).unwrap();
    let mut message = b"atermius-remote-advert-v1\x00".to_vec();
    message.extend_from_slice(jcs.as_bytes());
    let signature = URL_SAFE_NO_PAD.encode(identity.signing.sign(&message).to_bytes());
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
    let access_token = format!("remote-link-{label}-{}", Uuid::new_v4());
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

// ---- link frames ----

fn frame(kind: u8, channel: u32, seq: u64, body: &[u8]) -> Message {
    let mut bytes = vec![0x01, kind];
    bytes.extend_from_slice(&channel.to_be_bytes());
    bytes.extend_from_slice(&seq.to_be_bytes());
    bytes.extend_from_slice(body);
    Message::Binary(bytes.into())
}

#[derive(Debug)]
struct Frame {
    kind: u8,
    channel: u32,
    seq: u64,
    body: Vec<u8>,
}

impl Frame {
    fn json(&self) -> Value {
        serde_json::from_slice(&self.body).expect("plaintext JSON body")
    }
}

async fn next_frame(socket: &mut Socket) -> Frame {
    timeout(Duration::from_secs(5), async {
        loop {
            match socket.next().await {
                Some(Ok(Message::Binary(bytes))) => {
                    assert!(bytes.len() >= 14, "short frame");
                    assert_eq!(bytes[0], 1);
                    return Frame {
                        kind: bytes[1],
                        channel: u32::from_be_bytes(bytes[2..6].try_into().unwrap()),
                        seq: u64::from_be_bytes(bytes[6..14].try_into().unwrap()),
                        body: bytes[14..].to_vec(),
                    };
                }
                Some(Ok(Message::Ping(_) | Message::Pong(_))) => continue,
                other => panic!("expected a binary frame, got {other:?}"),
            }
        }
    })
    .await
    .expect("binary frame deadline")
}

/// Opens a link socket and sends its first frame.
async fn link_socket(server: &TestServer, ticket: &str) -> Socket {
    let mut socket = connect(&server.url("/remote/v1/link"), None)
        .await
        .expect("upgrade link socket");
    send_json(
        &mut socket,
        json!({"type": "link", "v": 1, "ticket": ticket}),
    )
    .await;
    socket
}

/// Reads text frames until `linked`; returns it and whether `waiting` came first.
async fn expect_linked(socket: &mut Socket) -> (Value, bool) {
    let mut waited = false;
    loop {
        let frame = next_json(socket).await;
        match frame["type"].as_str() {
            Some("waiting") => waited = true,
            Some("linked") => return (frame, waited),
            other => panic!("unexpected frame {other:?}: {frame}"),
        }
    }
}

struct Pair {
    link_id: String,
    requester: Socket,
    target: Socket,
}

/// Creates a link from `requester` to `target` (whose control socket is
/// `control`) and pairs both link sockets.
async fn pair(
    server: &TestServer,
    requester: &Identity,
    target: &Identity,
    control: &mut Socket,
) -> Pair {
    let (status, _, created) = server
        .create_link(requester, target, &Uuid::new_v4().to_string())
        .await;
    assert_eq!(status, StatusCode::CREATED, "{created}");
    let offer = next_offer(control).await;
    assert_eq!(offer["link_id"], created["link_id"]);
    let mut requester_socket = link_socket(server, created["ticket"].as_str().unwrap()).await;
    let waiting = next_json(&mut requester_socket).await;
    assert_eq!(waiting["type"], "waiting");
    let mut target_socket = link_socket(server, offer["ticket"].as_str().unwrap()).await;
    let (linked_requester, _) = expect_linked(&mut requester_socket).await;
    let (linked_target, _) = expect_linked(&mut target_socket).await;
    assert_eq!(linked_requester["role"], "requester");
    assert_eq!(linked_target["role"], "target");
    Pair {
        link_id: created["link_id"].as_str().unwrap().to_owned(),
        requester: requester_socket,
        target: target_socket,
    }
}

/// Runs the handshake frames of a device-terminated link: both HELLOs, the
/// target's CTRL, then OPEN/ACCEPT on channel 1.
async fn handshake(pair: &mut Pair) {
    pair.requester
        .send(frame(HELLO, 0, 0, b"{\"msg\":\"client_hello\"}"))
        .await
        .unwrap();
    assert_eq!(next_frame(&mut pair.target).await.kind, HELLO);
    pair.target
        .send(frame(HELLO, 0, 0, b"{\"msg\":\"target_hello\"}"))
        .await
        .unwrap();
    assert_eq!(next_frame(&mut pair.requester).await.kind, HELLO);
    pair.target
        .send(frame(CTRL, 0, 1, b"sealed-grant"))
        .await
        .unwrap();
    assert_eq!(next_frame(&mut pair.requester).await.kind, CTRL);
    pair.requester
        .send(frame(OPEN, 1, 1, b"sealed-open"))
        .await
        .unwrap();
    assert_eq!(next_frame(&mut pair.target).await.kind, OPEN);
    pair.target
        .send(frame(ACCEPT, 1, 2, b"sealed-accept"))
        .await
        .unwrap();
    assert_eq!(next_frame(&mut pair.requester).await.kind, ACCEPT);
}

/// A user with a requester device and an advertising target device.
struct Account {
    requester: Identity,
    target: Identity,
    control: Socket,
}

async fn account(server: &TestServer, label: &str, features: &[&str]) -> Account {
    let requester = seed_user(&server.state, &format!("{label}-requester")).await;
    let target = seed_device(
        &server.state,
        &requester.user_id,
        &format!("{label}-target"),
    )
    .await;
    let control = server.target(&target, features).await;
    Account {
        requester,
        target,
        control,
    }
}

#[tokio::test]
async fn link_pairs_forwards_frames_lists_and_rejects_text_after_linked() {
    let server = TestServer::start(Options::links()).await;
    let mut account = account(&server, "pair", &["egress"]).await;
    let request_id = Uuid::new_v4().to_string();
    let (status, _, created) = server
        .create_link(&account.requester, &account.target, &request_id)
        .await;
    assert_eq!(status, StatusCode::CREATED, "{created}");
    assert_eq!(created["connect_path"], "/remote/v1/link");
    assert_eq!(created["terminator"], "device");
    assert_eq!(created["target"]["device_id"], account.target.device_id);
    assert!(created["target"]["instance_id"].is_string());
    let link_id = created["link_id"].as_str().unwrap().to_owned();
    let offer = next_offer(&mut account.control).await;
    assert_eq!(offer["link_id"], link_id);
    assert_eq!(offer["terminator"], "device");
    assert_eq!(offer["requester"]["device_id"], account.requester.device_id);
    assert_eq!(offer["requester"]["kind"], "device");
    assert_ne!(offer["ticket"], created["ticket"]);

    // Pending in both devices' lists.
    let (_, _, listed) = server
        .request(
            Method::GET,
            "/api/v1/remote/links",
            Some(&account.requester),
            None,
        )
        .await;
    assert_eq!(listed["links"][0]["state"], "pending");
    assert_eq!(listed["links"][0]["role"], "requester");

    let mut requester = link_socket(&server, created["ticket"].as_str().unwrap()).await;
    assert_eq!(next_json(&mut requester).await, json!({"type": "waiting"}));
    let mut target = link_socket(&server, offer["ticket"].as_str().unwrap()).await;
    let (linked, _) = expect_linked(&mut requester).await;
    assert_eq!(
        linked,
        json!({
            "type": "linked",
            "link_id": link_id,
            "role": "requester",
            "terminator": "device",
            "peer": {"device_id": account.target.device_id, "instance_id": created["target"]["instance_id"], "kind": "device"},
            "max_frame_body": 32784,
        })
    );
    let (linked, waited) = expect_linked(&mut target).await;
    assert!(!waited, "the second socket pairs at once");
    assert_eq!(linked["role"], "target");
    assert_eq!(
        linked["peer"],
        json!({"device_id": account.requester.device_id, "instance_id": null, "kind": "device"})
    );

    let mut pair = Pair {
        link_id: link_id.clone(),
        requester,
        target,
    };
    handshake(&mut pair).await;
    for seq in 2..6_u64 {
        let body = vec![seq as u8; 1000];
        pair.requester
            .send(frame(DATA, 1, seq, &body))
            .await
            .unwrap();
        let got = next_frame(&mut pair.target).await;
        assert_eq!(
            (got.kind, got.channel, got.seq, got.body),
            (DATA, 1, seq, body)
        );
    }
    pair.target
        .send(frame(WINDOW, 1, 3, &4000_u32.to_be_bytes()))
        .await
        .unwrap();
    assert_eq!(next_frame(&mut pair.requester).await.kind, WINDOW);

    let (_, _, listed) = server
        .request(
            Method::GET,
            "/api/v1/remote/links",
            Some(&account.target),
            None,
        )
        .await;
    let item = &listed["links"][0];
    assert_eq!(item["link_id"], link_id);
    assert_eq!(item["state"], "open");
    assert_eq!(item["role"], "target");
    assert_eq!(item["peer_device_id"], account.requester.device_id);
    assert_eq!(item["channels_open"], 1);
    assert!(item["bytes_to_target"].as_u64().unwrap() >= 4000);
    assert!(item["bytes_to_requester"].as_u64().unwrap() > 0);
    let stranger = seed_user(&server.state, "stranger").await;
    let (_, _, listed) = server
        .request(Method::GET, "/api/v1/remote/links", Some(&stranger), None)
        .await;
    assert_eq!(listed["links"], json!([]));

    // A text frame after `linked` closes the link with 4400 on both sides.
    pair.requester
        .send(Message::Text("{}".into()))
        .await
        .unwrap();
    expect_close(&mut pair.requester, 4400, Duration::from_secs(3)).await;
    expect_close(&mut pair.target, 4400, Duration::from_secs(3)).await;
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(
        server.audit_actions(&link_id).await,
        vec!["remote_access.link_opened", "remote_access.link_closed"]
    );
    server.stop().await;
}

#[tokio::test]
async fn link_frame_violations_close_both_sockets_with_4400() {
    let server = TestServer::start(Options::links()).await;

    // A seq gap.
    let mut account1 = account(&server, "gap", &[]).await;
    let mut pair = pair(
        &server,
        &account1.requester,
        &account1.target,
        &mut account1.control,
    )
    .await;
    pair.requester.send(frame(HELLO, 0, 0, b"a")).await.unwrap();
    next_frame(&mut pair.target).await;
    pair.requester.send(frame(HELLO, 0, 2, b"b")).await.unwrap();
    expect_close(&mut pair.target, 4400, Duration::from_secs(3)).await;
    expect_close(&mut pair.requester, 4400, Duration::from_secs(3)).await;

    // A duplicate seq is never forwarded.
    let mut pair = pair_again(&server, &mut account1).await;
    pair.target.send(frame(HELLO, 0, 0, b"a")).await.unwrap();
    next_frame(&mut pair.requester).await;
    pair.target.send(frame(HELLO, 0, 0, b"a")).await.unwrap();
    expect_close(&mut pair.requester, 4400, Duration::from_secs(3)).await;
    expect_close(&mut pair.target, 4400, Duration::from_secs(3)).await;

    // OPEN from the target.
    let mut pair = pair_again(&server, &mut account1).await;
    handshake(&mut pair).await;
    pair.target.send(frame(OPEN, 3, 3, b"x")).await.unwrap();
    expect_close(&mut pair.requester, 4400, Duration::from_secs(3)).await;
    expect_close(&mut pair.target, 4400, Duration::from_secs(3)).await;

    // An even channel id.
    let mut account2 = account(&server, "even", &[]).await;
    let mut pair = pair_again(&server, &mut account2).await;
    handshake(&mut pair).await;
    pair.requester.send(frame(OPEN, 4, 2, b"x")).await.unwrap();
    expect_close(&mut pair.target, 4400, Duration::from_secs(3)).await;
    expect_close(&mut pair.requester, 4400, Duration::from_secs(3)).await;

    // The 17th channel.
    let mut pair = pair_again(&server, &mut account2).await;
    handshake(&mut pair).await;
    for index in 1..16_u64 {
        pair.requester
            .send(frame(OPEN, (2 * index + 1) as u32, index + 1, b"x"))
            .await
            .unwrap();
        assert_eq!(next_frame(&mut pair.target).await.kind, OPEN);
    }
    pair.requester
        .send(frame(OPEN, 99, 17, b"x"))
        .await
        .unwrap();
    expect_close(&mut pair.target, 4400, Duration::from_secs(3)).await;
    expect_close(&mut pair.requester, 4400, Duration::from_secs(3)).await;

    // An oversized message (36,864 bytes is the ceiling).
    let mut pair = pair_again(&server, &mut account2).await;
    handshake(&mut pair).await;
    pair.requester
        .send(Message::Binary(vec![1_u8; 40_000].into()))
        .await
        .unwrap();
    expect_close(&mut pair.target, 4400, Duration::from_secs(3)).await;
    expect_close(&mut pair.requester, 4400, Duration::from_secs(3)).await;
    // The largest valid frame passes.
    let mut pair = pair_again(&server, &mut account2).await;
    handshake(&mut pair).await;
    pair.requester
        .send(frame(DATA, 1, 2, &vec![7_u8; 32_784]))
        .await
        .unwrap();
    assert_eq!(next_frame(&mut pair.target).await.body.len(), 32_784);
    server.stop().await;
}

async fn pair_again(server: &TestServer, account: &mut Account) -> Pair {
    pair(
        server,
        &account.requester,
        &account.target,
        &mut account.control,
    )
    .await
}

#[tokio::test]
async fn link_close_copies_the_senders_code_and_delete_closes_with_4410() {
    let server = TestServer::start(Options::links()).await;
    let mut account1 = account(&server, "close", &[]).await;
    for (sender_code, peer_code) in [(4403, 4403), (1000, 1000), (4404, 4410)] {
        let mut pair = pair_again(&server, &mut account1).await;
        handshake(&mut pair).await;
        pair.target
            .send(frame(LINK_CLOSE, 0, 3, b"sealed"))
            .await
            .unwrap();
        let forwarded = next_frame(&mut pair.requester).await;
        assert_eq!(
            (forwarded.kind, forwarded.body.as_slice()),
            (LINK_CLOSE, &b"sealed"[..])
        );
        pair.target
            .send(Message::Close(Some(CloseFrame {
                code: CloseCode::from(sender_code),
                reason: "".into(),
            })))
            .await
            .unwrap();
        expect_close(&mut pair.requester, peer_code, Duration::from_secs(3)).await;
    }
    // A peer that just leaves: 4410.
    let mut pair = pair_again(&server, &mut account1).await;
    handshake(&mut pair).await;
    drop(pair.target);
    expect_close(&mut pair.requester, 4410, Duration::from_secs(3)).await;

    // DELETE by a stranger: 404; by a participant: both sockets 4410.
    let mut account2 = account(&server, "delete", &[]).await;
    let mut pair = pair_again(&server, &mut account2).await;
    let stranger = seed_user(&server.state, "stranger").await;
    let path = format!("/api/v1/remote/links/{}", pair.link_id);
    let (status, _, body) = server
        .request(Method::DELETE, &path, Some(&stranger), None)
        .await;
    assert_eq!(
        (status, body["error"]["code"].as_str()),
        (StatusCode::NOT_FOUND, Some("REMOTE_LINK_NOT_FOUND"))
    );
    let (status, _, _) = server
        .request(Method::DELETE, &path, Some(&account2.requester), None)
        .await;
    assert_eq!(status, StatusCode::NO_CONTENT);
    expect_close(&mut pair.requester, 4410, Duration::from_secs(3)).await;
    expect_close(&mut pair.target, 4410, Duration::from_secs(3)).await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    let (status, _, _) = server
        .request(Method::DELETE, &path, Some(&account2.requester), None)
        .await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    server.stop().await;
}

#[tokio::test]
async fn link_tickets_are_bound_one_use_and_scoped_to_the_account() {
    let server = TestServer::start(Options::links()).await;
    let mut account1 = account(&server, "tickets", &[]).await;
    let other = account(&server, "other", &[]).await;

    // Another account's device, link or desktop ticket: a uniform 404.
    let (status, _, body) = server
        .create_link(
            &account1.requester,
            &other.target,
            &Uuid::new_v4().to_string(),
        )
        .await;
    assert_eq!(
        (status, body["error"]["code"].as_str()),
        (StatusCode::NOT_FOUND, Some("REMOTE_DEVICE_NOT_FOUND"))
    );
    let (status, _, body) = server
        .create_link(
            &account1.requester,
            &account1.requester,
            &Uuid::new_v4().to_string(),
        )
        .await;
    assert_eq!(
        (status, body["error"]["code"].as_str()),
        (StatusCode::CONFLICT, Some("REMOTE_LOOP"))
    );
    let other_pair_link = {
        let (status, _, created) = server
            .create_link(&other.requester, &other.target, &Uuid::new_v4().to_string())
            .await;
        assert_eq!(status, StatusCode::CREATED);
        created["link_id"].as_str().unwrap().to_owned()
    };
    let (status, _, _) = server
        .request(
            Method::DELETE,
            &format!("/api/v1/remote/links/{other_pair_link}"),
            Some(&account1.requester),
            None,
        )
        .await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    let (status, _, body) = server
        .request(
            Method::POST,
            "/api/v1/remote/links",
            Some(&account1.requester),
            Some(
                json!({"target_device_id": "not-a-uuid", "request_id": Uuid::new_v4().to_string()}),
            ),
        )
        .await;
    assert_eq!(
        (status, body["error"]["code"].as_str()),
        (StatusCode::BAD_REQUEST, Some("REMOTE_INVALID_REQUEST"))
    );

    // Unknown, malformed, control and replayed tickets: 4401.
    let mut socket = link_socket(&server, &URL_SAFE_NO_PAD.encode([7_u8; 32])).await;
    expect_close(&mut socket, 4401, Duration::from_secs(3)).await;
    let mut socket = connect(&server.url("/remote/v1/link"), None).await.unwrap();
    send_json(
        &mut socket,
        json!({"type": "link", "v": 1, "ticket": "short"}),
    )
    .await;
    expect_close(&mut socket, 4400, Duration::from_secs(3)).await;
    let (_, _, control_ticket) = server
        .request(
            Method::POST,
            "/api/v1/remote/control-tickets",
            Some(&account1.requester),
            Some(json!({"instance_id": new_instance_id()})),
        )
        .await;
    let mut socket = link_socket(&server, control_ticket["ticket"].as_str().unwrap()).await;
    expect_close(&mut socket, 4401, Duration::from_secs(3)).await;

    // A repeated request_id: same link, fresh ticket; the old ticket fails.
    let request_id = Uuid::new_v4().to_string();
    let (status, _, first) = server
        .create_link(&account1.requester, &account1.target, &request_id)
        .await;
    assert_eq!(status, StatusCode::CREATED);
    let offer = next_offer(&mut account1.control).await;
    let (status, _, second) = server
        .create_link(&account1.requester, &account1.target, &request_id)
        .await;
    assert_eq!(status, StatusCode::CREATED, "{second}");
    assert_eq!(second["link_id"], first["link_id"]);
    assert_ne!(second["ticket"], first["ticket"]);
    let mut stale = link_socket(&server, first["ticket"].as_str().unwrap()).await;
    expect_close(&mut stale, 4401, Duration::from_secs(3)).await;
    let mut requester = link_socket(&server, second["ticket"].as_str().unwrap()).await;
    assert_eq!(next_json(&mut requester).await["type"], "waiting");
    // Once the requester is connected the request id is spent.
    let (status, _, body) = server
        .create_link(&account1.requester, &account1.target, &request_id)
        .await;
    assert_eq!(
        (status, body["error"]["code"].as_str()),
        (StatusCode::CONFLICT, Some("REMOTE_LINK_PENDING_GONE"))
    );
    // The target ticket is bound to the target: replaying the requester's
    // consumed ticket is refused, the target's own ticket pairs.
    let mut replay = link_socket(&server, second["ticket"].as_str().unwrap()).await;
    expect_close(&mut replay, 4401, Duration::from_secs(3)).await;
    let mut target = link_socket(&server, offer["ticket"].as_str().unwrap()).await;
    expect_linked(&mut requester).await;
    expect_linked(&mut target).await;
    let mut again = link_socket(&server, offer["ticket"].as_str().unwrap()).await;
    expect_close(&mut again, 4401, Duration::from_secs(3)).await;
    drop(requester);
    drop(target);

    // Four links per pair; the fifth is 429 REMOTE_LIMIT_REACHED.
    let mut account2 = account(&server, "cap", &[]).await;
    for _ in 0..4 {
        let (status, _, body) = server
            .create_link(
                &account2.requester,
                &account2.target,
                &Uuid::new_v4().to_string(),
            )
            .await;
        assert_eq!(status, StatusCode::CREATED, "{body}");
        next_offer(&mut account2.control).await;
    }
    let (status, _, body) = server
        .create_link(
            &account2.requester,
            &account2.target,
            &Uuid::new_v4().to_string(),
        )
        .await;
    assert_eq!(
        (status, body["error"]["code"].as_str()),
        (StatusCode::TOO_MANY_REQUESTS, Some("REMOTE_LIMIT_REACHED"))
    );

    // Ten per pair per minute: REMOTE_RATE_LIMITED with Retry-After.
    let rate = account(&server, "rate", &[]).await;
    let mut last = None;
    for _ in 0..12 {
        let request_id = Uuid::new_v4().to_string();
        let (status, headers, body) = server
            .create_link(&rate.requester, &rate.target, &request_id)
            .await;
        if status == StatusCode::TOO_MANY_REQUESTS && body["error"]["code"] == "REMOTE_RATE_LIMITED"
        {
            last = Some(headers);
            break;
        }
        // Free the pair slot so only the rate limit can trigger.
        if status == StatusCode::CREATED {
            let path = format!("/api/v1/remote/links/{}", body["link_id"].as_str().unwrap());
            server
                .request(Method::DELETE, &path, Some(&rate.requester), None)
                .await;
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }
    let headers = last.expect("the per-pair rate limit triggers");
    assert!(headers.get("retry-after").is_some());
    server.stop().await;
}

#[tokio::test]
async fn link_pairing_times_out_with_4408() {
    let server = TestServer::start(Options::links()).await;
    let mut account = account(&server, "timeout", &[]).await;
    let (_, _, created) = server
        .create_link(
            &account.requester,
            &account.target,
            &Uuid::new_v4().to_string(),
        )
        .await;
    let link_id = created["link_id"].as_str().unwrap().to_owned();
    next_offer(&mut account.control).await;
    let started = Instant::now();
    let mut requester = link_socket(&server, created["ticket"].as_str().unwrap()).await;
    assert_eq!(next_json(&mut requester).await["type"], "waiting");
    let reason = expect_close(&mut requester, 4408, Duration::from_secs(25)).await;
    assert_eq!(reason, "REMOTE_TARGET_TIMEOUT");
    assert!(started.elapsed() >= Duration::from_secs(15));
    // The target is told the link is gone; the link is no longer listed.
    let closed = next_json(&mut account.control).await;
    assert_eq!(closed["type"], "link.closed", "{closed}");
    assert_eq!(closed["link_id"], link_id);
    let (_, _, listed) = server
        .request(
            Method::GET,
            "/api/v1/remote/links",
            Some(&account.requester),
            None,
        )
        .await;
    assert_eq!(listed["links"], json!([]));
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(
        server.audit_actions(&link_id).await,
        vec!["remote_access.link_declined"]
    );
    server.stop().await;
}

#[tokio::test]
async fn link_revocations_close_links_promptly() {
    let server = TestServer::start(Options::links()).await;

    // Remote Access turned off on the target: 4403 within 1 s.
    let mut off = account(&server, "off", &[]).await;
    let mut pair = pair_again(&server, &mut off).await;
    handshake(&mut pair).await;
    let started = Instant::now();
    let ack = call(
        &mut off.control,
        advertise_frame(&off.target, 2, false, false, &[]),
    )
    .await;
    assert_eq!(ack["type"], "ack", "{ack}");
    expect_close(&mut pair.requester, 4403, Duration::from_secs(1)).await;
    expect_close(&mut pair.target, 4403, Duration::from_secs(1)).await;
    assert!(started.elapsed() < Duration::from_secs(1));

    // The target locks its workspace: 4403 within 1 s.
    let mut locked = account(&server, "locked", &[]).await;
    let mut pair = pair_again(&server, &mut locked).await;
    let started = Instant::now();
    let ack = call(
        &mut locked.control,
        advertise_frame(&locked.target, 2, true, true, &[]),
    )
    .await;
    assert_eq!(ack["type"], "ack", "{ack}");
    expect_close(&mut pair.requester, 4403, Duration::from_secs(1)).await;
    expect_close(&mut pair.target, 4403, Duration::from_secs(1)).await;
    assert!(started.elapsed() < Duration::from_secs(1));
    // A locked target accepts no new links.
    let (status, _, body) = server
        .create_link(
            &locked.requester,
            &locked.target,
            &Uuid::new_v4().to_string(),
        )
        .await;
    assert_eq!(
        (status, body["error"]["code"].as_str()),
        (StatusCode::CONFLICT, Some("REMOTE_ACCESS_OFF"))
    );

    // The requester device is signed out: 4401 within 3 s.
    let mut signed_out = account(&server, "signout", &[]).await;
    let mut pair = pair_again(&server, &mut signed_out).await;
    handshake(&mut pair).await;
    let started = Instant::now();
    let (status, _, body) = server
        .request(
            Method::POST,
            &format!(
                "/api/v1/devices/{}/sign-out",
                signed_out.requester.device_id
            ),
            Some(&signed_out.target),
            None,
        )
        .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    expect_close(&mut pair.requester, 4401, Duration::from_secs(3)).await;
    expect_close(&mut pair.target, 4401, Duration::from_secs(3)).await;
    assert!(started.elapsed() < Duration::from_secs(3));

    // A session revoked behind the server's back: the sweeper, within 3 s.
    let mut swept = account(&server, "swept", &[]).await;
    let mut pair = pair_again(&server, &mut swept).await;
    handshake(&mut pair).await;
    sqlx::query("UPDATE sessions SET revoked_at=? WHERE session_id=?")
        .bind(Utc::now().to_rfc3339())
        .bind(&swept.requester.session_id)
        .execute(&server.state.db)
        .await
        .unwrap();
    expect_close(&mut pair.requester, 4401, Duration::from_secs(3)).await;
    expect_close(&mut pair.target, 4401, Duration::from_secs(3)).await;

    // The requester device is revoked: 4403 for it, 4404 for the target.
    let mut revoked = account(&server, "revoked", &[]).await;
    let mut pair = pair_again(&server, &mut revoked).await;
    let (status, _, body) = server
        .request(
            Method::POST,
            &format!("/api/v1/devices/{}/revoke", revoked.requester.device_id),
            Some(&revoked.target),
            None,
        )
        .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    expect_close(&mut pair.requester, 4403, Duration::from_secs(3)).await;
    expect_close(&mut pair.target, 4404, Duration::from_secs(3)).await;
    server.stop().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn link_preauth_flood_from_one_network_does_not_delay_another() {
    let server = TestServer::start(Options::links()).await;
    let mut account = account(&server, "flood", &[]).await;
    let addr = server.addr;
    let url = server.url("/remote/v1/link");
    let mut attempts = Vec::new();
    for index in 0..600_u32 {
        let url = url.clone();
        attempts.push(tokio::spawn(async move {
            let local = Ipv4Addr::new(127, 0, 1, (index % 250 + 1) as u8);
            let socket = TcpSocket::new_v4().unwrap();
            socket.bind(SocketAddr::from((local, 0))).unwrap();
            let stream = socket.connect(addr).await.unwrap();
            match client_async(
                url.into_client_request().unwrap(),
                MaybeTlsStream::Plain(stream),
            )
            .await
            {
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
        "one network holds at most 8 pre-auth slots, got {}",
        held.len()
    );
    assert!(!held.is_empty());
    assert_eq!(held.len() + refused, 600);

    // While the flood holds its slots, a pairing from another network is prompt.
    let started = Instant::now();
    let mut pair = pair_again(&server, &mut account).await;
    let elapsed = started.elapsed();
    assert!(elapsed < Duration::from_secs(1), "pairing took {elapsed:?}");
    handshake(&mut pair).await;

    // The flood's sockets never sent a first frame: 4408 after 10 s.
    let closes: Vec<_> = held
        .into_iter()
        .map(|mut socket| {
            tokio::spawn(
                async move { expect_close(&mut socket, 4408, Duration::from_secs(13)).await },
            )
        })
        .collect();
    for close in closes {
        close.await.unwrap();
    }
    server.stop().await;
}

#[tokio::test]
async fn link_endpoints_follow_the_feature_switch_and_origin() {
    let server = TestServer::start(Options::default()).await;
    let user = seed_user(&server.state, "off").await;
    let (status, _, body) = server
        .create_link(&user, &user, &Uuid::new_v4().to_string())
        .await;
    assert_eq!(
        (status, body["error"]["code"].as_str()),
        (
            StatusCode::SERVICE_UNAVAILABLE,
            Some("REMOTE_ACCESS_DISABLED")
        )
    );
    let (status, _, _) = server
        .request(Method::GET, "/api/v1/remote/links", Some(&user), None)
        .await;
    assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE);
    let (status, body) = http_status(
        connect(&server.url("/remote/v1/link"), None)
            .await
            .unwrap_err(),
    );
    assert_eq!(
        (status, body["error"]["code"].as_str()),
        (
            StatusCode::SERVICE_UNAVAILABLE,
            Some("REMOTE_ACCESS_DISABLED")
        )
    );
    let (status, _) = http_status(
        connect(&server.url("/remote/v1/desktop"), None)
            .await
            .unwrap_err(),
    );
    assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE);

    server.state.remote_access.set_config(access(true, false));
    let (status, body) = http_status(
        connect(
            &server.url("/remote/v1/link"),
            Some("https://evil.example.test"),
        )
        .await
        .unwrap_err(),
    );
    assert_eq!(
        (status, body["error"]["code"].as_str()),
        (StatusCode::FORBIDDEN, Some("ORIGIN_DENIED"))
    );
    assert!(
        connect(&server.url("/remote/v1/link"), Some(PUBLIC_ORIGIN))
            .await
            .is_ok()
    );
    let (status, _, body) = server
        .request(
            Method::POST,
            "/api/v1/remote/desktop-tickets",
            Some(&user),
            Some(json!({
                "target_device_id": user.device_id,
                "server_grant": URL_SAFE_NO_PAD.encode([1_u8; 32]),
                "protocol": "rdp",
                "request_id": Uuid::new_v4().to_string(),
            })),
        )
        .await;
    assert_eq!(
        (status, body["error"]["code"].as_str()),
        (StatusCode::CONFLICT, Some("REMOTE_FEATURE_UNAVAILABLE"))
    );
    // Not authenticated.
    let (status, _, _) = server
        .request(Method::GET, "/api/v1/remote/links", None, None)
        .await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    server.stop().await;
}

#[tokio::test]
async fn link_capabilities_are_advertised_only_under_their_conditions() {
    // Relay, guacd and the bridge: every capability.
    let guacd = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let guacd_address = guacd.local_addr().unwrap().to_string();
    let server = TestServer::start(Options {
        remote_access: true,
        server_desktop: true,
        relay: true,
        guacd: Some(guacd_address.clone()),
    })
    .await;
    let capabilities = server.capabilities().await;
    for expected in [
        "relay",
        "server_desktop",
        "remote_access",
        "remote_access_server_desktop",
    ] {
        assert!(
            capabilities.iter().any(|value| value == expected),
            "{expected} in {capabilities:?}"
        );
    }
    server.state.remote_access.set_config(access(true, false));
    let capabilities = server.capabilities().await;
    assert!(
        !capabilities
            .iter()
            .any(|value| value == "remote_access_server_desktop")
    );
    assert!(capabilities.iter().any(|value| value == "server_desktop"));
    server.state.remote_access.set_config(access(false, true));
    let capabilities = server.capabilities().await;
    assert!(
        !capabilities
            .iter()
            .any(|value| value == "remote_access" || value == "remote_access_server_desktop")
    );
    server.stop().await;

    // Relay without guacd: no desktop capability of either kind.
    let server = TestServer::start(Options {
        remote_access: true,
        server_desktop: true,
        relay: true,
        guacd: None,
    })
    .await;
    let capabilities = server.capabilities().await;
    assert!(capabilities.iter().any(|value| value == "relay"));
    assert!(
        !capabilities
            .iter()
            .any(|value| value == "server_desktop" || value == "remote_access_server_desktop")
    );
    server.stop().await;

    // guacd without Relay: the bridge, but not the Relay desktop gateway.
    let server = TestServer::start(Options {
        remote_access: true,
        server_desktop: true,
        relay: false,
        guacd: Some(guacd_address),
    })
    .await;
    let capabilities = server.capabilities().await;
    assert!(
        capabilities
            .iter()
            .any(|value| value == "remote_access_server_desktop")
    );
    assert!(
        !capabilities
            .iter()
            .any(|value| value == "server_desktop" || value == "relay")
    );
    server.stop().await;
}

// ---- desktop bridge ----

/// Reads one Guacamole instruction (`len.value,…;`).
async fn read_instruction(stream: &mut TcpStream) -> Vec<String> {
    let mut values = Vec::new();
    loop {
        let mut length = String::new();
        loop {
            let byte = stream.read_u8().await.expect("instruction byte");
            if byte == b'.' {
                break;
            }
            length.push(byte as char);
        }
        let length: usize = length.parse().expect("length");
        let mut value = String::new();
        for _ in 0..length {
            // The handshake values here are ASCII.
            value.push(stream.read_u8().await.unwrap() as char);
        }
        values.push(value);
        match stream.read_u8().await.unwrap() {
            b';' => return values,
            b',' => continue,
            other => panic!("unexpected separator {other}"),
        }
    }
}

fn encode(values: &[&str]) -> String {
    values
        .iter()
        .map(|value| format!("{}.{value}", value.len()))
        .collect::<Vec<_>>()
        .join(",")
        + ";"
}

#[derive(Debug)]
enum GuacdEvent {
    /// The `connect` instruction: the bridge listener address, and how many
    /// bridge listeners existed at that moment.
    Connect {
        host: String,
        port: u16,
        listeners: usize,
    },
    Bridged(Vec<u8>),
    BrowserInput(Vec<u8>),
    Refused,
    UpstreamClosed,
}

/// A fake guacd. With `dial`, it connects to the bridge listener, sends
/// `rdp-from-guacd`, expects `rdp-from-target`, then plays one display
/// instruction to the browser and records the browser's input.
fn fake_guacd(
    listener: TcpListener,
    state: AppState,
    dial: bool,
    accepted: Arc<AtomicUsize>,
) -> mpsc::UnboundedReceiver<GuacdEvent> {
    let (events, received) = mpsc::unbounded_channel();
    tokio::spawn(async move {
        let (mut upstream, _) = listener.accept().await.unwrap();
        accepted.fetch_add(1, Ordering::SeqCst);
        assert_eq!(read_instruction(&mut upstream).await, vec!["select", "rdp"]);
        upstream
            .write_all(
                encode(&[
                    "args",
                    "VERSION_1_5_0",
                    "hostname",
                    "port",
                    "username",
                    "password",
                ])
                .as_bytes(),
            )
            .await
            .unwrap();
        for expected in ["size", "audio", "video", "image"] {
            assert_eq!(read_instruction(&mut upstream).await[0], expected);
        }
        let connect = read_instruction(&mut upstream).await;
        assert_eq!(connect[0], "connect");
        assert_eq!(connect[4], "alice");
        let host = connect[2].clone();
        let port: u16 = connect[3].parse().unwrap();
        let listeners = state.remote_links.stats().bridge_listeners;
        let _ = events.send(GuacdEvent::Connect {
            host: host.clone(),
            port,
            listeners,
        });
        if !dial {
            let mut rest = Vec::new();
            let _ = timeout(Duration::from_secs(15), upstream.read_to_end(&mut rest)).await;
            let _ = events.send(GuacdEvent::UpstreamClosed);
            return;
        }
        let mut bridge = TcpStream::connect((host.parse::<IpAddr>().unwrap(), port))
            .await
            .unwrap();
        bridge.write_all(b"rdp-from-guacd").await.unwrap();
        let mut reply = vec![0_u8; 15];
        bridge.read_exact(&mut reply).await.unwrap();
        let _ = events.send(GuacdEvent::Bridged(reply));
        // The listener is gone after its first accept.
        if TcpStream::connect((host.parse::<IpAddr>().unwrap(), port))
            .await
            .is_err()
        {
            let _ = events.send(GuacdEvent::Refused);
        }
        upstream.write_all(b"4.sync,4.1234;").await.unwrap();
        let mut input = vec![0_u8; 22];
        upstream.read_exact(&mut input).await.unwrap();
        let _ = events.send(GuacdEvent::BrowserInput(input));
        let mut rest = Vec::new();
        let _ = timeout(Duration::from_secs(10), upstream.read_to_end(&mut rest)).await;
        let _ = events.send(GuacdEvent::UpstreamClosed);
        drop(bridge);
    });
    received
}

async fn next_event(events: &mut mpsc::UnboundedReceiver<GuacdEvent>) -> GuacdEvent {
    timeout(Duration::from_secs(10), events.recv())
        .await
        .expect("guacd event deadline")
        .expect("guacd event")
}

struct Bridge {
    server: TestServer,
    browser: Socket,
    target: Socket,
    target_frames: Vec<Frame>,
    link_id: String,
    events: mpsc::UnboundedReceiver<GuacdEvent>,
    accepted: Arc<AtomicUsize>,
}

/// Brings a bridge up to the target's ACCEPT. The fake target verifies
/// `server_open` and the single plaintext OPEN.
async fn bridge_until_accept(dial: bool) -> Bridge {
    let guacd = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let server = TestServer::start(Options {
        remote_access: true,
        server_desktop: true,
        relay: false,
        guacd: Some(guacd.local_addr().unwrap().to_string()),
    })
    .await;
    let accepted = Arc::new(AtomicUsize::new(0));
    let events = fake_guacd(guacd, server.state.clone(), dial, accepted.clone());
    let browser_identity = seed_user(&server.state, "browser").await;
    let target_identity =
        seed_device(&server.state, &browser_identity.user_id, "desktop-target").await;
    let mut control = server
        .target(&target_identity, &["egress", "server_desktop"])
        .await;
    let grant = URL_SAFE_NO_PAD.encode([9_u8; 32]);

    // A foreign desktop ticket request: 404 like any foreign device.
    let stranger = seed_user(&server.state, "stranger").await;
    let (status, _, body) = server
        .request(
            Method::POST,
            "/api/v1/remote/desktop-tickets",
            Some(&stranger),
            Some(json!({
                "target_device_id": target_identity.device_id,
                "server_grant": grant,
                "protocol": "rdp",
                "request_id": Uuid::new_v4().to_string(),
            })),
        )
        .await;
    assert_eq!(
        (status, body["error"]["code"].as_str()),
        (StatusCode::NOT_FOUND, Some("REMOTE_DEVICE_NOT_FOUND"))
    );

    let (status, _, ticket) = server
        .request(
            Method::POST,
            "/api/v1/remote/desktop-tickets",
            Some(&browser_identity),
            Some(json!({
                "target_device_id": target_identity.device_id,
                "target_instance_id": null,
                "server_grant": grant,
                "protocol": "rdp",
                "request_id": Uuid::new_v4().to_string(),
            })),
        )
        .await;
    assert_eq!(status, StatusCode::CREATED, "{ticket}");
    assert_eq!(ticket["connect_path"], "/remote/v1/desktop");
    let mut browser = connect(&server.url("/remote/v1/desktop"), Some(PUBLIC_ORIGIN))
        .await
        .unwrap();
    browser
        .send(Message::Text(ticket["ticket"].as_str().unwrap().into()))
        .await
        .unwrap();
    browser
        .send(Message::Text(
            json!({"protocol": "rdp", "username": "alice", "password": "secret-pass", "width": 1280, "height": 800})
                .to_string()
                .into(),
        ))
        .await
        .unwrap();

    let offer = next_offer(&mut control).await;
    assert_eq!(offer["terminator"], "server");
    assert_eq!(
        offer["requester"],
        json!({"device_id": browser_identity.device_id, "instance_id": null, "kind": "server"})
    );
    let link_id = offer["link_id"].as_str().unwrap().to_owned();
    assert_eq!(server.state.remote_links.stats().bridge_listeners, 0);
    let mut target = link_socket(&server, offer["ticket"].as_str().unwrap()).await;
    let (linked, _) = expect_linked(&mut target).await;
    assert_eq!(linked["terminator"], "server");
    assert_eq!(linked["role"], "target");
    assert_eq!(
        linked["peer"],
        json!({"device_id": browser_identity.device_id, "instance_id": null, "kind": "server"})
    );

    let mut target_frames = Vec::new();
    let server_open = next_frame(&mut target).await;
    assert_eq!(
        (server_open.kind, server_open.channel, server_open.seq),
        (HELLO, 0, 0)
    );
    let open_body = server_open.json();
    assert_eq!(
        open_body,
        json!({
            "msg": "server_open",
            "v": 1,
            "link_id": link_id,
            "token": grant,
            "on_behalf_of": browser_identity.device_id,
            "protocol": "rdp",
        })
    );
    assert_eq!(
        serde_jcs::to_vec(&open_body).unwrap(),
        server_open.body,
        "JCS body"
    );
    target_frames.push(server_open);
    target
        .send(frame(HELLO, 0, 0, br#"{"msg":"server_ok"}"#))
        .await
        .unwrap();
    let open = next_frame(&mut target).await;
    assert_eq!((open.kind, open.channel, open.seq), (OPEN, 1, 1));
    assert_eq!(
        open.json(),
        json!({"kind": "egress.tcp", "window": 1048576})
    );
    target_frames.push(open);
    // No listener and no guacd connection before ACCEPT.
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(server.state.remote_links.stats().bridge_listeners, 0);
    assert_eq!(accepted.load(Ordering::SeqCst), 0);
    target
        .send(frame(
            ACCEPT,
            1,
            1,
            br#"{"window":1048576,"address":"10.0.0.5","family":"ipv4"}"#,
        ))
        .await
        .unwrap();
    Bridge {
        server,
        browser,
        target,
        target_frames,
        link_id,
        events,
        accepted,
    }
}

#[tokio::test]
async fn desktop_bridge_pumps_guacd_through_one_plaintext_egress_channel() {
    let mut bridge = bridge_until_accept(true).await;
    let GuacdEvent::Connect {
        host,
        port,
        listeners,
    } = next_event(&mut bridge.events).await
    else {
        panic!("expected the connect instruction");
    };
    assert_eq!(host, "127.0.0.1", "guacd dials the bridge address");
    assert_ne!(port, 0);
    assert_eq!(listeners, 1, "the one-shot listener exists after ACCEPT");
    assert_eq!(bridge.accepted.load(Ordering::SeqCst), 1);

    // guacd → bridge → DATA on channel 1.
    let mut received = Vec::new();
    while received.len() < 14 {
        let data = next_frame(&mut bridge.target).await;
        assert_eq!((data.kind, data.channel), (DATA, 1));
        received.extend_from_slice(&data.body);
        bridge.target_frames.push(data);
    }
    assert_eq!(received, b"rdp-from-guacd");
    // DATA from the target reaches guacd's bridge connection; its credit
    // comes back as WINDOW.
    bridge
        .target
        .send(frame(DATA, 1, 2, b"rdp-from-target"))
        .await
        .unwrap();
    let window = next_frame(&mut bridge.target).await;
    assert_eq!((window.kind, window.channel), (WINDOW, 1));
    assert_eq!(window.body, 15_u32.to_be_bytes());
    bridge.target_frames.push(window);
    let GuacdEvent::Bridged(reply) = next_event(&mut bridge.events).await else {
        panic!("expected bridged bytes");
    };
    assert_eq!(reply, b"rdp-from-target");
    assert!(
        matches!(next_event(&mut bridge.events).await, GuacdEvent::Refused),
        "listener closed after the first accept"
    );
    assert_eq!(bridge.server.state.remote_links.stats().bridge_listeners, 0);

    // guacd ⇄ browser.
    let display = timeout(Duration::from_secs(5), async {
        loop {
            match bridge.browser.next().await {
                Some(Ok(Message::Binary(bytes))) => return bytes.to_vec(),
                Some(Ok(Message::Ping(_) | Message::Pong(_))) => continue,
                other => panic!("expected guacd output, got {other:?}"),
            }
        }
    })
    .await
    .unwrap();
    assert_eq!(display, b"4.sync,4.1234;");
    bridge
        .browser
        .send(Message::Binary(b"5.mouse,2.10,2.20,1.0;".to_vec().into()))
        .await
        .unwrap();
    let GuacdEvent::BrowserInput(input) = next_event(&mut bridge.events).await else {
        panic!("expected browser input");
    };
    assert_eq!(input, b"5.mouse,2.10,2.20,1.0;");

    let (_, _, listed) = bridge
        .server
        .request(Method::GET, "/api/v1/remote/links", None, None)
        .await;
    assert!(
        listed.is_null() || listed.get("links").is_none(),
        "listing needs authentication"
    );

    // The browser leaves: the target gets LINK_CLOSE and a normal close.
    bridge.browser.close(None).await.unwrap();
    let link_close = next_frame(&mut bridge.target).await;
    assert_eq!((link_close.kind, link_close.channel), (LINK_CLOSE, 0));
    assert_eq!(link_close.json(), json!({"code": "LINK_CLOSED"}));
    bridge.target_frames.push(link_close);
    expect_close(&mut bridge.target, 1000, Duration::from_secs(3)).await;
    assert!(matches!(
        next_event(&mut bridge.events).await,
        GuacdEvent::UpstreamClosed
    ));
    let opens = bridge
        .target_frames
        .iter()
        .filter(|frame| frame.kind == OPEN)
        .count();
    assert_eq!(opens, 1, "exactly one OPEN on a server-terminated link");
    for (index, frame) in bridge.target_frames.iter().enumerate() {
        assert_eq!(frame.seq, index as u64, "server frames are contiguous");
    }
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(
        bridge.server.audit_actions(&bridge.link_id).await,
        vec![
            "remote_access.link_opened",
            "remote_access.server_desktop_opened",
            "remote_access.link_closed"
        ]
    );
    assert_eq!(
        bridge
            .server
            .state
            .remote_links
            .stats()
            .server_desktop_bridges,
        0
    );
    bridge.server.stop().await;
}

#[tokio::test]
async fn desktop_bridge_listener_refuses_a_peer_that_is_not_guacd() {
    let mut bridge = bridge_until_accept(false).await;
    let GuacdEvent::Connect { host, port, .. } = next_event(&mut bridge.events).await else {
        panic!("expected the connect instruction");
    };
    assert_eq!(host, "127.0.0.1");
    // Another local address dials the listener before guacd does.
    let socket = TcpSocket::new_v4().unwrap();
    socket
        .bind(SocketAddr::from((Ipv4Addr::new(127, 0, 0, 2), 0)))
        .unwrap();
    let mut intruder = socket
        .connect(SocketAddr::from((Ipv4Addr::LOCALHOST, port)))
        .await
        .unwrap();
    expect_close(&mut bridge.browser, 4502, Duration::from_secs(3)).await;
    let link_close = next_frame(&mut bridge.target).await;
    assert_eq!(link_close.kind, LINK_CLOSE);
    expect_close(&mut bridge.target, 1000, Duration::from_secs(3)).await;
    // The intruder got nothing, and the listener is gone.
    let mut buffer = [0_u8; 16];
    assert_eq!(
        timeout(Duration::from_secs(2), intruder.read(&mut buffer))
            .await
            .unwrap()
            .unwrap_or(0),
        0
    );
    assert!(
        TcpStream::connect((Ipv4Addr::LOCALHOST, port))
            .await
            .is_err()
    );
    assert_eq!(bridge.server.state.remote_links.stats().bridge_listeners, 0);
    assert!(matches!(
        next_event(&mut bridge.events).await,
        GuacdEvent::UpstreamClosed
    ));
    bridge.server.stop().await;
}

/// The local address used to reach other hosts, if it is not loopback.
fn routable_local_ip() -> Option<IpAddr> {
    let socket = UdpSocket::bind("0.0.0.0:0").ok()?;
    socket.connect("192.0.2.1:9").ok()?;
    let ip = socket.local_addr().ok()?.ip();
    (!ip.is_loopback() && !ip.is_unspecified()).then_some(ip)
}

#[tokio::test]
async fn desktop_bridge_floor_refuses_relay_and_gateway_tickets_to_the_bridge_address() {
    let Some(ip) = routable_local_ip() else {
        eprintln!("skipped: no routable local address for a non-loopback guacd");
        return;
    };
    let guacd = TcpListener::bind((ip, 0)).await.unwrap();
    let guacd_address = guacd.local_addr().unwrap().to_string();
    let accepted = Arc::new(AtomicUsize::new(0));
    {
        let accepted = accepted.clone();
        tokio::spawn(async move {
            while let Ok((stream, _)) = guacd.accept().await {
                accepted.fetch_add(1, Ordering::SeqCst);
                drop(stream);
            }
        });
    }
    let server = TestServer::start(Options {
        remote_access: true,
        server_desktop: true,
        relay: true,
        guacd: Some(guacd_address),
    })
    .await;
    let user = seed_user(&server.state, "floor").await;
    let relay_ticket = |port: u16| json!({"device_id": user.device_id, "target_host": ip.to_string(), "target_port": port});
    for port in [22_u16, 3389, 40000] {
        let (status, _, body) = server
            .request(
                Method::POST,
                "/api/v1/relay/tickets",
                Some(&user),
                Some(relay_ticket(port)),
            )
            .await;
        assert_eq!(
            (status, body["error"]["code"].as_str()),
            (StatusCode::FORBIDDEN, Some("TARGET_DENIED")),
            "port {port}"
        );
    }
    // Without the bridge the server's own address is an ordinary target.
    server.state.remote_access.set_config(access(true, false));
    let (status, _, issued) = server
        .request(
            Method::POST,
            "/api/v1/relay/tickets",
            Some(&user),
            Some(relay_ticket(3389)),
        )
        .await;
    assert_eq!(status, StatusCode::OK, "{issued}");
    // A ticket issued before the bridge was switched on is refused when used.
    server.state.remote_access.set_config(access(true, true));
    let mut gateway = connect(&server.url("/desktop/v1/connect"), Some(PUBLIC_ORIGIN))
        .await
        .unwrap();
    gateway
        .send(Message::Text(issued["ticket"].as_str().unwrap().into()))
        .await
        .unwrap();
    let ended = timeout(Duration::from_secs(5), async {
        loop {
            match gateway.next().await {
                Some(Ok(Message::Close(_))) | None | Some(Err(_)) => return,
                Some(Ok(_)) => continue,
            }
        }
    })
    .await;
    assert!(ended.is_ok(), "the desktop gateway refused the ticket");
    assert_eq!(
        accepted.load(Ordering::SeqCst),
        0,
        "guacd was never asked to dial the bridge"
    );
    server.stop().await;
}
