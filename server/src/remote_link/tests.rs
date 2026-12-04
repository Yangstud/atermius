//! Registry tests against a fake control plane: caps, `request_id`
//! repeats, ticket binding, declines, revocations, `DELETE` and listing.

use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex},
    time::Duration,
};

use tokio::sync::{broadcast, watch};
use uuid::Uuid;
use zeroize::Zeroizing;

use super::{
    DesktopSpec, Inner, LinkRegistry, OpenError, OpenRequest, Phase, TicketRole,
    frame::Side,
    limits::{
        LinkTimings, MAX_BRIDGES_GLOBAL, MAX_BRIDGES_PER_USER, MAX_LINKS_GLOBAL,
        MAX_LINKS_PER_PAIR, MAX_PAIRING_WINDOW, MAX_PENDING_PER_USER,
    },
    pump::CloseCmd,
    ticket_matches,
};
use crate::{
    remote_access::LinkDecline,
    remote_contracts::{
        AcceptingTarget, LinkOffer, Principal, RemoteAccessConfig, RevocationEvent, RouteError,
        SessionWatch, TargetRouter, Terminator,
    },
};

#[derive(Default)]
struct Recorded {
    offers: Vec<LinkOffer>,
    closed: Vec<(Uuid, String, String)>,
}

pub(crate) struct FakeRouter {
    config: Mutex<RemoteAccessConfig>,
    events: broadcast::Sender<RevocationEvent>,
    recorded: Mutex<Recorded>,
    sessions: Mutex<HashMap<String, watch::Sender<bool>>>,
    /// Devices that `resolve_target` reports as not accepting.
    off: Mutex<HashSet<String>>,
}

impl FakeRouter {
    pub(crate) fn new(event_capacity: usize) -> Arc<Self> {
        Arc::new(Self {
            config: Mutex::new(RemoteAccessConfig {
                enabled: true,
                server_desktop: true,
                max_links_per_user: 16,
            }),
            events: broadcast::channel(event_capacity).0,
            recorded: Mutex::default(),
            sessions: Mutex::default(),
            off: Mutex::default(),
        })
    }
}

fn target(user: &str, device: &str) -> AcceptingTarget {
    AcceptingTarget {
        user_id: user.into(),
        device_id: device.into(),
        instance_id: format!("instance-{device}"),
        session_id: format!("session-{device}"),
        advert_seq: 1,
        features: vec!["server_desktop".into()],
    }
}

impl TargetRouter for FakeRouter {
    fn enabled(&self) -> bool {
        self.config.lock().unwrap().enabled
    }

    fn config(&self) -> RemoteAccessConfig {
        self.config.lock().unwrap().clone()
    }

    fn resolve_target(
        &self,
        requester: &Principal,
        target_device_id: &str,
        _target_instance_id: Option<&str>,
        _terminator: Terminator,
    ) -> Result<AcceptingTarget, RouteError> {
        if target_device_id == requester.device_id {
            return Err(RouteError::Loop);
        }
        if self.off.lock().unwrap().contains(target_device_id) {
            return Err(RouteError::RemoteAccessOff);
        }
        Ok(target(&requester.user_id, target_device_id))
    }

    fn deliver_offer(&self, offer: LinkOffer) -> Result<(), RouteError> {
        self.recorded.lock().unwrap().offers.push(offer);
        Ok(())
    }

    fn revocations(&self) -> broadcast::Receiver<RevocationEvent> {
        self.events.subscribe()
    }

    fn watch_session(&self, session_id: &str) -> SessionWatch {
        let mut sessions = self.sessions.lock().unwrap();
        let sender = sessions
            .entry(session_id.to_owned())
            .or_insert_with(|| watch::channel(false).0);
        SessionWatch {
            revoked: sender.subscribe(),
            guard: Box::new(()),
        }
    }

    fn link_closed(&self, link_id: Uuid, user_id: &str, reason: &str) {
        self.recorded
            .lock()
            .unwrap()
            .closed
            .push((link_id, user_id.into(), reason.into()));
    }
}

fn principal(user: &str, device: &str) -> Principal {
    Principal {
        user_id: user.into(),
        device_id: device.into(),
        session_id: format!("session-{device}"),
    }
}

const NOW: i64 = 1_800_000_000;

fn request(
    caller: &Principal,
    target_device: &str,
    terminator: Terminator,
    request_id: Uuid,
) -> OpenRequest {
    OpenRequest {
        principal: caller.clone(),
        requester_instance_id: None,
        target: target(&caller.user_id, target_device),
        terminator,
        request_id,
        requester_ticket_expires_at: NOW + 30,
        target_ticket_expires_at: NOW + 30,
        desktop: (terminator == Terminator::Server).then(|| DesktopSpec {
            protocol: "rdp".into(),
            server_grant: Some(Zeroizing::new("g".repeat(43))),
        }),
    }
}

