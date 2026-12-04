//! Remote access data plane (design §4.4, §7.5, §7.9b, §8; protocol §§4.3–4.6,
//! 9, 15): link requests and tickets, pairing of the requester and target
//! link sockets, frame validation and forwarding, the Web-only server desktop
//! bridge and its Relay floor.
//!
//! The control plane (`remote_access::RemoteHub`) is reached only through
//! [`TargetRouter`]. Everything here is in memory and single-process, like
//! the hub; the PostgreSQL runtime never enables it (design §15).
//!
//! Ownership of a link: the POST that creates it reserves its capacity and
//! spawns a pending supervisor, which alone removes the link while it is
//! pending (decline, pairing timeout, revocation, `DELETE`, a socket that
//! leaves). Once both sockets are paired, the task that holds them runs the
//! pump and removes the link when it ends.

pub(crate) mod api;
pub(crate) mod bridge_floor;
pub(crate) mod desktop_bridge;
mod frame;
mod limits;
mod pump;
mod socket;
#[cfg(test)]
mod tests;

use std::{
    collections::HashMap,
    net::IpAddr,
    sync::{
        Arc, Mutex, Weak,
        atomic::{AtomicU64, AtomicUsize, Ordering},
    },
};

use axum::extract::ws::WebSocket;
use chrono::{DateTime, SecondsFormat, Utc};
use serde_json::{Value, json};
use tokio::{
    sync::{OwnedSemaphorePermit, Semaphore, broadcast, oneshot, watch},
    time::Instant,
};
use uuid::Uuid;
use zeroize::Zeroizing;

pub(crate) use desktop_bridge::connect_desktop;
pub(crate) use socket::connect;

use crate::{
    AppState, Config,
    audit::AuditSource,
    remote_access::{
        LinkDecline,
        limits::{PreAuthPool, SlidingWindowLimiter},
        tickets::TicketStore,
    },
    remote_contracts::{
        AcceptingTarget, Principal, RevocationEvent, RouteError, SessionWatch, TargetRouter,
        Terminator,
    },
};
use frame::{MAX_BODY, Side};
use limits::{
    LinkTimings, MAX_BRIDGES_GLOBAL, MAX_BRIDGES_PER_USER, MAX_LINKS_GLOBAL, MAX_LINKS_PER_PAIR,
    MAX_PAIRING_WINDOW, MAX_PENDING_PER_USER, PAIRING_TIMEOUT, REQUEST_ID_TTL_SECONDS,
    REQUEST_IDS_PER_USER, TOMBSTONE_TTL,
};
use pump::{CloseCmd, CloseSpec, LinkCounters, decide};

pub(crate) const AUDIT_LINK_OPENED: &str = "remote_access.link_opened";
pub(crate) const AUDIT_LINK_CLOSED: &str = "remote_access.link_closed";
pub(crate) const AUDIT_LINK_DECLINED: &str = "remote_access.link_declined";
pub(crate) const AUDIT_SERVER_DESKTOP_OPENED: &str = "remote_access.server_desktop_opened";

const AUTH: CloseSpec = CloseSpec::new(4401, "AUTH_REQUIRED");
const DUPLICATE: CloseSpec = CloseSpec::new(4409, "DUPLICATE");

pub(crate) fn ts(time: DateTime<Utc>) -> String {
    time.to_rfc3339_opts(SecondsFormat::Secs, true)
}

/// What a ticket was issued for. Holds no secret: the raw ticket is never
/// kept, and the record is bound to the login session it was issued to.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct LinkTicket {
    pub link_id: Uuid,
    pub role: TicketRole,
    pub principal: Principal,
    /// A repeated `request_id` bumps the link's generation; older requester
    /// and desktop tickets then fail.
    pub generation: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum TicketRole {
    Requester,
    Target,
    Desktop,
}

/// The Web-only server-terminated desktop bridge of a link.
pub(crate) struct DesktopSpec {
    pub protocol: String,
    /// The target's one-use server grant token, presented in `server_open`.
    /// Kept only in memory and only until it is sent; never logged.
    pub server_grant: Option<Zeroizing<String>>,
}

enum Phase {
    Pending {
        requester_arrived: bool,
        target_arrived: bool,
        waiting: Option<Waiting>,
    },
    Open {
        linked_at: DateTime<Utc>,
    },
}

struct Waiting {
    side: Side,
    deliver: oneshot::Sender<Arrival>,
}

/// The second socket of a link, handed to the task that holds the first.
pub(crate) struct Arrival {
    pub socket: WebSocket,
    pub session: SessionWatch,
}

struct LinkEntry {
    id: Uuid,
    user_id: String,
    requester: Principal,
    requester_instance_id: Option<String>,
    target: AcceptingTarget,
    terminator: Terminator,
    created_at: DateTime<Utc>,
    created: Instant,
    generation: u64,
    phase: Phase,
    close_tx: Arc<watch::Sender<Option<CloseCmd>>>,
    deadline_tx: watch::Sender<Instant>,
    paired_tx: Option<oneshot::Sender<()>>,
    counters: Arc<LinkCounters>,
    desktop: Option<DesktopSpec>,
    _slot: OwnedSemaphorePermit,
    _bridge_slot: Option<OwnedSemaphorePermit>,
}

