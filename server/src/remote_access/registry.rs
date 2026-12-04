//! `RemoteHub`: the in-memory registry of control connections, device
//! adverts and session state, the `device.changed` fan-out, link-offer
//! delivery and the revocation bus (design §4.2–4.3, §7.1–7.4).
//!
//! The registry lock is a plain mutex that is never held across an await.
//! Every outbound control frame goes through the connection's bounded queue
//! with `try_send`; a full queue closes that connection (`4408`).

use std::{
    collections::{HashMap, HashSet, VecDeque},
    sync::{Arc, Mutex, RwLock, Weak},
    time::Duration,
};

use chrono::{DateTime, SecondsFormat, Utc};
use serde_json::{Value, json};
use sqlx::{Row, SqlitePool};
use tokio::sync::{OwnedSemaphorePermit, Semaphore, broadcast, mpsc, watch};
use uuid::Uuid;

use super::{
    advert::{Advert, VerifiedAdvert},
    limits::{
        CONTROL_GLOBAL, CONTROL_PER_DEVICE, CONTROL_PER_USER, CONTROL_PREAUTH_GLOBAL,
        CONTROL_PREAUTH_PER_NETWORK, PreAuthPool, SlidingWindowLimiter,
    },
    state::{SessionEntry, StateError, StateOp},
    sweeper::{SweepOutcome, Sweeper},
    tickets::TicketStore,
};
use crate::{
    ApiError,
    remote_contracts::{
        AcceptingTarget, LinkOffer, Principal, RemoteAccessConfig, RevocationEvent, RouteError,
        SessionWatch, TargetRouter, Terminator,
    },
};

pub(crate) const OUTBOUND_QUEUE_MESSAGES: usize = 64;
pub(crate) const MAX_SUBSCRIBED_PER_USER: usize = 16;
pub(crate) const CHANGE_DEBOUNCE: Duration = Duration::from_millis(250);
const REVOCATION_CAPACITY: usize = 256;
const MAX_TRACKED_OFFERS: usize = 4096;
const SERVER_DESKTOP_FEATURE: &str = "server_desktop";

/// A server-initiated close of a control socket.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct CloseReason {
    pub code: u16,
    pub reason: &'static str,
}

impl CloseReason {
    pub(crate) const PROTOCOL: Self = Self {
        code: 4400,
        reason: "PROTOCOL_ERROR",
    };
    pub(crate) const AUTH: Self = Self {
        code: 4401,
        reason: "AUTH_REQUIRED",
    };
    pub(crate) const FORBIDDEN: Self = Self {
        code: 4403,
        reason: "FORBIDDEN",
    };
    pub(crate) const TIMEOUT: Self = Self {
        code: 4408,
        reason: "TIMEOUT",
    };
    pub(crate) const REPLACED: Self = Self {
        code: 4409,
        reason: "REPLACED",
    };
    pub(crate) const RATE_LIMITED: Self = Self {
        code: 4429,
        reason: "RATE_LIMITED",
    };
    pub(crate) const LIMIT: Self = Self {
        code: 4429,
        reason: "LIMIT",
    };
    pub(crate) const TOO_LARGE: Self = Self {
        code: 1009,
        reason: "MESSAGE_TOO_LARGE",
    };
    pub(crate) const SHUTDOWN: Self = Self {
        code: 1001,
        reason: "SERVER_SHUTDOWN",
    };
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Roles {
    pub target: bool,
    pub requester: bool,
}

/// A control ticket's binding. Holds no secret: the raw ticket is never kept.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ControlTicket {
    pub principal: Principal,
    pub instance_id: String,
}

/// An advert as stored: the verified object, its exact JCS and signature.
#[derive(Clone, Debug)]
pub(crate) struct StoredAdvert {
    pub advert: Advert,
    pub json: String,
    pub signature: String,
}

impl StoredAdvert {
    pub(crate) fn from_row(json: String, signature: String) -> Option<Self> {
        let advert = serde_json::from_str::<Advert>(&json).ok()?;
        Some(Self {
            advert,
            json,
            signature,
        })
    }

    fn allows_routing(&self) -> bool {
        self.advert.remote_access && !self.advert.locked
    }
}

impl From<VerifiedAdvert> for StoredAdvert {
    fn from(verified: VerifiedAdvert) -> Self {
        Self {
            advert: verified.advert,
            json: verified.jcs,
            signature: verified.signature,
        }
    }
}

/// What the database says about a device when it connects or at startup.
#[derive(Clone, Debug, Default)]
pub(crate) struct DeviceInfo {
    pub enrollment_name: String,
    pub activity_name: Option<String>,
    pub activity_platform: Option<String>,
    pub advert: Option<StoredAdvert>,
    pub last_online_at: Option<String>,
}

/// Everything known about an authenticated socket at registration.
pub(crate) struct Admission {
    pub principal: Principal,
    pub instance_id: String,
    pub primary: bool,
    pub roles: Roles,
    pub info: DeviceInfo,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum AdmitError {
    Disabled,
    GlobalLimit,
    UserLimit,
    DeviceLimit,
}

/// A target refused a `link.offer` it actually received.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct LinkDecline {
    pub link_id: Uuid,
    pub user_id: String,
    pub target_device_id: String,
    pub code: &'static str,
}