fn registry(router: &Arc<FakeRouter>) -> LinkRegistry {
    LinkRegistry::with_guacd(router.clone(), None, LinkTimings::default())
}

fn open(
    inner: &Inner,
    caller: &Principal,
    target_device: &str,
    terminator: Terminator,
) -> Result<Uuid, OpenError> {
    inner
        .open(
            request(caller, target_device, terminator, Uuid::new_v4()),
            NOW,
        )
        .map(|opened| opened.link_id)
}

fn close_of(inner: &Inner, link_id: Uuid) -> Option<CloseCmd> {
    *inner
        .lock()
        .active
        .get(&link_id)
        .expect("link")
        .close_tx
        .borrow()
}

#[tokio::test]
async fn remote_link_registry_enforces_pair_user_pending_and_global_caps() {
    let router = FakeRouter::new(16);
    let registry = registry(&router);
    let inner = registry.inner();
    let a = principal("u1", "A");
    for _ in 0..MAX_LINKS_PER_PAIR {
        open(inner, &a, "B", Terminator::Device).unwrap();
    }
    assert_eq!(
        open(inner, &a, "B", Terminator::Device),
        Err(OpenError::Route(RouteError::Limit)),
        "the fifth link of a pair"
    );
    // The per-pair cap counts the terminator separately.
    open(inner, &a, "B", Terminator::Server).unwrap();
    // The per-user cap comes from the configuration (16 by default).
    for index in 0..11 {
        open(inner, &a, &format!("T{index}"), Terminator::Device).unwrap();
    }
    assert_eq!(
        open(inner, &a, "T99", Terminator::Device),
        Err(OpenError::Route(RouteError::Limit)),
        "max_links_per_user"
    );
    router.config.lock().unwrap().max_links_per_user = 64;
    for index in 16..MAX_PENDING_PER_USER {
        open(inner, &a, &format!("P{index}"), Terminator::Device).unwrap();
    }
    assert_eq!(
        open(inner, &a, "P99", Terminator::Device),
        Err(OpenError::Route(RouteError::Limit)),
        "32 pending per user"
    );
    // 256 links globally: the next one is REMOTE_BUSY.
    let mut users = 1;
    while registry.stats().pending_links < MAX_LINKS_GLOBAL {
        let caller = principal(&format!("g{users}"), "G");
        for index in 0..MAX_PENDING_PER_USER {
            if registry.stats().pending_links == MAX_LINKS_GLOBAL {
                break;
            }
            open(inner, &caller, &format!("X{index}"), Terminator::Device).unwrap();
        }
        users += 1;
    }
    assert_eq!(
        open(inner, &principal("late", "L"), "M", Terminator::Device),
        Err(OpenError::Route(RouteError::Busy))
    );
}

#[tokio::test]
async fn remote_link_registry_limits_bridges_per_user_and_globally() {
    let router = FakeRouter::new(16);
    let registry = registry(&router);
    let inner = registry.inner();
    let caller = principal("u1", "C");
    for index in 0..MAX_BRIDGES_PER_USER {
        open(inner, &caller, &format!("A{index}"), Terminator::Server).unwrap();
    }
    assert_eq!(
        open(inner, &caller, "A9", Terminator::Server),
        Err(OpenError::Route(RouteError::Busy)),
        "4 bridges per user"
    );
    open(inner, &caller, "A9", Terminator::Device).unwrap();
    let mut user = 0;
    while registry.stats().server_desktop_bridges < MAX_BRIDGES_GLOBAL {
        let other = principal(&format!("b{user}"), "C");
        for index in 0..MAX_BRIDGES_PER_USER {
            open(inner, &other, &format!("A{index}"), Terminator::Server).unwrap();
        }
        user += 1;
    }
    assert_eq!(
        open(inner, &principal("late", "C"), "A0", Terminator::Server),
        Err(OpenError::Route(RouteError::Busy)),
        "32 bridges globally"
    );
}