impl LinkEntry {
    fn participant(&self, principal: &Principal) -> Option<Side> {
        if self.user_id != principal.user_id {
            return None;
        }
        if self.requester.device_id == principal.device_id {
            Some(Side::Requester)
        } else if self.target.device_id == principal.device_id {
            Some(Side::Target)
        } else {
            None
        }
    }

    fn pending(&self) -> bool {
        matches!(self.phase, Phase::Pending { .. })
    }

    fn info(&self) -> LinkInfo {
        LinkInfo {
            link_id: self.id,
            user_id: self.user_id.clone(),
            requester: self.requester.clone(),
            requester_instance_id: self.requester_instance_id.clone(),
            target: self.target.clone(),
            terminator: self.terminator,
            close_tx: self.close_tx.clone(),
            counters: self.counters.clone(),
        }
    }
}

/// A snapshot of a link for the task that serves it.
#[derive(Clone)]
pub(crate) struct LinkInfo {
    pub link_id: Uuid,
    pub user_id: String,
    pub requester: Principal,
    pub requester_instance_id: Option<String>,
    pub target: AcceptingTarget,
    pub terminator: Terminator,
    pub close_tx: Arc<watch::Sender<Option<CloseCmd>>>,
    pub counters: Arc<LinkCounters>,
}

impl LinkInfo {
    /// The `linked` frame for `side` (protocol §9.1).
    pub(crate) fn linked_frame(&self, side: Side) -> Value {
        let peer = match side {
            Side::Requester => json!({
                "device_id": self.target.device_id,
                "instance_id": self.target.instance_id,
                "kind": "device",
            }),
            Side::Target => json!({
                "device_id": self.requester.device_id,
                "instance_id": self.requester_instance_id,
                "kind": match self.terminator {
                    Terminator::Device => "device",
                    Terminator::Server => "server",
                },
            }),
        };
        json!({
            "type": "linked",
            "link_id": self.link_id,
            "role": side.as_str(),
            "terminator": self.terminator,
            "peer": peer,
            "max_frame_body": MAX_BODY,
        })
    }
}

struct Tombstone {
    requester: CloseSpec,
    target: CloseSpec,
    until: Instant,
}

struct RequestRecord {
    link_id: Uuid,
    terminator: Terminator,
    until: Instant,
}

#[derive(Default)]
struct Links {
    active: HashMap<Uuid, LinkEntry>,
    tombstones: HashMap<Uuid, Tombstone>,
    requests: HashMap<String, HashMap<Uuid, RequestRecord>>,
}

impl Links {
    fn prune(&mut self, now: Instant) {
        self.tombstones.retain(|_, tombstone| tombstone.until > now);
        self.requests.retain(|_, records| {
            records.retain(|_, record| record.until > now);
            !records.is_empty()
        });
    }

    fn user_links(&self, user_id: &str) -> impl Iterator<Item = &LinkEntry> {
        self.active
            .values()
            .filter(move |entry| entry.user_id == user_id)
    }
}

/// `GET /api/v1/admin/metrics` data-plane counters.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct LinkStats {
    pub active_links: usize,
    pub pending_links: usize,
    pub server_desktop_bridges: usize,
    pub link_bytes_total: u64,
    /// Bridge listeners bound right now (each exists for at most 10 s).
    pub bridge_listeners: usize,
}

pub(crate) struct Inner {
    router: Arc<dyn TargetRouter>,
    guacd_address: Option<String>,
    bridge_address: Option<IpAddr>,
    links: Mutex<Links>,
    tickets: TicketStore<LinkTicket>,
    rate: SlidingWindowLimiter,
    preauth: PreAuthPool,
    slots: Arc<Semaphore>,
    bridge_slots: Arc<Semaphore>,
    bytes_total: Arc<AtomicU64>,
    bridge_listeners: Arc<AtomicUsize>,
    timings: LinkTimings,
}

/// The data-plane registry. Cheap to share.
pub struct LinkRegistry {
    inner: Arc<Inner>,
}

impl bridge_floor::BridgeGate for Inner {
    fn bridge_enabled(&self) -> bool {
        self.server_desktop_available()
    }
}

/// Why a link could not be created.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum OpenError {
    Route(RouteError),
    PendingGone,
    InvalidRequest,
}

/// A created (or re-ticketed) link, for the 201 response.
pub(crate) struct Opened {
    pub link_id: Uuid,
    pub ticket: String,
    pub target: AcceptingTarget,
    /// The target ticket and offer to deliver; `None` for a repeat or a
    /// desktop link (whose offer waits for the browser).
    pub offer: Option<String>,
    pub close_rx: watch::Receiver<Option<CloseCmd>>,
    pub deadline_rx: watch::Receiver<Instant>,
    pub paired_rx: Option<oneshot::Receiver<()>>,
    pub repeat: bool,
}

