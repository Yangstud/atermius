//! The bridge floor (design §7.9b, protocol §15): while the server desktop
//! bridge is enabled, the server's guacd-facing address joins the fixed
//! Relay destination floor for every port, so no Relay ticket, desktop
//! gateway session or share gateway session of any account can make guacd
//! dial a bridge listener.
//!
//! The address is computed once from `ATERMIUS_GUACD_ADDRESS`: the local IP
//! the routing table picks towards guacd. Bridge listeners bind exactly this
//! address. The floor stays fixed and non-configurable (relay-no-policy).

use std::{
    collections::HashMap,
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, ToSocketAddrs, UdpSocket},
    sync::{Arc, Mutex, Weak},
};

use crate::Config;

/// Something that says whether its bridge is enabled right now.
pub(crate) trait BridgeGate: Send + Sync {
    fn bridge_enabled(&self) -> bool;
}

struct Entry {
    address: IpAddr,
    /// `None` is a process-lifetime entry (enabled from the environment at
    /// startup); otherwise the gate decides.
    gate: Option<Weak<dyn BridgeGate>>,
}

static FLOOR: Mutex<Vec<Entry>> = Mutex::new(Vec::new());
static ADDRESSES: Mutex<Option<HashMap<String, Option<IpAddr>>>> = Mutex::new(None);

fn lock_floor() -> std::sync::MutexGuard<'static, Vec<Entry>> {
    FLOOR
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// The local address the server uses to reach `guacd_address` (`host:port`).
/// Uses a connected UDP socket, which sends nothing. Cached per address.
pub(crate) fn guacd_facing_address(guacd_address: &str) -> Option<IpAddr> {
    let mut cache = ADDRESSES
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let cache = cache.get_or_insert_with(HashMap::new);
    if let Some(address) = cache.get(guacd_address) {
        return *address;
    }
    let address = compute(guacd_address);
    if cache.len() < 64 {
        cache.insert(guacd_address.to_owned(), address);
    }
    address
}

fn compute(guacd_address: &str) -> Option<IpAddr> {
    let guacd: SocketAddr = guacd_address.to_socket_addrs().ok()?.next()?;
    let unspecified = match guacd {
        SocketAddr::V4(_) => SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), 0),
        SocketAddr::V6(_) => SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), 0),
    };
    let socket = UdpSocket::bind(unspecified).ok()?;
    socket.connect(guacd).ok()?;
    let local = socket.local_addr().ok()?.ip();
    (!local.is_unspecified()).then_some(local)
}

/// Called once in `open_state`. When the bridge is enabled from the
/// environment, its address stays in the floor for the process lifetime.
pub(crate) fn init(config: &Config, enabled: bool) {
    if !enabled {
        return;
    }
    let Some(guacd) = config.guacd_address.as_deref() else {
        return;
    };
    match guacd_facing_address(guacd) {
        Some(address) => {
            let mut floor = lock_floor();
            if !floor
                .iter()
                .any(|entry| entry.gate.is_none() && entry.address == address)
            {
                floor.push(Entry {
                    address,
                    gate: None,
                });
            }
        }
        None => tracing::warn!(
            "remote access server desktop bridge disabled: the guacd-facing address could not be determined"
        ),
    }
}

/// Registers a runtime gate (the link registry): its address is in the floor
/// whenever the gate reports the bridge as enabled.
pub(crate) fn register(address: IpAddr, gate: Weak<dyn BridgeGate>) {
    let mut floor = lock_floor();
    floor.retain(|entry| {
        entry
            .gate
            .as_ref()
            .is_none_or(|gate| gate.strong_count() > 0)
    });
    floor.push(Entry {
        address,
        gate: Some(gate),
    });
}

/// `relay::relay_target_allowed` refuses this address for every port.
pub(crate) fn is_bridge_ip(ip: IpAddr) -> bool {
    let ip = match ip {
        IpAddr::V6(v6) => v6.to_ipv4_mapped().map(IpAddr::V4).unwrap_or(ip),
        other => other,
    };
    let gates: Vec<Arc<dyn BridgeGate>> = {
        let floor = lock_floor();
        let mut gates = Vec::new();
        for entry in floor.iter().filter(|entry| entry.address == ip) {
            match &entry.gate {
                None => return true,
                Some(gate) => gates.extend(gate.upgrade()),
            }
        }
        gates
    };
    // Evaluated outside the floor lock: a gate reads its own configuration.
    gates.iter().any(|gate| gate.bridge_enabled())
}

#[cfg(test)]
pub(crate) struct TestFloor {
    gate: Arc<dyn BridgeGate>,
}

#[cfg(test)]
struct Always;

#[cfg(test)]
impl BridgeGate for Always {
    fn bridge_enabled(&self) -> bool {
        true
    }
}

/// Puts `address` in the floor until the returned value is dropped.
#[cfg(test)]
pub(crate) fn floor_for_test(address: IpAddr) -> TestFloor {
    let gate: Arc<dyn BridgeGate> = Arc::new(Always);
    register(address, Arc::downgrade(&gate));
    TestFloor { gate }
}

#[cfg(test)]
impl TestFloor {
    pub(crate) fn release(self) {
        drop(self.gate);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};

    struct Switch(AtomicBool);

    impl BridgeGate for Switch {
        fn bridge_enabled(&self) -> bool {
            self.0.load(Ordering::SeqCst)
        }
    }

    #[test]
    fn remote_link_bridge_floor_follows_its_gate_and_its_owner() {
        let address: IpAddr = "203.0.113.71".parse().unwrap();
        let switch = Arc::new(Switch(AtomicBool::new(false)));
        let gate: Arc<dyn BridgeGate> = switch.clone();
        register(address, Arc::downgrade(&gate));
        assert!(!is_bridge_ip(address), "a disabled bridge adds nothing");
        switch.0.store(true, Ordering::SeqCst);
        assert!(is_bridge_ip(address));
        assert!(
            is_bridge_ip("::ffff:203.0.113.71".parse().unwrap()),
            "IPv4-mapped forms match"
        );
        assert!(!is_bridge_ip("203.0.113.72".parse().unwrap()));
        drop(gate);
        drop(switch);
        assert!(
            !is_bridge_ip(address),
            "a dropped registry leaves the floor"
        );
    }

    #[test]
    fn remote_link_guacd_facing_address_is_the_local_route() {
        assert_eq!(
            guacd_facing_address("127.0.0.1:4822"),
            Some(IpAddr::V4(Ipv4Addr::LOCALHOST))
        );
        assert_eq!(guacd_facing_address("not an address"), None);
    }
}
