//! Admission pools, rate limits and the inbound frame bucket of the control
//! plane (design §14.1, protocol §3, §6.2).
//!
//! Everything here is in memory and bounded. The pre-auth pool is generic so
//! the link and desktop sockets can use their own instance with other limits.

use std::{
    collections::{HashMap, VecDeque},
    sync::{Arc, Mutex},
};

use ipnet::IpNet;
use tokio::{
    sync::{OwnedSemaphorePermit, Semaphore},
    time::Instant,
};

/// Control sockets before their first frame: 64 global, 8 per client network.
pub(crate) const CONTROL_PREAUTH_GLOBAL: usize = 64;
pub(crate) const CONTROL_PREAUTH_PER_NETWORK: usize = 8;
/// Authenticated control sockets (taken only after the ticket is consumed).
pub(crate) const CONTROL_GLOBAL: usize = 512;
pub(crate) const CONTROL_PER_USER: usize = 32;
pub(crate) const CONTROL_PER_DEVICE: usize = 8;
/// Control ticket issuance.
pub(crate) const CONTROL_TICKETS_PER_USER_PER_MINUTE: usize = 30;
pub(crate) const CONTROL_TICKETS_PER_SESSION_PER_MINUTE: usize = 12;
/// Inbound control frames: 20/s sustained, burst 60.
pub(crate) const INBOUND_FRAMES_PER_SECOND: u32 = 20;
pub(crate) const INBOUND_FRAME_BURST: u32 = 60;

/// Admission for sockets that have not authenticated yet. A socket that
/// cannot get a permit is refused before the WebSocket upgrade, so a flood
/// from one network cannot hold more than `per_network` slots and the whole
/// pool never touches authenticated capacity.
pub(crate) struct PreAuthPool {
    global: Arc<Semaphore>,
    per_network: usize,
    networks: Arc<Mutex<HashMap<IpNet, usize>>>,
}

pub(crate) struct PreAuthPermit {
    _global: OwnedSemaphorePermit,
    network: IpNet,
    networks: Arc<Mutex<HashMap<IpNet, usize>>>,
}

impl Drop for PreAuthPermit {
    fn drop(&mut self) {
        if let Ok(mut networks) = self.networks.lock()
            && let Some(count) = networks.get_mut(&self.network)
        {
            *count = count.saturating_sub(1);
            if *count == 0 {
                networks.remove(&self.network);
            }
        }
    }
}

impl PreAuthPool {
    pub(crate) fn new(global: usize, per_network: usize) -> Self {
        Self {
            global: Arc::new(Semaphore::new(global)),
            per_network,
            networks: Arc::new(Mutex::new(HashMap::new())),
        }
    }

    pub(crate) fn try_acquire(&self, network: IpNet) -> Option<PreAuthPermit> {
        let mut networks = self.networks.lock().ok()?;
        let count = networks.get(&network).copied().unwrap_or(0);
        if count >= self.per_network {
            return None;
        }
        let global = self.global.clone().try_acquire_owned().ok()?;
        networks.insert(network, count + 1);
        Some(PreAuthPermit {
            _global: global,
            network,
            networks: self.networks.clone(),
        })
    }

    #[cfg(test)]
    pub(crate) fn available(&self) -> usize {
        self.global.available_permits()
    }
}

/// Per-key sliding windows (for ticket issuance). Keys whose window emptied
/// are dropped on the next check, so memory follows active callers only.
#[derive(Default)]
pub(crate) struct SlidingWindowLimiter {
    windows: Mutex<HashMap<String, VecDeque<i64>>>,
}

impl SlidingWindowLimiter {
    /// Checks every `(key, limit)` pair against a `window`-second window and
    /// records one event for all of them only when none is exhausted.
    /// `Err(retry_after_seconds)` otherwise.
    pub(crate) fn check_all(
        &self,
        keys: &[(&str, usize)],
        window: i64,
        now: i64,
    ) -> Result<(), u64> {
        let Ok(mut windows) = self.windows.lock() else {
            return Err(window as u64);
        };
        if windows.len() > 50_000 {
            windows.retain(|_, events| events.back().is_some_and(|last| *last > now - window));
        }
        let mut retry_after = 0_u64;
        for (key, limit) in keys {
            if let Some(events) = windows.get_mut(*key) {
                while events.front().is_some_and(|first| *first <= now - window) {
                    events.pop_front();
                }
                if events.len() >= *limit {
                    let oldest = events.front().copied().unwrap_or(now);
                    retry_after = retry_after.max((oldest + window - now).max(1) as u64);
                }
            }
        }
        if retry_after > 0 {
            return Err(retry_after);
        }
        for (key, _) in keys {
            windows.entry((*key).to_owned()).or_default().push_back(now);
        }
        Ok(())
    }
}

