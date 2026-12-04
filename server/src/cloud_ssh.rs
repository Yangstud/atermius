//! Account-owned SSH PTYs. Browser/device sockets are attachments only: EOF,
//! logout and application teardown never send EOF to the remote shell.
use crate::{ApiError, AppState, auth::AuthUser};
use axum::{
    Json,
    extract::{
        Path, State, WebSocketUpgrade,
        ws::{Message, WebSocket},
    },
    http::{HeaderMap, StatusCode, header::ORIGIN},
    response::IntoResponse,
};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use rand::RngCore;
use russh::{
    ChannelMsg, client,
    keys::{PrivateKeyWithHashAlg, PublicKeyOrCertificate},
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    net::SocketAddr,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::{
    sync::{Semaphore, broadcast, mpsc, watch},
    time::{Instant, timeout},
};
use zeroize::Zeroize;

const MAX_SESSIONS: usize = 128;
const MAX_PER_USER: usize = 32;
const MAX_INPUT: usize = 16 * 1024;
const IO_TIMEOUT: Duration = Duration::from_secs(10);
const SESSION_ENDED_FRAME: &str = "{\"type\":\"ended\"}";

#[derive(Clone)]
pub(crate) struct CloudSshState {
    rooms: Arc<Mutex<HashMap<String, Arc<Room>>>>,
    tickets: Arc<Mutex<HashMap<String, Ticket>>>,
    slots: Arc<Semaphore>,
    sockets: Arc<Semaphore>,
}
impl Default for CloudSshState {
    fn default() -> Self {
        Self {
            rooms: Default::default(),
            tickets: Default::default(),
            slots: Arc::new(Semaphore::new(MAX_SESSIONS)),
            sockets: Arc::new(Semaphore::new(256)),
        }
    }
}
struct Room {
    id: String,
    user_id: String,
    vault_id: String,
    host_id: String,
    host_name: String,
    window_name: String,
    created_at: String,
    screen: Mutex<Screen>,
    events: broadcast::Sender<Arc<str>>,
    commands: mpsc::Sender<Command>,
    stop: watch::Sender<bool>,
    attachments: Arc<Semaphore>,
    peers: Mutex<Vec<String>>,
}
struct Screen {
    parser: vt100::Parser,
    pending: PendingSequence,
    running: bool,
    sequence: u64,
}
// A snapshot must also reproduce an incomplete UTF-8 character or escape
// sequence at an SSH packet boundary before live output resumes.
#[derive(Default)]
struct PendingSequence {
    bytes: Vec<u8>,
    state: u8,
    utf8_left: u8,
}
impl PendingSequence {
    fn process(&mut self, bytes: &[u8]) {
        for &byte in bytes {
            self.byte(byte);
        }
    }
    fn clear(&mut self) {
        self.bytes.clear();
        self.state = 0;
        self.utf8_left = 0;
    }
    fn byte(&mut self, byte: u8) {
        if self.state == 0 {
            match byte {
                0x1b => {
                    self.state = 1;
                    self.bytes.push(byte);
                }
                0xc2..=0xdf => {
                    self.state = 6;
                    self.utf8_left = 1;
                    self.bytes.push(byte);
                }
                0xe0..=0xef => {
                    self.state = 6;
                    self.utf8_left = 2;
                    self.bytes.push(byte);
                }
                0xf0..=0xf4 => {
                    self.state = 6;
                    self.utf8_left = 3;
                    self.bytes.push(byte);
                }
                _ => {}
            }
            return;
        }
        // Remote-controlled OSC/DCS strings cannot grow retained memory
        // without bound. Oversized control strings are not restored.
        if self.bytes.len() < 16 * 1024 {
            self.bytes.push(byte);
        }
        match self.state {
            1 => match byte {
                b'[' => self.state = 2,
                b']' | b'P' | b'X' | b'^' | b'_' => self.state = 3,
                0x20..=0x2f => self.state = 5,
                0x1b => {
                    self.bytes.clear();
                    self.bytes.push(byte);
                }
                _ => self.clear(),
            },
            2 | 5 => {
                if byte == 0x1b {
                    self.clear();
                    self.byte(byte);
                } else if (0x40..=0x7e).contains(&byte)
                    || (self.state == 5 && (0x30..=0x7e).contains(&byte))
                {
                    self.clear();
                }
            }
            3 => {
                if byte == 7 {
                    self.clear();
                } else if byte == 0x1b {
                    self.state = 4;
                }
            }
            4 => {
                if byte == b'\\' {
                    self.clear();
                } else {
                    self.state = 3;
                }
            }
            6 => {
                if byte & 0xc0 == 0x80 {
                    self.utf8_left -= 1;
                    if self.utf8_left == 0 {
                        self.clear();
                    }
                } else {
                    self.clear();
                    self.byte(byte);
                }
            }
            _ => self.clear(),
        }
    }
}
impl Screen {
    fn snapshot_bytes(&self) -> Vec<u8> {
        let mut bytes = Vec::new();
        if self.parser.screen().alternate_screen() {
            // Restore the normal buffer first so leaving vim/top after a
            // rejoin reveals the original shell, rather than the app screen.
            let (rows, columns) = self.parser.screen().size();
            let mut normal = vt100::Parser::new(rows, columns, 0);
            *normal.screen_mut() = self.parser.screen().clone();
            normal.process(b"\x1b[?1049l");
            bytes.extend(normal.screen().state_formatted());
            bytes.extend(b"\x1b[?1049h");
        }
        bytes.extend(self.parser.screen().state_formatted());
        if self.pending.bytes.len() < 16 * 1024 {
            bytes.extend(&self.pending.bytes);
        }
        bytes
    }
}
struct Ticket {
    user: AuthUser,
    room: Arc<Room>,
    expires: Instant,
}
enum Command {
    Input(Vec<u8>),
    Resize(u16, u16),
}

pub(crate) fn available(state: &AppState) -> bool {
    !state.pg_sync_only
        && state.cloud.config.cloud_ssh_enabled
        && state.cloud.config.config_errors.is_empty()
        && state.config.public_origin.is_some()
}
fn enabled(state: &AppState) -> Result<(), ApiError> {
    if available(state) {
        Ok(())
    } else {
        Err(ApiError::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "CLOUD_SSH_DISABLED",
            "cloud SSH is not enabled",
        ))
    }
}
fn busy() -> ApiError {
    ApiError::new(
        StatusCode::TOO_MANY_REQUESTS,
        "CLOUD_SSH_BUSY",
        "cloud SSH capacity is full",
    )
}
fn ssh_error() -> ApiError {
    ApiError::new(
        StatusCode::BAD_GATEWAY,
        "CLOUD_SSH_FAILED",
        "cloud SSH connection or authentication failed",
    )
}
async fn authorize(
    state: &AppState,
    headers: &HeaderMap,
    vault: &str,
) -> Result<AuthUser, ApiError> {
    enabled(state)?;
    let user = crate::current_user(state, headers).await?;
    crate::require_vault(state, &user.user_id, vault, true).await?;
    Ok(user)
}
async fn revalidate(state: &AppState, user: &AuthUser, vault: &str) -> Result<(), ApiError> {
    let mut tx = state.db.begin().await.map_err(ApiError::internal)?;
    crate::require_active_collaboration_session_tx(
        &mut tx,
        &user.session_id,
        &user.user_id,
        &user.device_id,
    )
    .await?;
    crate::require_vault_write_tx(&mut tx, &user.user_id, vault).await?;
    tx.commit().await.map_err(ApiError::internal)?;
    Ok(())
}
fn owned_room(
    state: &AppState,
    user: &AuthUser,
    vault: &str,
    id: &str,
) -> Result<Arc<Room>, ApiError> {
    state
        .cloud_ssh
        .rooms
        .lock()
        .map_err(ApiError::internal)?
        .get(id)
        .filter(|r| r.user_id == user.user_id && r.vault_id == vault && !*r.stop.borrow())
        .cloned()
        .ok_or_else(ApiError::not_found)
}
impl Room {
    fn description(&self) -> Value {
        let screen = self.screen.lock().unwrap();
        let (rows, columns) = screen.parser.screen().size();
        json!({"session_id": self.id, "host_id": self.host_id, "host_name": self.host_name,
            "window_name": self.window_name, "created_at": self.created_at,
            "columns": columns, "rows": rows, "state": if screen.running {"running"} else {"connecting"},
            "attached_devices": 8 - self.attachments.available_permits()})
    }
    fn snapshot(&self) -> (Value, broadcast::Receiver<Arc<str>>) {
        // Subscribe under the same lock used to publish output, so a snapshot
        // and the following sequence have neither a gap nor duplicated bytes.
        let screen = self.screen.lock().unwrap();
        let receiver = self.events.subscribe();
        let (rows, columns) = screen.parser.screen().size();
        (
            json!({"type":"snapshot", "sequence":screen.sequence, "columns":columns, "rows":rows,
            "data": STANDARD.encode(screen.snapshot_bytes())}),
            receiver,
        )
    }
    fn publish(&self, data: &[u8]) {
        let mut screen = self.screen.lock().unwrap();
        screen.pending.process(data);
        screen.parser.process(data);
        screen.sequence += 1;
        let _ = self.events.send(
            json!({"type":"output", "sequence":screen.sequence, "data":STANDARD.encode(data)})
                .to_string()
                .into(),
        );
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ProbeRequest {
    target_host: String,
    target_port: u16,
}
struct HostKeyHandler {
    expected: Option<String>,
    observed: Arc<Mutex<Option<(String, String)>>>,
}
impl client::Handler for HostKeyHandler {
    type Error = russh::Error;
    async fn check_server_key(
        &mut self,
        key: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        let public = key.public_key();
        let fingerprint = public.fingerprint(russh::keys::HashAlg::Sha256).to_string();
        *self.observed.lock().unwrap() =
            Some((public.algorithm().to_string(), fingerprint.clone()));
        Ok(self.expected.as_deref() == Some(&fingerprint))
    }
}
fn ssh_config() -> Arc<client::Config> {
    Arc::new(client::Config {
        inactivity_timeout: None,
        keepalive_interval: Some(Duration::from_secs(30)),
        keepalive_max: 3,
        ..Default::default()
    })
}
pub(crate) async fn probe(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(vault): Path<String>,
    Json(req): Json<ProbeRequest>,
) -> Result<Json<Value>, ApiError> {
    authorize(&state, &headers, &vault).await?;
    let _permit = state
        .cloud_ssh
        .slots
        .clone()
        .try_acquire_owned()
        .map_err(|_| busy())?;
    let ip = crate::relay::resolve_cloud_ssh_target(&req.target_host, req.target_port).await?;
    let observed = Arc::new(Mutex::new(None));
    // Refuse the handshake before user authentication. No credentials are sent.
    let _ = timeout(
        IO_TIMEOUT,
        client::connect(
            ssh_config(),
            SocketAddr::new(ip, req.target_port),
            HostKeyHandler {
                expected: None,
                observed: observed.clone(),
            },
        ),
    )
    .await;
    let (algorithm, fingerprint) = observed.lock().unwrap().clone().ok_or_else(ssh_error)?;
    Ok(Json(
        json!({"algorithm":algorithm, "fingerprint":fingerprint}),
    ))
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct StartRequest {
    session_id: String,
    host_id: String,
    host_name: String,
    window_name: String,
    target_host: String,
    target_port: u16,
    username: String,
    fingerprint: String,
    #[serde(default)]
    password: Option<String>,
    #[serde(default)]
    private_key: Option<String>,
    #[serde(default)]
    passphrase: Option<String>,
    columns: u16,
    rows: u16,
}
impl Drop for StartRequest {
    fn drop(&mut self) {
        self.password.zeroize();
        self.private_key.zeroize();
        self.passphrase.zeroize();
    }
}
fn valid_size(columns: u16, rows: u16) -> bool {
    (1..=300).contains(&columns) && (1..=200).contains(&rows)
}
pub(crate) async fn start(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(vault): Path<String>,
    Json(req): Json<StartRequest>,
) -> Result<Json<Value>, ApiError> {
    let user = authorize(&state, &headers, &vault).await?;
    if !crate::is_canonical_uuid(&req.session_id)
        || !crate::is_canonical_uuid(&req.host_id)
        || req.host_name.len() > 256
        || req.window_name.len() > 128
        || req.username.is_empty()
        || req.username.len() > 256
        || !valid_size(req.columns, req.rows)
        || req.fingerprint.len() != 50
        || req
            .private_key
            .as_ref()
            .is_some_and(|k| k.len() > 128 * 1024)
        || req.password.as_ref().is_some_and(|p| p.len() > 16 * 1024)
    {
        return Err(ApiError::bad_request(
            "CLOUD_SSH_INVALID",
            "invalid cloud SSH request",
        ));
    }
    let permit = state
        .cloud_ssh
        .slots
        .clone()
        .try_acquire_owned()
        .map_err(|_| busy())?;
    let ip = crate::relay::resolve_cloud_ssh_target(&req.target_host, req.target_port).await?;
    let (commands, command_rx) = mpsc::channel(64);
    let (stop, stop_rx) = watch::channel(false);
    let room = Arc::new(Room {
        id: req.session_id.clone(),
        user_id: user.user_id.clone(),
        vault_id: vault.clone(),
        host_id: req.host_id.clone(),
        host_name: req.host_name.clone(),
        window_name: req.window_name.clone(),
        created_at: crate::now_rfc3339(),
        screen: Mutex::new(Screen {
            parser: vt100::Parser::new(req.rows, req.columns, 1000),
            pending: PendingSequence::default(),
            running: false,
            sequence: 0,
        }),
        events: broadcast::channel(256).0,
        commands,
        stop,
        attachments: Arc::new(Semaphore::new(8)),
        peers: Mutex::new(Vec::new()),
    });
    // Recheck the initiating login and host under the Vault writer fence.
    let mut tx = state.db.begin().await.map_err(ApiError::internal)?;
    crate::require_authenticated_vault_write_tx(&mut tx, &user, &vault).await?;
    let exists: bool = sqlx::query_scalar(
        "SELECT EXISTS(SELECT 1 FROM record_heads WHERE vault_id=? AND record_id=? AND deleted=0)",
    )
    .bind(&vault)
    .bind(&req.host_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(ApiError::internal)?;
    if !exists {
        return Err(ApiError::not_found());
    }
    tx.commit().await.map_err(ApiError::internal)?;
    {
        let mut rooms = state.cloud_ssh.rooms.lock().map_err(ApiError::internal)?;
        if rooms.contains_key(&req.session_id) {
            return Err(ApiError::conflict(
                "CLOUD_SSH_EXISTS",
                "cloud SSH window already exists",
            ));
        }
        if rooms.values().filter(|r| r.user_id == user.user_id).count() >= MAX_PER_USER {
            return Err(busy());
        }
        rooms.insert(room.id.clone(), room.clone());
    }
    // The actor owns startup as well as the PTY, even if the HTTP request is
    // cancelled after creating it. Its permit/registry entry always get freed.
    let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
    let room_task = room.clone();
    tokio::spawn(async move {
        let _permit = permit;
        let opened = timeout(Duration::from_secs(25), open_ssh(&req, ip)).await;
        drop(req);
        match opened {
            Ok(Ok((ssh, channel))) => {
                room_task.screen.lock().unwrap().running = true;
                let _ = ready_tx.send(Ok(()));
                run_ssh(&state, &room_task, ssh, channel, command_rx, stop_rx).await;
            }
            _ => {
                let _ = ready_tx.send(Err(ssh_error()));
            }
        }
        room_task.screen.lock().unwrap().running = false;
        let _ = room_task.events.send(Arc::from(SESSION_ENDED_FRAME));
        let mut rooms = state.cloud_ssh.rooms.lock().unwrap();
        if rooms
            .get(&room_task.id)
            .is_some_and(|r| Arc::ptr_eq(r, &room_task))
        {
            rooms.remove(&room_task.id);
        }
        drop(rooms);
        state
            .cloud_ssh
            .tickets
            .lock()
            .unwrap()
            .retain(|_, t| t.room.id != room_task.id);
    });
    ready_rx.await.map_err(|_| ssh_error())??;
    Ok(Json(room.description()))
}
async fn open_ssh(
    req: &StartRequest,
    ip: std::net::IpAddr,
) -> Result<(client::Handle<HostKeyHandler>, russh::Channel<client::Msg>), ApiError> {
    let mut ssh = client::connect(
        ssh_config(),
        SocketAddr::new(ip, req.target_port),
        HostKeyHandler {
            expected: Some(req.fingerprint.clone()),
            observed: Default::default(),
        },
    )
    .await
    .map_err(|_| ssh_error())?;
    let authenticated = if let Some(key) = &req.private_key {
        let key = russh::keys::decode_secret_key(key, req.passphrase.as_deref())
            .map_err(|_| ssh_error())?;
        let hash = ssh
            .best_supported_rsa_hash()
            .await
            .map_err(|_| ssh_error())?
            .flatten();
        ssh.authenticate_publickey(
            &req.username,
            PrivateKeyWithHashAlg::new(Arc::new(key), hash),
        )
        .await
    } else if let Some(password) = &req.password {
        ssh.authenticate_password(&req.username, password).await
    } else {
        return Err(ssh_error());
    }
    .map_err(|_| ssh_error())?;
    if !authenticated.success() {
        return Err(ssh_error());
    }
    let mut channel = ssh.channel_open_session().await.map_err(|_| ssh_error())?;
    channel
        .request_pty(
            true,
            "xterm-256color",
            req.columns as u32,
            req.rows as u32,
            0,
            0,
            &[],
        )
        .await
        .map_err(|_| ssh_error())?;
    expect_success(&mut channel).await?;
    channel.request_shell(true).await.map_err(|_| ssh_error())?;
    expect_success(&mut channel).await?;
    Ok((ssh, channel))
}
async fn expect_success(channel: &mut russh::Channel<client::Msg>) -> Result<(), ApiError> {
    loop {
        match channel.wait().await {
            Some(ChannelMsg::Success) => return Ok(()),
            // OpenSSH can adjust its channel window before acknowledging a
            // PTY/shell request. These notifications are not request replies.
            Some(ChannelMsg::WindowAdjusted { .. } | ChannelMsg::XonXoff { .. }) => {}
            _ => return Err(ssh_error()),
        }
    }
}
async fn run_ssh(
    state: &AppState,
    room: &Room,
    ssh: client::Handle<HostKeyHandler>,
    channel: russh::Channel<client::Msg>,
    mut commands: mpsc::Receiver<Command>,
    mut stop: watch::Receiver<bool>,
) {
    let (mut read, write) = channel.split();
    let mut check = tokio::time::interval(Duration::from_secs(5));
    loop {
        if *stop.borrow() {
            break;
        }
        tokio::select! {
            _ = stop.changed() => break,
            _ = check.tick() => {
                // The account owns the cloud job, so revoking the device which
                // started it only disconnects that device's attachments.
                if crate::require_vault(state, &room.user_id, &room.vault_id, true).await.is_err() { break; }
            }
            msg = read.wait() => match msg {
                Some(ChannelMsg::Data { data }) | Some(ChannelMsg::ExtendedData { data, .. }) => room.publish(&data),
                None | Some(ChannelMsg::Close) => break,
                _ => {}
            },
            command = commands.recv() => match command {
                Some(Command::Input(bytes)) => {
                    if !matches!(timeout(IO_TIMEOUT, write.data_bytes(bytes)).await, Ok(Ok(()))) { break; }
                }
                Some(Command::Resize(columns, rows)) => {
                    if !matches!(timeout(IO_TIMEOUT, write.window_change(columns as u32, rows as u32, 0, 0)).await, Ok(Ok(()))) { break; }
                    let mut screen = room.screen.lock().unwrap();
                    screen.parser.screen_mut().set_size(rows, columns);
                    screen.sequence += 1;
                    let _ = room.events.send(json!({"type":"resize", "sequence":screen.sequence, "columns":columns, "rows":rows}).to_string().into());
                }
                None => break,
            }
        }
    }
    // Explicit stop (or remote EOF) closes the PTY and all its attachments.
    let _ = timeout(IO_TIMEOUT, write.close()).await;
    let _ = timeout(
        IO_TIMEOUT,
        ssh.disconnect(russh::Disconnect::ByApplication, "", "en"),
    )
    .await;
}
pub(crate) async fn list(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(vault): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let user = authorize(&state, &headers, &vault).await?;
    let mut rooms: Vec<_> = state
        .cloud_ssh
        .rooms
        .lock()
        .map_err(ApiError::internal)?
        .values()
        .filter(|r| r.user_id == user.user_id && r.vault_id == vault && !*r.stop.borrow())
        .map(|r| r.description())
        .collect();
    rooms.sort_by(|a, b| a["created_at"].as_str().cmp(&b["created_at"].as_str()));
    Ok(Json(json!({"sessions": rooms})))
}
pub(crate) async fn stop(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path((vault, id)): Path<(String, String)>,
) -> Result<Json<Value>, ApiError> {
    let user = authorize(&state, &headers, &vault).await?;
    revalidate(&state, &user, &vault).await?;
    let room = owned_room(&state, &user, &vault, &id)?;
    room.stop.send_replace(true);
    state
        .cloud_ssh
        .tickets
        .lock()
        .unwrap()
        .retain(|_, t| t.room.id != id);
    Ok(Json(json!({"ended":true})))
}
pub(crate) async fn ticket(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path((vault, id)): Path<(String, String)>,
) -> Result<Json<Value>, ApiError> {
    let user = authorize(&state, &headers, &vault).await?;
    let room = owned_room(&state, &user, &vault, &id)?;
    let mut bytes = [0u8; 32];
    rand::rngs::OsRng.fill_bytes(&mut bytes);
    let token = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(bytes);
    let mut tickets = state.cloud_ssh.tickets.lock().map_err(ApiError::internal)?;
    tickets.retain(|_, t| t.expires > Instant::now());
    if tickets.len() >= 4096
        || tickets
            .values()
            .filter(|t| t.user.user_id == user.user_id)
            .count()
            >= 16
    {
        return Err(busy());
    }
    tickets.insert(
        crate::sha256_hex(token.as_bytes()),
        Ticket {
            user,
            room,
            expires: Instant::now() + Duration::from_secs(30),
        },
    );
    Ok(Json(json!({"ticket": token})))
}
pub(crate) async fn connect(
    State(state): State<AppState>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Result<impl IntoResponse, ApiError> {
    enabled(&state)?;
    // Native clients may omit Origin; browsers must match the configured
    // public origin exactly, including rejecting duplicate Origin headers.
    let mut origins = headers.get_all(ORIGIN).iter();
    if let Some(origin) = origins.next() {
        if origins.next().is_some() || origin.to_str().ok() != state.config.public_origin.as_deref()
        {
            return Err(ApiError::forbidden(
                "ORIGIN_DENIED",
                "websocket origin is not allowed",
            ));
        }
    }
    let permit = state
        .cloud_ssh
        .sockets
        .clone()
        .try_acquire_owned()
        .map_err(|_| busy())?;
    Ok(ws
        .max_message_size(32 * 1024)
        .max_frame_size(32 * 1024)
        .on_upgrade(move |socket| async move {
            let _permit = permit;
            let _ = serve_socket(socket, state).await;
        }))
}
async fn send(socket: &mut WebSocket, value: impl Into<String>) -> Result<(), ()> {
    timeout(IO_TIMEOUT, socket.send(Message::Text(value.into().into())))
        .await
        .map_err(|_| ())?
        .map_err(|_| ())
}
#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
enum InputFrame {
    Input {
        data: String,
        #[serde(default)]
        automatic: bool,
    },
    Resize {
        columns: u16,
        rows: u16,
    },
}
struct PeerGuard {
    room: Arc<Room>,
    id: String,
}
impl Drop for PeerGuard {
    fn drop(&mut self) {
        self.room.peers.lock().unwrap().retain(|id| id != &self.id);
    }
}

async fn serve_socket(mut socket: WebSocket, state: AppState) -> Result<(), ()> {
    let token = match timeout(Duration::from_secs(5), socket.recv()).await {
        Ok(Some(Ok(Message::Text(token)))) if crate::relay::is_valid_ticket(&token) => token,
        _ => return Err(()),
    };
    let ticket = state
        .cloud_ssh
        .tickets
        .lock()
        .map_err(|_| ())?
        .remove(&crate::sha256_hex(token.as_bytes()))
        .ok_or(())?;
    if ticket.expires <= Instant::now() {
        return Err(());
    }
    let room = &ticket.room;
    revalidate(&state, &ticket.user, &room.vault_id)
        .await
        .map_err(|_| ())?;
    owned_room(&state, &ticket.user, &room.vault_id, &room.id).map_err(|_| ())?;
    let _attachment = room
        .attachments
        .clone()
        .try_acquire_owned()
        .map_err(|_| ())?;
    let peer_id = uuid::Uuid::new_v4().to_string();
    room.peers.lock().unwrap().push(peer_id.clone());
    let _peer = PeerGuard {
        room: room.clone(),
        id: peer_id.clone(),
    };
    let mut stop = room.stop.subscribe();
    let (snapshot, mut events) = room.snapshot();
    send(&mut socket, snapshot.to_string()).await?;
    let mut check = tokio::time::interval(Duration::from_secs(2));
    let mut last_seen = Instant::now();
    loop {
        if *stop.borrow() {
            return send(&mut socket, SESSION_ENDED_FRAME.to_owned()).await;
        }
        tokio::select! {
            _ = stop.changed() => return send(&mut socket, SESSION_ENDED_FRAME.to_owned()).await,
            event = events.recv() => match event {
                Ok(event) => { send(&mut socket, event.to_string()).await?; if &*event == SESSION_ENDED_FRAME { return Ok(()); } },
                // Slow consumers reconnect to an atomic screen snapshot.
                Err(_) => return Err(()),
            },
            _ = check.tick() => {
                if last_seen.elapsed() > Duration::from_secs(15) { return Err(()); }
                revalidate(&state, &ticket.user, &room.vault_id).await.map_err(|_| ())?;
                timeout(IO_TIMEOUT, socket.send(Message::Ping(Vec::new().into()))).await.map_err(|_| ())?.map_err(|_| ())?;
            },
            message = socket.recv() => match message {
                Some(Ok(Message::Text(text))) => {
                    last_seen = Instant::now();
                    revalidate(&state, &ticket.user, &room.vault_id).await.map_err(|_| ())?;
                    let command = match serde_json::from_str::<InputFrame>(&text).map_err(|_| ())? {
                        InputFrame::Input { data, automatic } => {
                            // Only one emulator answers terminal queries. Human
                            // keystrokes still work from every attachment.
                            if automatic && room.peers.lock().unwrap().first() != Some(&peer_id) { continue; }
                            let bytes = STANDARD.decode(data).map_err(|_| ())?;
                            if bytes.is_empty() || bytes.len() > MAX_INPUT { return Err(()); }
                            Command::Input(bytes)
                        },
                        InputFrame::Resize {columns,rows} if valid_size(columns, rows) => Command::Resize(columns,rows),
                        _ => return Err(()),
                    };
                    room.commands.try_send(command).map_err(|_| ())?;
                },
                Some(Ok(Message::Ping(bytes))) => { socket.send(Message::Pong(bytes)).await.map_err(|_| ())?; },
                Some(Ok(Message::Pong(_))) => { last_seen = Instant::now(); },
                _ => return Ok(()),
            }
        }
    }
}

#[cfg(test)]
#[path = "cloud_ssh_tests.rs"]
mod tests;