type DeclineHandler = Arc<dyn Fn(LinkDecline) + Send + Sync>;

/// Control-plane part of `/api/v1/admin/metrics` `remote_access` (the data
/// plane adds its link counts).
#[allow(dead_code)] // read by the admin metrics of the data-plane slice
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct HubStats {
    pub control_connections: usize,
    pub online_devices: usize,
    pub accepting_devices: usize,
}

/// Live state of one device for `GET /api/v1/remote/devices`.
#[derive(Clone, Debug, Default)]
pub(crate) struct LiveDevice {
    pub online: bool,
    pub accepting: bool,
    pub instances: Vec<Value>,
    pub sessions: Vec<Value>,
}

/// Returned by `register`; dropping it unregisters the connection.
pub(crate) struct Registered {
    pub connection_id: Uuid,
    pub outbound: mpsc::Receiver<String>,
    pub close: watch::Receiver<Option<CloseReason>>,
    pub _guard: ConnectionGuard,
}

pub(crate) struct ConnectionGuard {
    hub: Weak<HubInner>,
    connection_id: Uuid,
    _slot: OwnedSemaphorePermit,
}

impl Drop for ConnectionGuard {
    fn drop(&mut self) {
        if let Some(hub) = self.hub.upgrade() {
            hub.unregister(self.connection_id);
        }
    }
}

struct Connection {
    principal: Principal,
    instance_id: String,
    primary: bool,
    roles: Roles,
    connected_at: DateTime<Utc>,
    outbound: mpsc::Sender<String>,
    close: watch::Sender<Option<CloseReason>>,
    /// `seq` of the advert accepted on this connection, if any.
    advert_seq: Option<i64>,
    sessions: Vec<SessionEntry>,
    subscribed: bool,
}

impl Connection {
    fn signal_close(&self, reason: CloseReason) {
        self.close.send_if_modified(|current| {
            if current.is_none() {
                *current = Some(reason);
                true
            } else {
                false
            }
        });
    }

    /// Queues a frame; a full queue closes the connection as a slow consumer.
    fn push(&self, frame: &Value) -> bool {
        match self.outbound.try_send(frame.to_string()) {
            Ok(()) => true,
            Err(mpsc::error::TrySendError::Full(_)) => {
                self.signal_close(CloseReason::TIMEOUT);
                false
            }
            Err(mpsc::error::TrySendError::Closed(_)) => false,
        }
    }
}

struct DeviceRecord {
    user_id: String,
    info: DeviceInfo,
    connections: Vec<Uuid>,
    primary: Option<Uuid>,
}

struct OfferRecord {
    user_id: String,
    requester_device_id: String,
    requester_instance_id: Option<String>,
    target_device_id: String,
    target_instance_id: String,
}

#[derive(Default)]
struct Registry {
    connections: HashMap<Uuid, Connection>,
    instances: HashMap<(String, String), Uuid>,
    devices: HashMap<String, DeviceRecord>,
    user_counts: HashMap<String, usize>,
    pending_changes: HashSet<String>,
    offers: HashMap<Uuid, OfferRecord>,
    offer_order: VecDeque<Uuid>,
}

impl Registry {
    fn accepting(&self, device: &DeviceRecord) -> bool {
        let Some(advert) = device.info.advert.as_ref() else {
            return false;
        };
        advert.allows_routing()
            && device
                .primary
                .and_then(|primary| self.connections.get(&primary))
                .is_some_and(|connection| {
                    connection.roles.target && connection.advert_seq == Some(advert.advert.seq)
                })
    }

    fn live(&self, device: &DeviceRecord) -> LiveDevice {
        let connections: Vec<&Connection> = device
            .connections
            .iter()
            .filter_map(|id| self.connections.get(id))
            .collect();
        let online = !connections.is_empty();
        let session_sync = device
            .info
            .advert
            .as_ref()
            .is_some_and(|advert| advert.advert.session_sync);
        LiveDevice {
            online,
            accepting: self.accepting(device),
            instances: device
                .connections
                .iter()
                .filter_map(|id| self.connections.get(id).map(|connection| (id, connection)))
                .map(|(id, connection)| {
                    json!({
                        "instance_id": connection.instance_id,
                        "primary": device.primary == Some(*id),
                        "connected_at": connection.connected_at.to_rfc3339_opts(SecondsFormat::Secs, true),
                    })
                })
                .collect(),
            sessions: if online && session_sync {
                connections
                    .iter()
                    .flat_map(|connection| connection.sessions.iter().map(|entry| entry.served(&connection.instance_id)))
                    .collect()
            } else {
                Vec::new()
            },
        }
    }

