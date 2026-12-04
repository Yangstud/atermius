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

/// Parsed from ATERMIUS_REMOTE_ACCESS_* in `open_state` (S1) and held by
/// `RemoteHub`. Not part of `Config`, so `Config { .. }` literals in tests
/// stay unchanged. `Default` is the disabled state.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RemoteAccessConfig {
    pub enabled: bool,
    pub server_desktop: bool,
    pub max_links_per_user: usize,
}

impl Default for RemoteAccessConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            server_desktop: false,
            max_links_per_user: 16,
        }
    }
}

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
    /// Login session of the instance's control socket. The target's link
    /// ticket is bound to it and the link watches it (design §10).
    pub session_id: String,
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
    /// Current configuration; S2 reads its limits and the server-desktop
    /// switch from here, so tests that call `set_config` affect both.
    fn config(&self) -> RemoteAccessConfig;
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
