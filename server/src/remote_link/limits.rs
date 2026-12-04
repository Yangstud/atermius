//! Limits of the data plane (design §14.1, protocol §4.3, §4.6, §9, §15,
//! §17). Everything is in memory and bounded.

use std::time::Duration;

use crate::remote_access::limits::PreAuthPool;

/// `/remote/v1/link` and `/remote/v1/desktop` sockets before their first
/// frame share one pool: 128 global, 8 per client network.
pub(crate) const LINK_PREAUTH_GLOBAL: usize = 128;
pub(crate) const LINK_PREAUTH_PER_NETWORK: usize = 8;

/// Links (requester/target pairs), reserved by the authenticated POST.
pub(crate) const MAX_LINKS_GLOBAL: usize = 256;
/// Per (requester device, target device, terminator).
pub(crate) const MAX_LINKS_PER_PAIR: usize = 4;
pub(crate) const MAX_PENDING_PER_USER: usize = 32;
/// Server-terminated desktop bridges.
pub(crate) const MAX_BRIDGES_GLOBAL: usize = 32;
pub(crate) const MAX_BRIDGES_PER_USER: usize = 4;

/// Ticket and link creation rates (per minute).
pub(crate) const RATE_WINDOW_SECONDS: i64 = 60;
pub(crate) const LINKS_PER_USER_PER_MINUTE: usize = 30;
pub(crate) const LINKS_PER_PAIR_PER_MINUTE: usize = 10;
pub(crate) const DESKTOP_TICKETS_PER_USER_PER_MINUTE: usize = 10;

/// `request_id` idempotency: 60 s, 256 entries per user.
pub(crate) const REQUEST_ID_TTL_SECONDS: i64 = 60;
pub(crate) const REQUEST_IDS_PER_USER: usize = 256;

/// First frame of a link or desktop socket.
pub(crate) const FIRST_FRAME_TIMEOUT: Duration = Duration::from_secs(10);
pub(crate) const LINK_FIRST_FRAME_MAX_BYTES: usize = 1024;
/// Both sockets must arrive within this time of the link's creation (or of
/// the last `request_id` repeat).
pub(crate) const PAIRING_TIMEOUT: Duration = Duration::from_secs(20);
/// A `request_id` repeat never pushes the pairing deadline further than this
/// from the link's creation.
pub(crate) const MAX_PAIRING_WINDOW: Duration = Duration::from_secs(60);
/// How long a closed pending link keeps answering late sockets with its
/// close code (a little over the ticket lifetime).
pub(crate) const TOMBSTONE_TTL: Duration = Duration::from_secs(35);

/// Pump timing (protocol §9.3).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct LinkTimings {
    pub write_timeout: Duration,
    pub ping_interval: Duration,
    pub pong_timeout: Duration,
    pub idle_timeout: Duration,
    pub handshake_cap: Duration,
    pub lifetime: Duration,
    /// After a LINK_CLOSE, how long the sender has to close its socket.
    pub link_close_grace: Duration,
    /// Close frames at teardown.
    pub close_timeout: Duration,
}

impl Default for LinkTimings {
    fn default() -> Self {
        Self {
            write_timeout: Duration::from_secs(30),
            ping_interval: Duration::from_secs(30),
            pong_timeout: Duration::from_secs(75),
            idle_timeout: Duration::from_secs(120),
            handshake_cap: Duration::from_secs(150),
            lifetime: Duration::from_secs(24 * 60 * 60),
            link_close_grace: Duration::from_secs(5),
            close_timeout: Duration::from_secs(2),
        }
    }
}

/// A link carries at most 16 GiB in total.
pub(crate) const MAX_LINK_BYTES: u64 = 16 * 1024 * 1024 * 1024;

/// Desktop bridge (protocol §15).
pub(crate) const DESKTOP_MAX_MESSAGE_BYTES: usize = 96 * 1024;
pub(crate) const DESKTOP_HELLO_TIMEOUT: Duration = Duration::from_secs(10);
pub(crate) const SERVER_OK_TIMEOUT: Duration = Duration::from_secs(20);
/// Egress DNS (5 s) and connect (15 s) on the target, plus margin.
pub(crate) const ACCEPT_TIMEOUT: Duration = Duration::from_secs(25);
pub(crate) const GUACD_TIMEOUT: Duration = Duration::from_secs(10);
pub(crate) const BRIDGE_ACCEPT_TIMEOUT: Duration = Duration::from_secs(10);
/// The receive window the server announces on the bridge's channel 1.
pub(crate) const BRIDGE_WINDOW: u32 = 1024 * 1024;

pub(crate) fn link_preauth_pool() -> PreAuthPool {
    PreAuthPool::new(LINK_PREAUTH_GLOBAL, LINK_PREAUTH_PER_NETWORK)
}