#[tokio::test]
async fn remote_link_request_id_repeat_mints_a_new_ticket_and_retires_the_old_one() {
    let router = FakeRouter::new(16);
    let registry = registry(&router);
    let inner = registry.inner();
    let caller = principal("u1", "A");
    let request_id = Uuid::new_v4();
    let first = inner
        .open(request(&caller, "B", Terminator::Device, request_id), NOW)
        .unwrap();
    assert!(!first.repeat);
    let target_ticket = first
        .offer
        .clone()
        .expect("device links offer a target ticket");
    let deadline = *first.deadline_rx.borrow();
    tokio::time::pause();
    tokio::time::advance(Duration::from_secs(10)).await;
    let second = inner
        .open(request(&caller, "B", Terminator::Device, request_id), NOW)
        .unwrap();
    assert!(second.repeat);
    assert_eq!(second.link_id, first.link_id);
    assert_ne!(second.ticket, first.ticket);
    assert!(second.offer.is_none(), "a repeat sends no second offer");
    assert!(
        *second.deadline_rx.borrow() > deadline,
        "the pairing window restarts"
    );
    assert_eq!(registry.stats().pending_links, 1, "nothing new was created");

    let old = inner
        .consume_ticket(&first.ticket, NOW)
        .expect("old ticket record");
    let new = inner
        .consume_ticket(&second.ticket, NOW)
        .expect("new ticket record");
    let target = inner
        .consume_ticket(&target_ticket, NOW)
        .expect("target ticket record");
    assert_eq!(
        (old.role, new.role, target.role),
        (
            TicketRole::Requester,
            TicketRole::Requester,
            TicketRole::Target
        )
    );
    assert_eq!(
        target.principal.session_id, "session-B",
        "bound to the target's session"
    );
    {
        let links = inner.lock();
        let entry = links.active.get(&first.link_id).unwrap();
        assert!(
            !ticket_matches(entry, &old, Side::Requester),
            "the replaced ticket fails"
        );
        assert!(ticket_matches(entry, &new, Side::Requester));
        assert!(
            ticket_matches(entry, &target, Side::Target),
            "the target ticket survives a repeat"
        );
        assert!(
            !ticket_matches(entry, &new, Side::Target),
            "roles are not interchangeable"
        );
        assert!(!ticket_matches(entry, &target, Side::Requester));
        let mut foreign = new.clone();
        foreign.principal = principal("u2", "A");
        assert!(!ticket_matches(entry, &foreign, Side::Requester));
        let mut other_session = new.clone();
        other_session.principal.session_id = "another".into();
        assert!(!ticket_matches(entry, &other_session, Side::Requester));
    }
    assert!(
        inner.consume_ticket(&second.ticket, NOW).is_none(),
        "one use"
    );

    // Repeats never push the window past 60 s from creation.
    for _ in 0..3 {
        tokio::time::advance(Duration::from_secs(15)).await;
        let repeat = inner
            .open(request(&caller, "B", Terminator::Device, request_id), NOW)
            .unwrap();
        assert_eq!(repeat.link_id, first.link_id);
        let created = inner.lock().active.get(&first.link_id).unwrap().created;
        assert!(*repeat.deadline_rx.borrow() <= created + MAX_PAIRING_WINDOW);
    }
    let created = inner.lock().active.get(&first.link_id).unwrap().created;
    assert_eq!(*first.deadline_rx.borrow(), created + MAX_PAIRING_WINDOW);

    // A repeat aimed elsewhere or for another terminator is malformed.
    assert_eq!(
        inner
            .open(request(&caller, "C", Terminator::Device, request_id), NOW)
            .err(),
        Some(OpenError::InvalidRequest)
    );
    assert_eq!(
        inner
            .open(request(&caller, "B", Terminator::Server, request_id), NOW)
            .err(),
        Some(OpenError::InvalidRequest)
    );
    // Another login session of the same device does not get the link.
    let mut other = caller.clone();
    other.session_id = "another".into();
    assert_eq!(
        inner
            .open(request(&other, "B", Terminator::Device, request_id), NOW)
            .err(),
        Some(OpenError::PendingGone)
    );
    // After the requester connected, or after the link is gone: 409.
    if let Phase::Pending {
        requester_arrived, ..
    } = &mut inner.lock().active.get_mut(&first.link_id).unwrap().phase
    {
        *requester_arrived = true;
    }
    assert_eq!(
        inner
            .open(request(&caller, "B", Terminator::Device, request_id), NOW)
            .err(),
        Some(OpenError::PendingGone)
    );
    inner.lock().active.remove(&first.link_id);
    assert_eq!(
        inner
            .open(request(&caller, "B", Terminator::Device, request_id), NOW)
            .err(),
        Some(OpenError::PendingGone)
    );
    // Another user's identical request_id is independent.
    let other_user = principal("u2", "A");
    assert!(
        !inner
            .open(
                request(&other_user, "B", Terminator::Device, request_id),
                NOW
            )
            .unwrap()
            .repeat
    );
}