/// What `POST /links` or `/desktop-tickets` asks for.
pub(crate) struct OpenRequest {
    pub principal: Principal,
    pub requester_instance_id: Option<String>,
    pub target: AcceptingTarget,
    pub terminator: Terminator,
    pub request_id: Uuid,
    pub requester_ticket_expires_at: i64,
    pub target_ticket_expires_at: i64,
    pub desktop: Option<DesktopSpec>,
}

impl LinkRegistry {
    pub(crate) fn new(router: Arc<dyn TargetRouter>, config: &Config) -> Self {
        Self::with_guacd(router, config.guacd_address.clone(), LinkTimings::default())
    }

    pub(crate) fn with_guacd(
        router: Arc<dyn TargetRouter>,
        guacd_address: Option<String>,
        timings: LinkTimings,
    ) -> Self {
        let bridge_address = guacd_address
            .as_deref()
            .and_then(bridge_floor::guacd_facing_address);
        let inner = Arc::new(Inner {
            router,
            guacd_address,
            bridge_address,
            links: Mutex::new(Links::default()),
            tickets: TicketStore::default(),
            rate: SlidingWindowLimiter::default(),
            preauth: limits::link_preauth_pool(),
            slots: Arc::new(Semaphore::new(MAX_LINKS_GLOBAL)),
            bridge_slots: Arc::new(Semaphore::new(MAX_BRIDGES_GLOBAL)),
            bytes_total: Arc::new(AtomicU64::new(0)),
            bridge_listeners: Arc::new(AtomicUsize::new(0)),
            timings,
        });
        if let Some(address) = inner.bridge_address {
            let gate: Weak<dyn bridge_floor::BridgeGate> = Arc::downgrade(&inner) as Weak<Inner>;
            bridge_floor::register(address, gate);
        }
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            runtime.spawn(revocation_loop(
                Arc::downgrade(&inner),
                inner.router.revocations(),
            ));
        }
        Self { inner }
    }

    pub(crate) fn inner(&self) -> &Arc<Inner> {
        &self.inner
    }

    /// The hub's `link.decline` handler: closes the requester's link socket
    /// with `4403` and the decline code.
    pub(crate) fn declined(&self, decline: LinkDecline) {
        self.inner.declined(decline);
    }

    pub fn stats(&self) -> LinkStats {
        self.inner.stats()
    }

    /// `remote_access_server_desktop`: remote access is on, the bridge is
    /// switched on, guacd is configured and the floor address is known.
    pub(crate) fn server_desktop_available(&self) -> bool {
        self.inner.server_desktop_available()
    }
}

impl Inner {
    fn lock(&self) -> std::sync::MutexGuard<'_, Links> {
        self.links
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    pub(crate) fn router(&self) -> &dyn TargetRouter {
        self.router.as_ref()
    }

    pub(crate) fn enabled(&self) -> bool {
        self.router.enabled()
    }

    pub(crate) fn timings(&self) -> LinkTimings {
        self.timings
    }

    pub(crate) fn preauth(&self) -> &PreAuthPool {
        &self.preauth
    }

    pub(crate) fn rate(&self) -> &SlidingWindowLimiter {
        &self.rate
    }

    pub(crate) fn bytes_total(&self) -> Arc<AtomicU64> {
        self.bytes_total.clone()
    }

    pub(crate) fn bridge_listeners(&self) -> Arc<AtomicUsize> {
        self.bridge_listeners.clone()
    }

    pub(crate) fn guacd_address(&self) -> Option<&str> {
        self.guacd_address.as_deref()
    }

    pub(crate) fn bridge_address(&self) -> Option<IpAddr> {
        self.bridge_address
    }

    pub(crate) fn server_desktop_available(&self) -> bool {
        self.router.enabled()
            && self.router.config().server_desktop
            && self.guacd_address.is_some()
            && self.bridge_address.is_some()
    }

    pub(crate) fn stats(&self) -> LinkStats {
        let links = self.lock();
        let mut stats = LinkStats {
            link_bytes_total: self.bytes_total.load(Ordering::Relaxed),
            bridge_listeners: self.bridge_listeners.load(Ordering::Relaxed),
            ..LinkStats::default()
        };
        for entry in links.active.values() {
            if entry.pending() {
                stats.pending_links += 1;
            } else {
                stats.active_links += 1;
            }
            if entry.terminator == Terminator::Server {
                stats.server_desktop_bridges += 1;
            }
        }
        stats
    }

    /// The target of a live link.
    pub(crate) fn link_target(&self, link_id: Uuid) -> Option<AcceptingTarget> {
        self.lock()
            .active
            .get(&link_id)
            .map(|entry| entry.target.clone())
    }

    /// Whether the requester (or the browser of a desktop link) arrived.
    fn requester_arrived(&self, link_id: Uuid) -> bool {
        self.lock()
            .active
            .get(&link_id)
            .is_some_and(|entry| match &entry.phase {
                Phase::Pending {
                    requester_arrived, ..
                } => *requester_arrived,
                Phase::Open { .. } => true,
            })
    }