    fn user_connections<'a>(
        &'a self,
        user_id: &'a str,
    ) -> impl Iterator<Item = &'a Connection> + 'a {
        self.connections
            .values()
            .filter(move |connection| connection.principal.user_id == user_id)
    }

    fn remove_offer(&mut self, link_id: &Uuid) -> Option<OfferRecord> {
        let record = self.offers.remove(link_id)?;
        self.offer_order.retain(|id| id != link_id);
        Some(record)
    }

    fn track_offer(&mut self, link_id: Uuid, record: OfferRecord) {
        while self.offers.len() >= MAX_TRACKED_OFFERS {
            let Some(oldest) = self.offer_order.pop_front() else {
                break;
            };
            self.offers.remove(&oldest);
        }
        if self.offers.insert(link_id, record).is_none() {
            self.offer_order.push_back(link_id);
        }
    }
}

/// The served device item (protocol §4.1 / §6.4).
#[allow(clippy::too_many_arguments)]
pub(crate) fn device_item(
    device_id: &str,
    is_self: bool,
    enrollment_name: &str,
    activity_name: Option<&str>,
    activity_platform: Option<&str>,
    advert: Option<&StoredAdvert>,
    last_online_at: Option<&str>,
    live: &LiveDevice,
) -> Value {
    let name = advert
        .map(|advert| advert.advert.device_name.as_str())
        .or(activity_name.filter(|name| !name.is_empty()))
        .unwrap_or(enrollment_name);
    let platform = advert
        .map(|advert| advert.advert.platform.as_str())
        .or(activity_platform)
        .unwrap_or("unknown");
    json!({
        "device_id": device_id,
        "self": is_self,
        "name": name,
        "platform": platform,
        "online": live.online,
        "accepting": live.accepting,
        "last_online_at": last_online_at,
        "instances": live.instances,
        "advert": advert.and_then(|advert| serde_json::from_str::<Value>(&advert.json).ok()),
        "advert_signature": advert.map(|advert| advert.signature.as_str()),
        "sessions": live.sessions,
    })
}

#[derive(Default)]
struct RuntimeBinding {
    db: Option<SqlitePool>,
    public_origin: Option<String>,
    attached: bool,
    fail_closed: bool,
}

pub(crate) struct HubInner {
    me: Weak<HubInner>,
    config: RwLock<RemoteAccessConfig>,
    runtime: RwLock<RuntimeBinding>,
    registry: Mutex<Registry>,
    revocations: broadcast::Sender<RevocationEvent>,
    pub(crate) tickets: TicketStore<ControlTicket>,
    pub(crate) ticket_rate: SlidingWindowLimiter,
    pub(crate) preauth: PreAuthPool,
    control_slots: Arc<Semaphore>,
    pub(crate) sweeper: Sweeper,
    decline_handler: RwLock<Option<DeclineHandler>>,
}

/// The control/state plane hub. Cheap to share; all methods are synchronous
/// except database loading at startup.
pub struct RemoteHub {
    pub(crate) inner: Arc<HubInner>,
}

fn ts(time: DateTime<Utc>) -> String {
    time.to_rfc3339_opts(SecondsFormat::Secs, true)
}

impl RemoteHub {
    pub fn new(config: RemoteAccessConfig) -> Self {
        Self::with_control_capacity(config, CONTROL_GLOBAL)
    }

    pub(crate) fn with_control_capacity(config: RemoteAccessConfig, control_global: usize) -> Self {
        let inner = Arc::new_cyclic(|me| HubInner {
            me: me.clone(),
            config: RwLock::new(config),
            runtime: RwLock::new(RuntimeBinding::default()),
            registry: Mutex::new(Registry::default()),
            revocations: broadcast::channel(REVOCATION_CAPACITY).0,
            tickets: TicketStore::default(),
            ticket_rate: SlidingWindowLimiter::default(),
            preauth: PreAuthPool::new(CONTROL_PREAUTH_GLOBAL, CONTROL_PREAUTH_PER_NETWORK),
            control_slots: Arc::new(Semaphore::new(control_global)),
            sweeper: Sweeper::default(),
            decline_handler: RwLock::new(None),
        });
        Self { inner }
    }

    /// Replaces the configuration at runtime (tests). On the PostgreSQL
    /// runtime the hub stays closed whatever the configuration says.
    pub fn set_config(&self, config: RemoteAccessConfig) {
        if let Ok(mut current) = self.inner.config.write() {
            *current = config;
        }
    }

    /// Binds the hub to the server runtime and loads the stored adverts.
    /// `pg_sync_only` keeps the feature closed (design §15).
    pub(crate) async fn attach(
        &self,
        db: SqlitePool,
        public_origin: Option<String>,
        pg_sync_only: bool,
    ) -> Result<(), ApiError> {
        if !pg_sync_only {
            let devices = load_devices(&db).await?;
            let mut registry = self.inner.lock();
            for (device_id, user_id, info) in devices {
                registry.devices.entry(device_id).or_insert(DeviceRecord {
                    user_id,
                    info,
                    connections: Vec::new(),
                    primary: None,
                });
            }
        }
        if let Ok(mut runtime) = self.inner.runtime.write() {
            *runtime = RuntimeBinding {
                db: (!pg_sync_only).then_some(db),
                public_origin,
                attached: true,
                fail_closed: pg_sync_only,
            };
        }
        Ok(())
    }