/// Token bucket for inbound control frames. Uses tokio's clock so paused-time
/// tests see the same behaviour as production.
pub(crate) struct InboundRate {
    tokens: f64,
    capacity: f64,
    per_second: f64,
    last: Instant,
}

impl InboundRate {
    pub(crate) fn new(per_second: u32, burst: u32) -> Self {
        Self {
            tokens: f64::from(burst),
            capacity: f64::from(burst),
            per_second: f64::from(per_second),
            last: Instant::now(),
        }
    }

    pub(crate) fn control() -> Self {
        Self::new(INBOUND_FRAMES_PER_SECOND, INBOUND_FRAME_BURST)
    }

    /// Takes one token; `false` means the sender exceeded the rate.
    pub(crate) fn admit(&mut self) -> bool {
        let now = Instant::now();
        let elapsed = now.saturating_duration_since(self.last);
        self.last = now;
        self.tokens = (self.tokens + elapsed.as_secs_f64() * self.per_second).min(self.capacity);
        if self.tokens >= 1.0 {
            self.tokens -= 1.0;
            true
        } else {
            false
        }
    }
}

/// Time before a refill of one frame, for documentation and tests.
#[cfg(test)]
pub(crate) fn inbound_refill_interval() -> std::time::Duration {
    std::time::Duration::from_millis(1000 / u64::from(INBOUND_FRAMES_PER_SECOND))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn network(text: &str) -> IpNet {
        crate::network_protection::client_network(text.parse().unwrap())
    }

    #[test]
    fn preauth_pool_bounds_each_network_and_the_whole_pool() {
        let pool = PreAuthPool::new(10, 3);
        let flood = network("127.0.1.7");
        let held: Vec<_> = (0..3)
            .map(|_| pool.try_acquire(flood).expect("per-network slot"))
            .collect();
        assert!(
            pool.try_acquire(flood).is_none(),
            "fourth socket from one network is refused"
        );
        assert!(
            pool.try_acquire(network("127.0.1.200")).is_none(),
            "addresses in the same /24 share the network budget"
        );
        let other = pool
            .try_acquire(network("127.0.0.1"))
            .expect("another network still gets a slot");
        drop(held);
        assert!(
            pool.try_acquire(flood).is_some(),
            "slots are released on drop"
        );
        drop(other);
        assert_eq!(pool.available(), 10);

        let mut many = Vec::new();
        for index in 0..10_u8 {
            many.push(
                pool.try_acquire(network(&format!("10.{index}.0.1")))
                    .unwrap(),
            );
        }
        assert!(
            pool.try_acquire(network("10.200.0.1")).is_none(),
            "global cap holds"
        );
    }

    #[test]
    fn sliding_window_records_only_when_every_key_has_room() {
        let limiter = SlidingWindowLimiter::default();
        for _ in 0..2 {
            limiter
                .check_all(&[("user", 3), ("session", 2)], 60, 100)
                .unwrap();
        }
        // The session key is exhausted; the user key must not be charged.
        assert!(
            limiter
                .check_all(&[("user", 3), ("session", 2)], 60, 101)
                .is_err()
        );
        limiter
            .check_all(&[("user", 3), ("other-session", 2)], 60, 101)
            .unwrap();
        let retry = limiter
            .check_all(&[("user", 3), ("third-session", 2)], 60, 102)
            .unwrap_err();
        assert_eq!(retry, 58);
        limiter
            .check_all(&[("user", 3), ("session", 2)], 60, 161)
            .unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn inbound_bucket_allows_the_burst_then_the_sustained_rate() {
        let mut bucket = InboundRate::control();
        for _ in 0..INBOUND_FRAME_BURST {
            assert!(bucket.admit());
        }
        assert!(!bucket.admit(), "the 61st frame in a burst is refused");
        tokio::time::advance(inbound_refill_interval()).await;
        assert!(bucket.admit(), "one frame refills every 50 ms");
        assert!(!bucket.admit());
    }
}