    /// Creates a link, or answers a repeated `request_id` (protocol §4.3):
    /// while the link is pending and its requester has not connected, a fresh
    /// requester ticket replaces the earlier one; otherwise
    /// `REMOTE_LINK_PENDING_GONE`.
    pub(crate) fn open(&self, request: OpenRequest, now: i64) -> Result<Opened, OpenError> {
        let mut links = self.lock();
        let instant = Instant::now();
        links.prune(instant);
        let repeat = links
            .requests
            .get(&request.principal.user_id)
            .and_then(|records| records.get(&request.request_id))
            .map(|record| (record.link_id, record.terminator));
        if let Some((link_id, terminator)) = repeat {
            if terminator != request.terminator {
                return Err(OpenError::InvalidRequest);
            }
            return self.repeat(&mut links, link_id, &request, now, instant);
        }
        let user_id = request.principal.user_id.clone();
        let config = self.router.config();
        let user_links = links.user_links(&user_id).count();
        let pair_links = links
            .user_links(&user_id)
            .filter(|entry| {
                entry.requester.device_id == request.principal.device_id
                    && entry.target.device_id == request.target.device_id
                    && entry.terminator == request.terminator
            })
            .count();
        let pending = links
            .user_links(&user_id)
            .filter(|entry| entry.pending())
            .count();
        if user_links >= config.max_links_per_user
            || pair_links >= MAX_LINKS_PER_PAIR
            || pending >= MAX_PENDING_PER_USER
        {
            return Err(OpenError::Route(RouteError::Limit));
        }
        let bridge_slot = if request.terminator == Terminator::Server {
            let bridges = links
                .user_links(&user_id)
                .filter(|entry| entry.terminator == Terminator::Server)
                .count();
            if bridges >= MAX_BRIDGES_PER_USER {
                return Err(OpenError::Route(RouteError::Busy));
            }
            Some(
                self.bridge_slots
                    .clone()
                    .try_acquire_owned()
                    .map_err(|_| OpenError::Route(RouteError::Busy))?,
            )
        } else {
            None
        };
        let slot = self
            .slots
            .clone()
            .try_acquire_owned()
            .map_err(|_| OpenError::Route(RouteError::Busy))?;
        let link_id = Uuid::new_v4();
        let generation = 1;
        let requester_role = if request.terminator == Terminator::Server {
            TicketRole::Desktop
        } else {
            TicketRole::Requester
        };
        let ticket = self
            .tickets
            .issue(
                LinkTicket {
                    link_id,
                    role: requester_role,
                    principal: request.principal.clone(),
                    generation,
                },
                request.requester_ticket_expires_at,
                now,
            )
            .map_err(|_| OpenError::Route(RouteError::Busy))?;
        // A desktop link's target ticket is minted when the browser arrives.
        let offer = if request.terminator == Terminator::Device {
            Some(
                self.tickets
                    .issue(
                        LinkTicket {
                            link_id,
                            role: TicketRole::Target,
                            principal: target_principal(&request.target),
                            generation,
                        },
                        request.target_ticket_expires_at,
                        now,
                    )
                    .map_err(|_| OpenError::Route(RouteError::Busy))?,
            )
        } else {
            None
        };
        let pairing = if request.terminator == Terminator::Server {
            // The browser must use its ticket; pairing starts after that.
            std::time::Duration::from_secs(
                (request.requester_ticket_expires_at - now).clamp(1, 60) as u64
            )
        } else {
            PAIRING_TIMEOUT
        };
        let (close_tx, close_rx) = watch::channel(None);
        let (deadline_tx, deadline_rx) = watch::channel(instant + pairing);
        let (paired_tx, paired_rx) = oneshot::channel();
        let created_at = DateTime::<Utc>::from_timestamp(now, 0).unwrap_or_else(Utc::now);
        links.active.insert(
            link_id,
            LinkEntry {
                id: link_id,
                user_id: user_id.clone(),
                requester: request.principal.clone(),
                requester_instance_id: request.requester_instance_id.clone(),
                target: request.target.clone(),
                terminator: request.terminator,
                created_at,
                created: instant,
                generation,
                phase: Phase::Pending {
                    requester_arrived: false,
                    target_arrived: false,
                    waiting: None,
                },
                close_tx: Arc::new(close_tx),
                deadline_tx,
                paired_tx: Some(paired_tx),
                counters: Arc::new(LinkCounters::default()),
                desktop: request.desktop,
                _slot: slot,
                _bridge_slot: bridge_slot,
            },
        );
        let records = links.requests.entry(user_id).or_default();
        if records.len() >= REQUEST_IDS_PER_USER
            && let Some(oldest) = records
                .iter()
                .min_by_key(|(_, record)| record.until)
                .map(|(id, _)| *id)
        {
            records.remove(&oldest);
        }
        records.insert(
            request.request_id,
            RequestRecord {
                link_id,
                terminator: request.terminator,
                until: instant + std::time::Duration::from_secs(REQUEST_ID_TTL_SECONDS as u64),
            },
        );
        Ok(Opened {
            link_id,
            ticket,
            target: request.target,
            offer,
            close_rx,
            deadline_rx,
            paired_rx: Some(paired_rx),
            repeat: false,
        })
    }