#[tokio::test]
async fn remote_link_desktop_links_wait_for_the_browser_before_offering() {
    let router = FakeRouter::new(16);
    let registry = registry(&router);
    let inner = registry.inner();
    let caller = principal("u1", "C");
    let opened = inner
        .open(
            request(&caller, "A", Terminator::Server, Uuid::new_v4()),
            NOW,
        )
        .unwrap();
    assert!(opened.offer.is_none());
    let ticket = inner.consume_ticket(&opened.ticket, NOW).unwrap();
    assert_eq!(ticket.role, TicketRole::Desktop);
    let arrival = inner
        .desktop_arrived(&ticket, NOW, NOW + 30)
        .unwrap_or_else(|_| panic!("arrives"));
    assert_eq!(arrival.server_grant.as_str(), "g".repeat(43));
    assert_eq!(arrival.protocol, "rdp");
    let target_ticket = inner.consume_ticket(&arrival.target_ticket, NOW).unwrap();
    assert_eq!(target_ticket.role, TicketRole::Target);
    assert_eq!(target_ticket.principal, principal("u1", "A"));
    // A second browser with a copy of the ticket record is a duplicate.
    assert_eq!(
        inner
            .desktop_arrived(&ticket, NOW, NOW + 30)
            .err()
            .map(|spec| spec.code),
        Some(4409)
    );
    // The grant is handed out once; nothing keeps it.
    assert!(
        inner
            .lock()
            .active
            .get(&opened.link_id)
            .unwrap()
            .desktop
            .as_ref()
            .unwrap()
            .server_grant
            .is_none()
    );
    // A link ticket is no desktop ticket.
    let link = inner
        .open(
            request(&caller, "B", Terminator::Device, Uuid::new_v4()),
            NOW,
        )
        .unwrap();
    let link_ticket = inner.consume_ticket(&link.ticket, NOW).unwrap();
    assert_eq!(
        inner
            .desktop_arrived(&link_ticket, NOW, NOW + 30)
            .err()
            .map(|spec| spec.code),
        Some(4401)
    );
}

#[tokio::test]
async fn remote_link_decline_closes_the_requester_with_4403_once() {
    let router = FakeRouter::new(16);
    let registry = registry(&router);
    let inner = registry.inner();
    let link = open(inner, &principal("u1", "A"), "B", Terminator::Device).unwrap();
    for wrong in [
        LinkDecline {
            link_id: link,
            user_id: "u2".into(),
            target_device_id: "B".into(),
            code: "PEER_DENIED",
        },
        LinkDecline {
            link_id: link,
            user_id: "u1".into(),
            target_device_id: "Z".into(),
            code: "PEER_DENIED",
        },
    ] {
        registry.declined(wrong);
        assert_eq!(close_of(inner, link), None);
    }
    registry.declined(LinkDecline {
        link_id: link,
        user_id: "u1".into(),
        target_device_id: "B".into(),
        code: "DEVICE_LOCKED",
    });
    let cmd = close_of(inner, link).unwrap();
    assert_eq!(
        cmd.requester.map(|spec| (spec.code, spec.reason)),
        Some((4403, "DEVICE_LOCKED"))
    );
    assert_eq!(cmd.reason, "DECLINED");
    registry.declined(LinkDecline {
        link_id: link,
        user_id: "u1".into(),
        target_device_id: "B".into(),
        code: "LIMIT",
    });
    assert_eq!(
        close_of(inner, link).unwrap().requester.unwrap().reason,
        "DEVICE_LOCKED"
    );
}

async fn closes_within_a_second(inner: &Inner, link: Uuid) -> CloseCmd {
    let mut close = inner.lock().active.get(&link).unwrap().close_tx.subscribe();
    tokio::time::timeout(Duration::from_secs(1), close.wait_for(Option::is_some))
        .await
        .expect("closed within 1 s")
        .unwrap()
        .unwrap()
}