    /// Binds a hub without a database (unit tests of the in-memory parts).
    #[cfg(test)]
    pub(crate) fn attach_without_database(
        &self,
        public_origin: Option<String>,
        pg_sync_only: bool,
    ) {
        if let Ok(mut runtime) = self.inner.runtime.write() {
            *runtime = RuntimeBinding {
                db: None,
                public_origin,
                attached: true,
                fail_closed: pg_sync_only,
            };
        }
    }

    /// Lets the data plane learn about `link.decline` from the target, so the
    /// requester's waiting link socket can close with `4403` at once.
    #[allow(dead_code)] // installed by the data-plane slice (`remote_link`)
    pub(crate) fn set_link_decline_handler(
        &self,
        handler: impl Fn(LinkDecline) + Send + Sync + 'static,
    ) {
        if let Ok(mut current) = self.inner.decline_handler.write() {
            *current = Some(Arc::new(handler));
        }
    }

    pub(crate) fn public_origin(&self) -> Option<String> {
        self.inner.public_origin()
    }

    pub(crate) fn register(&self, admission: Admission) -> Result<Registered, AdmitError> {
        self.inner.register(admission)
    }

    pub(crate) fn connection_flags(&self, connection_id: Uuid) -> Option<(Roles, bool)> {
        let registry = self.inner.lock();
        let connection = registry.connections.get(&connection_id)?;
        let device = registry.devices.get(&connection.principal.device_id)?;
        Some((
            connection.roles,
            connection.primary && device.primary == Some(connection_id),
        ))
    }

    /// Records a persisted advert on the connection that sent it.
    pub(crate) fn accept_advert(&self, connection_id: Uuid, advert: StoredAdvert) {
        self.inner.accept_advert(connection_id, advert);
    }

    pub(crate) fn apply_state(&self, connection_id: Uuid, op: StateOp) -> Result<(), &'static str> {
        self.inner.apply_state(connection_id, op)
    }

    pub(crate) fn subscribe(
        &self,
        connection_id: Uuid,
        subscribed: bool,
    ) -> Result<(), &'static str> {
        let mut registry = self.inner.lock();
        let Some(user_id) = registry
            .connections
            .get(&connection_id)
            .map(|connection| connection.principal.user_id.clone())
        else {
            return Err("INTERNAL");
        };
        if subscribed {
            let already = registry.connections[&connection_id].subscribed;
            let count = registry
                .user_connections(&user_id)
                .filter(|connection| connection.subscribed)
                .count();
            if !already && count >= MAX_SUBSCRIBED_PER_USER {
                return Err("LIMIT");
            }
        }
        if let Some(connection) = registry.connections.get_mut(&connection_id) {
            connection.subscribed = subscribed;
        }
        Ok(())
    }

    /// A target refused an offer. Forwarded to the data plane only when the
    /// hub delivered that offer to this very device.
    pub(crate) fn decline(&self, connection_id: Uuid, link_id: Uuid, code: &'static str) {
        let decline = {
            let mut registry = self.inner.lock();
            let Some(device_id) = registry
                .connections
                .get(&connection_id)
                .map(|connection| connection.principal.device_id.clone())
            else {
                return;
            };
            let matches = registry
                .offers
                .get(&link_id)
                .is_some_and(|offer| offer.target_device_id == device_id);
            if !matches {
                return;
            }
            let offer = registry.remove_offer(&link_id).expect("offer exists");
            LinkDecline {
                link_id,
                user_id: offer.user_id,
                target_device_id: offer.target_device_id,
                code,
            }
        };
        let handler = self
            .inner
            .decline_handler
            .read()
            .ok()
            .and_then(|handler| handler.clone());
        if let Some(handler) = handler {
            handler(decline);
        }
    }

    /// Live state of the user's devices, keyed by device id.
    pub(crate) fn live_devices(&self, user_id: &str) -> HashMap<String, LiveDevice> {
        let registry = self.inner.lock();
        registry
            .devices
            .iter()
            .filter(|(_, device)| device.user_id == user_id)
            .map(|(id, device)| (id.clone(), registry.live(device)))
            .collect()
    }

    /// `auth::revoke_device` (after commit): closes the device's sockets with
    /// `4403`, tells the data plane, its targets and subscribers.
    pub fn device_revoked(&self, user_id: &str, device_id: &str) {
        let _ = self.inner.revocations.send(RevocationEvent::DeviceRevoked {
            user_id: user_id.to_owned(),
            device_id: device_id.to_owned(),
        });
        {
            let mut registry = self.inner.lock();
            let owned = registry
                .devices
                .get(device_id)
                .is_none_or(|device| device.user_id == user_id);
            if owned {
                registry.devices.remove(device_id);
                registry.pending_changes.remove(device_id);
            }
            notify_peer_revoked(
                &registry,
                user_id,
                device_id,
                "device_revoked",
                CloseReason::FORBIDDEN,
            );
            let removed = json!({"type": "device.removed", "device_id": device_id});
            for connection in registry.user_connections(user_id) {
                if connection.subscribed && connection.principal.device_id != device_id {
                    connection.push(&removed);
                }
            }
        }
        self.inner.sweeper.kick();
    }

    /// `device_activity::sign_out` (after commit): the device's sessions are
    /// revoked, so its sockets close with `4401` and targets drop its grants.
    pub fn device_signed_out(&self, user_id: &str, device_id: &str) {
        let sessions: Vec<String> = {
            let registry = self.inner.lock();
            notify_peer_revoked(
                &registry,
                user_id,
                device_id,
                "signed_out",
                CloseReason::AUTH,
            );
            registry
                .user_connections(user_id)
                .filter(|connection| connection.principal.device_id == device_id)
                .map(|connection| connection.principal.session_id.clone())
                .collect()
        };
        let changed = self.inner.sweeper.mark_revoked(&sessions);
        for session_id in changed {
            let _ = self
                .inner
                .revocations
                .send(RevocationEvent::SessionInvalid { session_id });
        }
        self.inner.sweeper.kick();
    }

    /// Server shutdown: every control socket gets `bye` and closes with
    /// `1001`; link holders receive `RevocationEvent::Shutdown`.
    #[allow(dead_code)] // the server has no graceful-shutdown hook yet
    pub fn shutdown(&self) {
        let _ = self.inner.revocations.send(RevocationEvent::Shutdown);
        let registry = self.inner.lock();
        let bye = json!({"type": "bye", "code": "SERVER_SHUTDOWN"});
        for connection in registry.connections.values() {
            connection.push(&bye);
            connection.signal_close(CloseReason::SHUTDOWN);
        }
    }

    #[allow(dead_code)] // read by the admin metrics of the data-plane slice
    pub(crate) fn stats(&self) -> HubStats {
        let registry = self.inner.lock();
        HubStats {
            control_connections: registry.connections.len(),
            online_devices: registry
                .devices
                .values()
                .filter(|device| !device.connections.is_empty())
                .count(),
            accepting_devices: registry
                .devices
                .values()
                .filter(|device| registry.accepting(device))
                .count(),
        }
    }

    #[cfg(test)]
    pub(crate) fn is_accepting(&self, device_id: &str) -> bool {
        let registry = self.inner.lock();
        registry
            .devices
            .get(device_id)
            .is_some_and(|device| registry.accepting(device))
    }
}