    fn repeat(
        &self,
        links: &mut Links,
        link_id: Uuid,
        request: &OpenRequest,
        now: i64,
        instant: Instant,
    ) -> Result<Opened, OpenError> {
        let Some(entry) = links.active.get_mut(&link_id) else {
            return Err(OpenError::PendingGone);
        };
        let requester_arrived = match &entry.phase {
            Phase::Pending {
                requester_arrived, ..
            } => *requester_arrived,
            Phase::Open { .. } => true,
        };
        if requester_arrived
            || entry.close_tx.borrow().is_some()
            || entry.requester.device_id != request.principal.device_id
            || entry.requester.session_id != request.principal.session_id
        {
            return Err(OpenError::PendingGone);
        }
        if entry.target.device_id != request.target.device_id {
            return Err(OpenError::InvalidRequest);
        }
        let generation = entry.generation + 1;
        let role = if entry.terminator == Terminator::Server {
            TicketRole::Desktop
        } else {
            TicketRole::Requester
        };
        let ticket = self
            .tickets
            .issue(
                LinkTicket {
                    link_id,
                    role,
                    principal: entry.requester.clone(),
                    generation,
                },
                request.requester_ticket_expires_at,
                now,
            )
            .map_err(|_| OpenError::Route(RouteError::Busy))?;
        // The earlier ticket stops working: its generation is now stale.
        entry.generation = generation;
        if entry.terminator == Terminator::Server {
            if let Some(desktop) = entry.desktop.as_mut() {
                desktop.server_grant = request
                    .desktop
                    .as_ref()
                    .and_then(|spec| spec.server_grant.clone());
                desktop.protocol = request
                    .desktop
                    .as_ref()
                    .map(|spec| spec.protocol.clone())
                    .unwrap_or_else(|| desktop.protocol.clone());
            }
        }
        let extended = (instant
            + if entry.terminator == Terminator::Server {
                std::time::Duration::from_secs(
                    (request.requester_ticket_expires_at - now).clamp(1, 60) as u64,
                )
            } else {
                PAIRING_TIMEOUT
            })
        .min(entry.created + MAX_PAIRING_WINDOW);
        entry.deadline_tx.send_if_modified(|deadline| {
            if extended > *deadline {
                *deadline = extended;
                true
            } else {
                false
            }
        });
        Ok(Opened {
            link_id,
            ticket,
            target: entry.target.clone(),
            offer: None,
            close_rx: entry.close_tx.subscribe(),
            deadline_rx: entry.deadline_tx.subscribe(),
            paired_rx: None,
            repeat: true,
        })
    }

    /// Removes a link whose offer could not be delivered.
    pub(crate) fn abort(&self, link_id: Uuid, user_id: &str, request_id: Uuid) {
        let mut links = self.lock();
        links.active.remove(&link_id);
        if let Some(records) = links.requests.get_mut(user_id) {
            records.remove(&request_id);
        }
    }

    /// Consumes a link or desktop ticket.
    pub(crate) fn consume_ticket(&self, raw: &str, now: i64) -> Option<LinkTicket> {
        self.tickets.consume(raw, now)
    }

    /// A link or desktop socket arrived with a consumed ticket. `Ok(None)`:
    /// the socket was handed to the task holding the peer. `Ok(Some(_))`:
    /// the caller holds the first socket and waits for the peer.
    pub(crate) fn arrive(
        &self,
        ticket: &LinkTicket,
        socket: WebSocket,
        session: SessionWatch,
    ) -> Result<Option<FirstArrival>, (WebSocket, CloseSpec)> {
        let side = match ticket.role {
            TicketRole::Requester => Side::Requester,
            TicketRole::Target => Side::Target,
            TicketRole::Desktop => return Err((socket, AUTH)),
        };
        let mut links = self.lock();
        let Some(entry) = links.active.get_mut(&ticket.link_id) else {
            let spec = links
                .tombstones
                .get(&ticket.link_id)
                .map(|tombstone| match side {
                    Side::Requester => tombstone.requester,
                    Side::Target => tombstone.target,
                })
                .unwrap_or(AUTH);
            return Err((socket, spec));
        };
        if !ticket_matches(entry, ticket, side) {
            return Err((socket, AUTH));
        }
        if let Some(cmd) = *entry.close_tx.borrow() {
            return Err((socket, cmd.for_side(side).unwrap_or(pump::PEER_CLOSED)));
        }
        let Phase::Pending {
            requester_arrived,
            target_arrived,
            waiting,
        } = &mut entry.phase
        else {
            return Err((socket, DUPLICATE));
        };
        let arrived = match side {
            Side::Requester => requester_arrived,
            Side::Target => target_arrived,
        };
        if std::mem::replace(arrived, true) {
            return Err((socket, DUPLICATE));
        }
        match waiting.take() {
            None => {
                let (deliver, peer) = oneshot::channel();
                *waiting = Some(Waiting { side, deliver });
                Ok(Some(FirstArrival {
                    side,
                    info: entry.info(),
                    peer,
                    socket,
                    session,
                }))
            }
            Some(first) if first.side == side => {
                *waiting = Some(first);
                Err((socket, DUPLICATE))
            }
            Some(first) => match first.deliver.send(Arrival { socket, session }) {
                Ok(()) => {
                    entry.phase = Phase::Open {
                        linked_at: Utc::now(),
                    };
                    if let Some(paired) = entry.paired_tx.take() {
                        let _ = paired.send(());
                    }
                    Ok(None)
                }
                Err(arrival) => {
                    // The first socket's task already left; it decided the
                    // close, which the supervisor applies.
                    decide(
                        &entry.close_tx,
                        CloseCmd::both(pump::PEER_CLOSED.code, "PEER_CLOSED"),
                    );
                    Err((arrival.socket, pump::PEER_CLOSED))
                }
            },
        }
    }