#[tokio::test]
async fn remote_link_revocation_events_close_the_affected_links_within_a_second() {
    let router = FakeRouter::new(16);
    let registry = registry(&router);
    let inner = registry.inner();
    let a_to_b = open(inner, &principal("u1", "A"), "B", Terminator::Device).unwrap();
    let c_to_b = open(inner, &principal("u1", "C"), "B", Terminator::Server).unwrap();
    let a_to_d = open(inner, &principal("u1", "A"), "D", Terminator::Device).unwrap();
    let e_to_f = open(inner, &principal("u1", "E"), "F", Terminator::Device).unwrap();
    let foreign = open(inner, &principal("u2", "X"), "Y", Terminator::Device).unwrap();

    // Remote Access off or locked on B: every link to B.
    router
        .events
        .send(RevocationEvent::TargetDisabled {
            user_id: "u1".into(),
            device_id: "B".into(),
        })
        .unwrap();
    for link in [a_to_b, c_to_b] {
        let cmd = closes_within_a_second(inner, link).await;
        assert_eq!(cmd, CloseCmd::both(4403, "REMOTE_ACCESS_OFF"));
    }
    tokio::task::yield_now().await;
    for link in [a_to_d, e_to_f, foreign] {
        assert_eq!(close_of(inner, link), None);
    }

    // A revoked requester: 4403 for it, 4404 for the peer.
    router
        .events
        .send(RevocationEvent::DeviceRevoked {
            user_id: "u1".into(),
            device_id: "A".into(),
        })
        .unwrap();
    let cmd = closes_within_a_second(inner, a_to_d).await;
    assert_eq!(cmd.requester.unwrap().code, 4403);
    assert_eq!(cmd.target.unwrap().code, 4404);

    // A signed-out target session.
    router
        .events
        .send(RevocationEvent::SessionInvalid {
            session_id: "session-F".into(),
        })
        .unwrap();
    assert_eq!(
        closes_within_a_second(inner, e_to_f).await,
        CloseCmd::both(4401, "SESSION_INVALID")
    );
    assert_eq!(close_of(inner, foreign), None);

    router
        .events
        .send(RevocationEvent::AccountClosed {
            user_id: "u2".into(),
        })
        .unwrap();
    assert_eq!(
        closes_within_a_second(inner, foreign).await,
        CloseCmd::both(4403, "ACCOUNT_CLOSED")
    );

    let late = open(inner, &principal("u3", "M"), "N", Terminator::Device).unwrap();
    router.events.send(RevocationEvent::Shutdown).unwrap();
    assert_eq!(
        closes_within_a_second(inner, late)
            .await
            .requester
            .unwrap()
            .code,
        1001
    );
}

#[tokio::test]
async fn remote_link_lagged_revocations_recheck_every_target() {
    let router = FakeRouter::new(2);
    let registry = registry(&router);
    let inner = registry.inner();
    let to_off = open(inner, &principal("u1", "A"), "B", Terminator::Device).unwrap();
    let to_on = open(inner, &principal("u1", "A"), "C", Terminator::Device).unwrap();
    router.off.lock().unwrap().insert("B".into());
    // Overflow the event buffer before the registry reads it.
    for index in 0..8 {
        let _ = router.events.send(RevocationEvent::SessionInvalid {
            session_id: format!("unrelated-{index}"),
        });
    }
    assert_eq!(
        closes_within_a_second(inner, to_off).await,
        CloseCmd::both(4403, "REMOTE_ACCESS_OFF")
    );
    assert_eq!(close_of(inner, to_on), None);
}

#[tokio::test]
async fn remote_link_delete_and_list_are_scoped_to_participants() {
    let router = FakeRouter::new(16);
    let registry = registry(&router);
    let inner = registry.inner();
    let requester = principal("u1", "A");
    let link = open(inner, &requester, "B", Terminator::Device).unwrap();

    let listed = inner.list(&requester);
    assert_eq!(listed.len(), 1);
    assert_eq!(listed[0]["role"], "requester");
    assert_eq!(listed[0]["peer_device_id"], "B");
    assert_eq!(listed[0]["state"], "pending");
    assert_eq!(listed[0]["terminator"], "device");
    assert_eq!(listed[0]["channels_open"], 0);
    let target_view = inner.list(&principal("u1", "B"));
    assert_eq!(target_view[0]["role"], "target");
    assert_eq!(target_view[0]["peer_device_id"], "A");
    assert!(
        inner.list(&principal("u1", "C")).is_empty(),
        "a bystander device"
    );
    assert!(
        inner.list(&principal("u2", "A")).is_empty(),
        "another account"
    );

    assert!(
        !inner.delete(&principal("u2", "A"), link),
        "another account"
    );
    assert!(
        !inner.delete(&principal("u1", "C"), link),
        "a bystander device"
    );
    assert!(!inner.delete(&requester, Uuid::new_v4()), "unknown link");
    assert_eq!(close_of(inner, link), None);
    assert!(
        inner.delete(&principal("u1", "B"), link),
        "the target may close it"
    );
    assert_eq!(close_of(inner, link), Some(CloseCmd::both(4410, "DELETED")));
    assert!(
        inner.list(&requester).is_empty(),
        "closing links are not listed"
    );
}