/// Sends `peer.revoked` to the user's target instances on other devices and
/// closes the affected device's own control sockets.
fn notify_peer_revoked(
    registry: &Registry,
    user_id: &str,
    device_id: &str,
    reason: &str,
    close: CloseReason,
) {
    let frame = json!({"type": "peer.revoked", "device_id": device_id, "reason": reason});
    for connection in registry.user_connections(user_id) {
        if connection.principal.device_id == device_id {
            connection.signal_close(close);
        } else if connection.roles.target {
            connection.push(&frame);
        }
    }
}

async fn load_devices(db: &SqlitePool) -> Result<Vec<(String, String, DeviceInfo)>, ApiError> {
    let rows = sqlx::query(
        "SELECT r.device_id,r.user_id,r.advert_json,r.advert_signature,r.last_online_at,d.name,a.device_name,a.platform \
         FROM remote_access_devices r JOIN devices d ON d.device_id=r.device_id AND d.user_id=r.user_id \
         LEFT JOIN device_activity a ON a.device_id=r.device_id WHERE d.status='active'",
    )
    .fetch_all(db)
    .await
    .map_err(ApiError::internal)?;
    let mut devices = Vec::with_capacity(rows.len());
    for row in rows {
        let device_id: String = row.try_get("device_id").map_err(ApiError::internal)?;
        let user_id: String = row.try_get("user_id").map_err(ApiError::internal)?;
        let info = DeviceInfo {
            enrollment_name: row.try_get("name").map_err(ApiError::internal)?,
            activity_name: row.try_get("device_name").map_err(ApiError::internal)?,
            activity_platform: row.try_get("platform").map_err(ApiError::internal)?,
            advert: StoredAdvert::from_row(
                row.try_get("advert_json").map_err(ApiError::internal)?,
                row.try_get("advert_signature")
                    .map_err(ApiError::internal)?,
            ),
            last_online_at: row.try_get("last_online_at").map_err(ApiError::internal)?,
        };
        devices.push((device_id, user_id, info));
    }
    Ok(devices)
}

impl HubInner {
    fn lock(&self) -> std::sync::MutexGuard<'_, Registry> {
        self.registry
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    pub(crate) fn database(&self) -> Option<SqlitePool> {
        self.runtime
            .read()
            .ok()
            .and_then(|runtime| runtime.db.clone())
    }

    fn public_origin(&self) -> Option<String> {
        self.runtime
            .read()
            .ok()
            .and_then(|runtime| runtime.public_origin.clone())
    }

    fn enabled(&self) -> bool {
        let runtime_open = self.runtime.read().is_ok_and(|runtime| {
            runtime.attached && !runtime.fail_closed && runtime.public_origin.is_some()
        });
        runtime_open && self.config.read().is_ok_and(|config| config.enabled)
    }