    /// The browser of a desktop link arrived and sent its hello: the link
    /// waits for the target, which is offered the link now.
    pub(crate) fn desktop_arrived(
        &self,
        ticket: &LinkTicket,
        now: i64,
        target_ticket_expires_at: i64,
    ) -> Result<DesktopArrival, CloseSpec> {
        let mut links = self.lock();
        let Some(entry) = links.active.get_mut(&ticket.link_id) else {
            return Err(links
                .tombstones
                .get(&ticket.link_id)
                .map(|tombstone| tombstone.requester)
                .unwrap_or(AUTH));
        };
        if ticket.role != TicketRole::Desktop
            || entry.terminator != Terminator::Server
            || entry.user_id != ticket.principal.user_id
            || entry.requester != ticket.principal
            || entry.generation != ticket.generation
        {
            return Err(AUTH);
        }
        if let Some(cmd) = *entry.close_tx.borrow() {
            return Err(cmd.requester.unwrap_or(pump::PEER_CLOSED));
        }
        let Phase::Pending {
            requester_arrived,
            waiting,
            ..
        } = &mut entry.phase
        else {
            return Err(DUPLICATE);
        };
        if std::mem::replace(requester_arrived, true) {
            return Err(DUPLICATE);
        }
        let Some(desktop) = entry.desktop.as_mut() else {
            return Err(AUTH);
        };
        let Some(server_grant) = desktop.server_grant.take() else {
            return Err(AUTH);
        };
        let protocol = desktop.protocol.clone();
        let target_ticket = self
            .tickets
            .issue(
                LinkTicket {
                    link_id: entry.id,
                    role: TicketRole::Target,
                    principal: target_principal(&entry.target),
                    generation: entry.generation,
                },
                target_ticket_expires_at,
                now,
            )
            .map_err(|_| CloseSpec::new(4429, "REMOTE_BUSY"))?;
        let (deliver, peer) = oneshot::channel();
        *waiting = Some(Waiting {
            side: Side::Requester,
            deliver,
        });
        // The target now has 20 s to connect.
        let deadline = Instant::now() + PAIRING_TIMEOUT;
        entry.deadline_tx.send_replace(deadline);
        Ok(DesktopArrival {
            info: entry.info(),
            peer,
            target_ticket,
            server_grant,
            protocol,
        })
    }

    /// A pending link closed: removes it, remembers its close codes for late
    /// sockets, and returns it for audit.
    fn finish_pending(&self, link_id: Uuid, cmd: CloseCmd) -> Option<LinkInfo> {
        let mut links = self.lock();
        if !links.active.get(&link_id).is_some_and(LinkEntry::pending) {
            return None;
        }
        let entry = links.active.remove(&link_id)?;
        links.tombstones.insert(
            link_id,
            Tombstone {
                requester: cmd.requester.unwrap_or(pump::PEER_CLOSED),
                target: cmd.target.unwrap_or(pump::PEER_CLOSED),
                until: Instant::now() + TOMBSTONE_TTL,
            },
        );
        Some(entry.info())
    }

    /// A paired link's pump ended.
    pub(crate) fn finish_open(&self, link_id: Uuid) -> Option<DateTime<Utc>> {
        let mut links = self.lock();
        let entry = links.active.remove(&link_id)?;
        match entry.phase {
            Phase::Open { linked_at } => Some(linked_at),
            Phase::Pending { .. } => Some(entry.created_at),
        }
    }

    /// `DELETE /api/v1/remote/links/{id}`: only participants may close.
    pub(crate) fn delete(&self, principal: &Principal, link_id: Uuid) -> bool {
        let links = self.lock();
        let Some(entry) = links.active.get(&link_id) else {
            return false;
        };
        if entry.participant(principal).is_none() {
            return false;
        }
        decide(&entry.close_tx, CloseCmd::both(4410, "DELETED"));
        true
    }

    /// `GET /api/v1/remote/links`: links in which the caller's device takes
    /// part.
    pub(crate) fn list(&self, principal: &Principal) -> Vec<Value> {
        let links = self.lock();
        let mut items: Vec<(DateTime<Utc>, Value)> = links
            .active
            .values()
            .filter_map(|entry| {
                let side = entry.participant(principal)?;
                if entry.close_tx.borrow().is_some() {
                    return None;
                }
                let peer = match side {
                    Side::Requester => &entry.target.device_id,
                    Side::Target => &entry.requester.device_id,
                };
                let (state, opened_at) = match &entry.phase {
                    Phase::Pending { .. } => ("pending", entry.created_at),
                    Phase::Open { linked_at } => ("open", *linked_at),
                };
                Some((
                    opened_at,
                    json!({
                        "link_id": entry.id,
                        "role": side.as_str(),
                        "peer_device_id": peer,
                        "terminator": entry.terminator,
                        "state": state,
                        "opened_at": ts(opened_at),
                        "channels_open": entry.counters.channels_open.load(Ordering::Relaxed),
                        "bytes_to_target": entry.counters.to_target.load(Ordering::Relaxed),
                        "bytes_to_requester": entry.counters.to_requester.load(Ordering::Relaxed),
                    }),
                ))
            })
            .collect();
        items.sort_by_key(|(opened_at, _)| *opened_at);
        items.into_iter().map(|(_, item)| item).collect()
    }

    fn declined(&self, decline: LinkDecline) {
        let links = self.lock();
        let Some(entry) = links.active.get(&decline.link_id) else {
            return;
        };
        if entry.user_id != decline.user_id
            || entry.target.device_id != decline.target_device_id
            || !entry.pending()
        {
            return;
        }
        let spec = CloseSpec::new(4403, decline.code);
        decide(
            &entry.close_tx,
            CloseCmd {
                requester: Some(spec),
                target: Some(spec),
                reason: "DECLINED",
            },
        );
    }

    /// Applies one revocation event to every affected link.
    fn revoke(&self, event: &RevocationEvent) {
        let links = self.lock();
        for entry in links.active.values() {
            let cmd = match event {
                RevocationEvent::TargetDisabled { user_id, device_id } => {
                    (entry.user_id == *user_id && entry.target.device_id == *device_id)
                        .then_some(CloseCmd::both(4403, "REMOTE_ACCESS_OFF"))
                }
                RevocationEvent::DeviceRevoked { user_id, device_id } => {
                    if entry.user_id != *user_id {
                        None
                    } else if entry.requester.device_id == *device_id {
                        Some(CloseCmd {
                            requester: Some(CloseSpec::new(4403, "DEVICE_REVOKED")),
                            target: Some(CloseSpec::new(4404, "PEER_REMOVED")),
                            reason: "DEVICE_REVOKED",
                        })
                    } else if entry.target.device_id == *device_id {
                        Some(CloseCmd {
                            requester: Some(CloseSpec::new(4404, "PEER_REMOVED")),
                            target: Some(CloseSpec::new(4403, "DEVICE_REVOKED")),
                            reason: "DEVICE_REVOKED",
                        })
                    } else {
                        None
                    }
                }
                RevocationEvent::SessionInvalid { session_id } => (entry.requester.session_id
                    == *session_id
                    || entry.target.session_id == *session_id)
                    .then_some(CloseCmd::both(4401, "SESSION_INVALID")),
                RevocationEvent::AccountClosed { user_id } => {
                    (entry.user_id == *user_id).then_some(CloseCmd::both(4403, "ACCOUNT_CLOSED"))
                }
                RevocationEvent::Shutdown => Some(CloseCmd::both(1001, "SERVER_SHUTDOWN")),
            };
            if let Some(cmd) = cmd {
                decide(&entry.close_tx, cmd);
            }
        }
    }

    /// After a lagged revocation stream: rechecks every link's target and
    /// closes links whose target no longer accepts them.
    fn recheck_targets(&self) {
        let links = self.lock();
        for entry in links.active.values() {
            let routed = self.router.resolve_target(
                &entry.requester,
                &entry.target.device_id,
                Some(&entry.target.instance_id),
                entry.terminator,
            );
            if matches!(
                routed,
                Err(RouteError::RemoteAccessOff | RouteError::NotFound | RouteError::Disabled)
            ) {
                decide(&entry.close_tx, CloseCmd::both(4403, "REMOTE_ACCESS_OFF"));
            }
        }
    }
}

pub(crate) struct FirstArrival {
    pub side: Side,
    pub info: LinkInfo,
    pub peer: oneshot::Receiver<Arrival>,
    pub socket: WebSocket,
    pub session: SessionWatch,
}

pub(crate) struct DesktopArrival {
    pub info: LinkInfo,
    pub peer: oneshot::Receiver<Arrival>,
    pub target_ticket: String,
    pub server_grant: Zeroizing<String>,
    pub protocol: String,
}