    fn register(&self, admission: Admission) -> Result<Registered, AdmitError> {
        if !self.enabled() {
            return Err(AdmitError::Disabled);
        }
        let slot = self
            .control_slots
            .clone()
            .try_acquire_owned()
            .map_err(|_| AdmitError::GlobalLimit)?;
        let Admission {
            principal,
            instance_id,
            primary,
            roles,
            info,
        } = admission;
        let key = (principal.device_id.clone(), instance_id.clone());
        let (outbound_tx, outbound_rx) = mpsc::channel(OUTBOUND_QUEUE_MESSAGES);
        let (close_tx, close_rx) = watch::channel(None);
        let connection_id = Uuid::new_v4();
        let mut registry = self.lock();
        if let Some(previous) = registry.instances.get(&key).copied() {
            if let Some(connection) = registry.connections.get(&previous) {
                connection.signal_close(CloseReason::REPLACED);
            }
            self.remove_connection(&mut registry, previous, false);
        }
        let user_count = registry
            .user_counts
            .get(&principal.user_id)
            .copied()
            .unwrap_or(0);
        if user_count >= CONTROL_PER_USER {
            return Err(AdmitError::UserLimit);
        }
        let device_count = registry
            .devices
            .get(&principal.device_id)
            .map_or(0, |device| device.connections.len());
        if device_count >= CONTROL_PER_DEVICE {
            return Err(AdmitError::DeviceLimit);
        }
        *registry
            .user_counts
            .entry(principal.user_id.clone())
            .or_default() += 1;
        registry.instances.insert(key, connection_id);
        let device = registry
            .devices
            .entry(principal.device_id.clone())
            .or_insert_with(|| DeviceRecord {
                user_id: principal.user_id.clone(),
                info: DeviceInfo::default(),
                connections: Vec::new(),
                primary: None,
            });
        device.user_id = principal.user_id.clone();
        let stored_seq = device.info.advert.as_ref().map(|advert| advert.advert.seq);
        let loaded_seq = info.advert.as_ref().map(|advert| advert.advert.seq);
        let advert = if loaded_seq > stored_seq {
            info.advert
        } else {
            device.info.advert.take()
        };
        device.info = DeviceInfo { advert, ..info };
        device.connections.push(connection_id);
        if primary && roles.target {
            device.primary = Some(connection_id);
        }
        registry.connections.insert(
            connection_id,
            Connection {
                principal: principal.clone(),
                instance_id,
                primary,
                roles,
                connected_at: Utc::now(),
                outbound: outbound_tx,
                close: close_tx,
                advert_seq: None,
                sessions: Vec::new(),
                subscribed: false,
            },
        );
        self.schedule_change(&mut registry, &principal.device_id);
        drop(registry);
        Ok(Registered {
            connection_id,
            outbound: outbound_rx,
            close: close_rx,
            _guard: ConnectionGuard {
                hub: self.me.clone(),
                connection_id,
                _slot: slot,
            },
        })
    }

    fn unregister(&self, connection_id: Uuid) {
        let mut registry = self.lock();
        self.remove_connection(&mut registry, connection_id, true);
    }

    /// Removes a connection and its counts. `persist` records when the device
    /// went offline (not when an instance was replaced by itself).
    fn remove_connection(&self, registry: &mut Registry, connection_id: Uuid, persist: bool) {
        let Some(connection) = registry.connections.remove(&connection_id) else {
            return;
        };
        let key = (
            connection.principal.device_id.clone(),
            connection.instance_id.clone(),
        );
        if registry.instances.get(&key) == Some(&connection_id) {
            registry.instances.remove(&key);
        }
        if let Some(count) = registry.user_counts.get_mut(&connection.principal.user_id) {
            *count = count.saturating_sub(1);
            if *count == 0 {
                registry.user_counts.remove(&connection.principal.user_id);
            }
        }
        let device_id = connection.principal.device_id;
        let Some(device) = registry.devices.get_mut(&device_id) else {
            return;
        };
        device.connections.retain(|id| *id != connection_id);
        if device.primary == Some(connection_id) {
            device.primary = None;
        }
        if device.connections.is_empty() && persist {
            let now = ts(Utc::now());
            device.info.last_online_at = Some(now.clone());
            self.persist_last_online(&device_id, now);
        }
        self.schedule_change(registry, &device_id);
    }

    fn persist_last_online(&self, device_id: &str, at: String) {
        let Some(db) = self.database() else { return };
        let Ok(runtime) = tokio::runtime::Handle::try_current() else {
            return;
        };
        let device_id = device_id.to_owned();
        runtime.spawn(async move {
            if sqlx::query("UPDATE remote_access_devices SET last_online_at=? WHERE device_id=?")
                .bind(at)
                .bind(device_id)
                .execute(&db)
                .await
                .is_err()
            {
                tracing::debug!("could not record when a remote access device went offline");
            }
        });
    }

    fn accept_advert(&self, connection_id: Uuid, stored: StoredAdvert) {
        let mut registry = self.lock();
        let Some(connection) = registry.connections.get(&connection_id) else {
            return;
        };
        let user_id = connection.principal.user_id.clone();
        let device_id = connection.principal.device_id.clone();
        let seq = stored.advert.seq;
        let disables = !stored.allows_routing();
        let session_sync = stored.advert.session_sync;
        let Some(device) = registry.devices.get_mut(&device_id) else {
            return;
        };
        if device
            .info
            .advert
            .as_ref()
            .is_some_and(|current| current.advert.seq >= seq)
        {
            return;
        }
        device.info.advert = Some(stored);
        let others: Vec<Uuid> = device.connections.clone();
        if let Some(connection) = registry.connections.get_mut(&connection_id) {
            connection.advert_seq = Some(seq);
        }
        if !session_sync {
            for id in others {
                if let Some(connection) = registry.connections.get_mut(&id) {
                    connection.sessions.clear();
                }
            }
        }
        if disables {
            let _ = self.revocations.send(RevocationEvent::TargetDisabled {
                user_id,
                device_id: device_id.clone(),
            });
        }
        self.schedule_change(&mut registry, &device_id);
    }