/// A link ticket fits the link it names: same account, the device and login
/// session it was issued to, and (for the requester) the current
/// generation, so a ticket replaced by a `request_id` repeat fails.
fn ticket_matches(entry: &LinkEntry, ticket: &LinkTicket, side: Side) -> bool {
    entry.user_id == ticket.principal.user_id
        && match side {
            Side::Requester => {
                ticket.role == TicketRole::Requester
                    && entry.terminator == Terminator::Device
                    && entry.requester == ticket.principal
                    && entry.generation == ticket.generation
            }
            // A repeat replaces only the requester's ticket.
            Side::Target => {
                ticket.role == TicketRole::Target
                    && target_principal(&entry.target) == ticket.principal
            }
        }
}

pub(crate) fn target_principal(target: &AcceptingTarget) -> Principal {
    Principal {
        user_id: target.user_id.clone(),
        device_id: target.device_id.clone(),
        session_id: target.session_id.clone(),
    }
}

async fn revocation_loop(registry: Weak<Inner>, mut events: broadcast::Receiver<RevocationEvent>) {
    loop {
        let event = events.recv().await;
        let Some(registry) = registry.upgrade() else {
            return;
        };
        match event {
            Ok(event) => registry.revoke(&event),
            Err(broadcast::error::RecvError::Lagged(missed)) => {
                tracing::warn!(
                    missed,
                    "remote link revocation events lagged; rechecking targets"
                );
                registry.recheck_targets();
            }
            Err(broadcast::error::RecvError::Closed) => return,
        }
    }
}

/// Watches a pending link until it pairs or closes (see the module docs).
pub(crate) async fn supervise_pending(
    state: AppState,
    registry: Arc<Inner>,
    link_id: Uuid,
    mut close_rx: watch::Receiver<Option<CloseCmd>>,
    mut deadline_rx: watch::Receiver<Instant>,
    mut paired_rx: oneshot::Receiver<()>,
    terminator: Terminator,
) {
    let close_tx = {
        let links = registry.lock();
        match links.active.get(&link_id) {
            Some(entry) => entry.close_tx.clone(),
            None => return,
        }
    };
    let mut paired_done = false;
    loop {
        let deadline = *deadline_rx.borrow_and_update();
        tokio::select! {
            biased;
            _ = &mut paired_rx, if !paired_done => {
                paired_done = true;
                // Paired (or removed by its owner): the pump owner takes over.
                if registry.lock().active.get(&link_id).is_none_or(|entry| !entry.pending()) {
                    return;
                }
            }
            _ = pump::closed(&mut close_rx) => break,
            changed = deadline_rx.changed() => {
                if changed.is_err() {
                    return;
                }
            }
            _ = tokio::time::sleep_until(deadline) => {
                let cmd = match terminator {
                    Terminator::Device => CloseCmd::both(4408, "REMOTE_TARGET_TIMEOUT"),
                    // The browser never used its desktop ticket.
                    Terminator::Server if !registry.requester_arrived(link_id) => CloseCmd {
                        requester: None,
                        target: None,
                        reason: "TICKET_EXPIRED",
                    },
                    Terminator::Server => CloseCmd {
                        requester: Some(CloseSpec::new(4404, "REMOTE_TARGET_TIMEOUT")),
                        target: Some(CloseSpec::new(4408, "REMOTE_TARGET_TIMEOUT")),
                        reason: "REMOTE_TARGET_TIMEOUT",
                    },
                };
                decide(&close_tx, cmd);
            }
        }
    }
    let Some(cmd) = *close_rx.borrow() else {
        return;
    };
    let Some(info) = registry.finish_pending(link_id, cmd) else {
        return;
    };
    registry
        .router
        .link_closed(link_id, &info.user_id, cmd.reason);
    tracing::info!(
        link_id = %link_id,
        requester_device_id = %info.requester.device_id,
        target_device_id = %info.target.device_id,
        reason = cmd.reason,
        "remote link closed before pairing"
    );
    if matches!(cmd.reason, "DECLINED" | "REMOTE_TARGET_TIMEOUT") {
        audit(
            &state,
            &info.user_id,
            &info.target.device_id,
            AUDIT_LINK_DECLINED,
            link_id,
        )
        .await;
    }
}

/// Records a link audit event. Metadata only: the link id as resource, the
/// acting device; never a ticket, token, destination or payload.
pub(crate) async fn audit(
    state: &AppState,
    user_id: &str,
    actor_device_id: &str,
    action: &str,
    link_id: Uuid,
) {
    let link = link_id.to_string();
    let result = async {
        let mut tx = state.db.begin().await.map_err(crate::ApiError::internal)?;
        crate::audit::record_account_event_tx(
            &mut tx,
            state,
            user_id,
            Some(actor_device_id),
            action,
            "link",
            Some(&link),
            AuditSource::Api,
            Utc::now().timestamp(),
        )
        .await?;
        tx.commit().await.map_err(crate::ApiError::internal)
    }
    .await;
    if result.is_err() {
        tracing::warn!(link_id = %link_id, action, "remote link audit event could not be recorded");
    }
}