    fn apply_state(&self, connection_id: Uuid, op: StateOp) -> Result<(), &'static str> {
        let mut registry = self.lock();
        let Some(connection) = registry.connections.get(&connection_id) else {
            return Err("INTERNAL");
        };
        if !connection.roles.target {
            return Err("NOT_TARGET");
        }
        let device_id = connection.principal.device_id.clone();
        let Some(device) = registry.devices.get(&device_id) else {
            return Err("INTERNAL");
        };
        let session_sync = device
            .info
            .advert
            .as_ref()
            .is_some_and(|advert| advert.advert.session_sync);
        if !matches!(op, StateOp::Clear) && !session_sync {
            return Err("SESSION_SYNC_OFF");
        }
        let others: usize = device
            .connections
            .iter()
            .filter(|id| **id != connection_id)
            .filter_map(|id| registry.connections.get(id))
            .map(|connection| connection.sessions.len())
            .sum();
        let current = &registry.connections[&connection_id].sessions;
        let next = op.apply(current, others).map_err(StateError::code)?;
        let changed = *current != next;
        if let Some(connection) = registry.connections.get_mut(&connection_id) {
            connection.sessions = next;
        }
        if changed && session_sync {
            self.schedule_change(&mut registry, &device_id);
        }
        Ok(())
    }

    /// Debounced `device.changed`: one flush per device at most every 250 ms
    /// (which also bounds it to 4/s), only for devices with a stored advert.
    fn schedule_change(&self, registry: &mut Registry, device_id: &str) {
        let has_advert = registry
            .devices
            .get(device_id)
            .is_some_and(|device| device.info.advert.is_some());
        if !has_advert || !registry.pending_changes.insert(device_id.to_owned()) {
            return;
        }
        let Ok(runtime) = tokio::runtime::Handle::try_current() else {
            registry.pending_changes.remove(device_id);
            return;
        };
        let hub = self.me.clone();
        let device_id = device_id.to_owned();
        runtime.spawn(async move {
            tokio::time::sleep(CHANGE_DEBOUNCE).await;
            if let Some(hub) = hub.upgrade() {
                hub.flush_change(&device_id);
            }
        });
    }

    fn flush_change(&self, device_id: &str) {
        let mut guard = self.lock();
        let registry = &mut *guard;
        if !registry.pending_changes.remove(device_id) {
            return;
        }
        let Some(device) = registry.devices.get(device_id) else {
            return;
        };
        let live = registry.live(device);
        for connection in registry.user_connections(&device.user_id) {
            if !connection.subscribed {
                continue;
            }
            let item = device_item(
                device_id,
                connection.principal.device_id == device_id,
                &device.info.enrollment_name,
                device.info.activity_name.as_deref(),
                device.info.activity_platform.as_deref(),
                device.info.advert.as_ref(),
                device.info.last_online_at.as_deref(),
                &live,
            );
            connection.push(&json!({"type": "device.changed", "device": item}));
        }
    }

    pub(crate) fn apply_sweep(&self, outcome: SweepOutcome) {
        // Close signals first: a socket woken by its session watch must
        // already see the account-closed 4403 rather than a plain 4401.
        {
            let registry = self.lock();
            let invalid: HashSet<&str> = outcome
                .invalid_sessions
                .iter()
                .map(String::as_str)
                .collect();
            let closed: HashSet<&str> =
                outcome.closed_accounts.iter().map(String::as_str).collect();
            for connection in registry.connections.values() {
                if closed.contains(connection.principal.user_id.as_str()) {
                    connection.signal_close(CloseReason::FORBIDDEN);
                } else if invalid.contains(connection.principal.session_id.as_str()) {
                    connection.signal_close(CloseReason::AUTH);
                }
            }
        }
        let changed = self.sweeper.mark_revoked(&outcome.invalid_sessions);
        for event in super::sweeper::events(&outcome, &changed) {
            let _ = self.revocations.send(event);
        }
    }
}

impl TargetRouter for RemoteHub {
    fn enabled(&self) -> bool {
        self.inner.enabled()
    }

    fn config(&self) -> RemoteAccessConfig {
        self.inner
            .config
            .read()
            .map(|config| config.clone())
            .unwrap_or_default()
    }

    fn resolve_target(
        &self,
        requester: &Principal,
        target_device_id: &str,
        target_instance_id: Option<&str>,
        terminator: Terminator,
    ) -> Result<AcceptingTarget, RouteError> {
        if !self.inner.enabled() {
            return Err(RouteError::Disabled);
        }
        if target_device_id == requester.device_id {
            return Err(RouteError::Loop);
        }
        let registry = self.inner.lock();
        let Some(device) = registry.devices.get(target_device_id) else {
            return Err(RouteError::NotFound);
        };
        if device.user_id != requester.user_id {
            return Err(RouteError::NotFound);
        }
        if device.connections.is_empty() {
            return Err(RouteError::Offline);
        }
        if !registry.accepting(device) {
            return Err(RouteError::RemoteAccessOff);
        }
        let advert = device
            .info
            .advert
            .as_ref()
            .ok_or(RouteError::RemoteAccessOff)?;
        let connection = match target_instance_id {
            None => device.primary.and_then(|id| registry.connections.get(&id)),
            Some(instance_id) => registry
                .instances
                .get(&(target_device_id.to_owned(), instance_id.to_owned()))
                .and_then(|id| registry.connections.get(id)),
        }
        .filter(|connection| connection.roles.target)
        .ok_or(RouteError::InstanceGone)?;
        if terminator == Terminator::Server
            && !advert
                .advert
                .features
                .iter()
                .any(|feature| feature == SERVER_DESKTOP_FEATURE)
        {
            return Err(RouteError::FeatureMissing);
        }
        Ok(AcceptingTarget {
            user_id: device.user_id.clone(),
            device_id: target_device_id.to_owned(),
            instance_id: connection.instance_id.clone(),
            session_id: connection.principal.session_id.clone(),
            advert_seq: advert.advert.seq,
            features: advert.advert.features.clone(),
        })
    }

    fn deliver_offer(&self, offer: LinkOffer) -> Result<(), RouteError> {
        if !self.inner.enabled() {
            return Err(RouteError::Disabled);
        }
        let mut registry = self.inner.lock();
        let key = (
            offer.target.device_id.clone(),
            offer.target.instance_id.clone(),
        );
        let Some(connection_id) = registry.instances.get(&key).copied() else {
            return Err(RouteError::Offline);
        };
        let Some(connection) = registry.connections.get(&connection_id) else {
            return Err(RouteError::Offline);
        };
        if connection.principal.user_id != offer.target.user_id || !connection.roles.target {
            return Err(RouteError::Offline);
        }
        let accepting = registry
            .devices
            .get(&offer.target.device_id)
            .is_some_and(|device| registry.accepting(device));
        if !accepting {
            return Err(RouteError::RemoteAccessOff);
        }
        let expires_at =
            DateTime::<Utc>::from_timestamp(offer.expires_at, 0).unwrap_or_else(Utc::now);
        let frame = json!({
            "type": "link.offer",
            "link_id": offer.link_id,
            "ticket": offer.target_ticket,
            "requester": offer.requester,
            "terminator": offer.terminator,
            "expires_at": ts(expires_at),
        });
        if !connection.push(&frame) {
            return Err(RouteError::Offline);
        }
        registry.track_offer(
            offer.link_id,
            OfferRecord {
                user_id: offer.target.user_id.clone(),
                requester_device_id: offer.requester.device_id.clone(),
                requester_instance_id: offer.requester.instance_id.clone(),
                target_device_id: offer.target.device_id.clone(),
                target_instance_id: offer.target.instance_id.clone(),
            },
        );
        Ok(())
    }

    fn revocations(&self) -> broadcast::Receiver<RevocationEvent> {
        self.inner.revocations.subscribe()
    }

    fn watch_session(&self, session_id: &str) -> SessionWatch {
        let watch = self.inner.sweeper.watch(self.inner.me.clone(), session_id);
        if self.inner.database().is_some() {
            self.inner.sweeper.ensure_started(self.inner.me.clone());
        }
        watch
    }

    fn link_closed(&self, link_id: Uuid, user_id: &str, reason: &str) {
        let mut registry = self.inner.lock();
        let matches = registry
            .offers
            .get(&link_id)
            .is_some_and(|offer| offer.user_id == user_id);
        if !matches {
            return;
        }
        let offer = registry.remove_offer(&link_id).expect("offer exists");
        let code = if !reason.is_empty()
            && reason.len() <= 64
            && reason
                .bytes()
                .all(|byte| byte.is_ascii_uppercase() || byte.is_ascii_digit() || byte == b'_')
        {
            reason
        } else {
            "LINK_CLOSED"
        };
        let frame = json!({"type": "link.closed", "link_id": link_id, "code": code});
        let mut recipients = Vec::new();
        if let Some(id) = registry.instances.get(&(
            offer.target_device_id.clone(),
            offer.target_instance_id.clone(),
        )) {
            recipients.push(*id);
        }
        let requester = offer
            .requester_instance_id
            .as_ref()
            .and_then(|instance| {
                registry
                    .instances
                    .get(&(offer.requester_device_id.clone(), instance.clone()))
                    .copied()
            })
            .or_else(|| {
                registry
                    .devices
                    .get(&offer.requester_device_id)
                    .and_then(|device| device.primary)
            });
        recipients.extend(requester);
        for id in recipients {
            if let Some(connection) = registry.connections.get(&id)
                && connection.principal.user_id == user_id
            {
                connection.push(&frame);
            }
        }
    }
}
