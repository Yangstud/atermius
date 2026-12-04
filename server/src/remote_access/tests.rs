//! Unit tests of the remote-access hub and the authenticated control loop.
//! The loop runs over an in-memory socket, so heartbeat and debounce tests
//! use tokio's paused clock without any database.

use std::{
    pin::Pin,
    sync::{Arc, Mutex},
    task::{Context, Poll},
    time::Duration,
};

use axum::extract::ws::Message;
use futures_util::{Sink, Stream};
use serde_json::{Value, json};
use tokio::sync::mpsc;
use uuid::Uuid;

use super::{
    advert::Advert,
    control::{self, LoopContext},
    registry::{
        Admission, AdmitError, CloseReason, DeviceInfo, LinkDecline, Registered, RemoteHub, Roles,
        StoredAdvert,
    },
    state::tests::entry,
};
use crate::remote_contracts::{
    LinkOffer, OfferRequester, Principal, RemoteAccessConfig, RequesterKind, RevocationEvent,
    RouteError, TargetRouter, Terminator,
};

const ORIGIN: &str = "https://app.example.test";

fn enabled() -> RemoteAccessConfig {
    RemoteAccessConfig {
        enabled: true,
        ..RemoteAccessConfig::default()
    }
}

fn hub() -> Arc<RemoteHub> {
    let hub = RemoteHub::new(enabled());
    hub.attach_without_database(Some(ORIGIN.to_owned()), false);
    Arc::new(hub)
}

fn principal(user: &str, device: &str) -> Principal {
    Principal {
        user_id: user.to_owned(),
        device_id: device.to_owned(),
        session_id: format!("session-{device}"),
    }
}

fn advert(
    user: &str,
    device: &str,
    seq: i64,
    remote_access: bool,
    locked: bool,
    session_sync: bool,
) -> StoredAdvert {
    let advert = Advert {
        format: "atermius-remote-advert-v1".into(),
        account_id: user.into(),
        device_id: device.into(),
        seq,
        issued_at: "2026-12-04T10:00:00Z".into(),
        remote_access,
        locked,
        session_sync,
        pin_required: false,
        pin_locked: false,
        features: vec!["attach_terminal".into(), "egress".into()],
        device_name: format!("{device} name"),
        platform: "linux".into(),
        app_version: "1.0.0".into(),
    };
    let json = serde_jcs::to_string(&advert).unwrap();
    StoredAdvert {
        advert,
        json,
        signature: "signature".into(),
    }
}

fn admission(
    user: &str,
    device: &str,
    instance: &str,
    primary: bool,
    target: bool,
    stored: Option<StoredAdvert>,
) -> Admission {
    Admission {
        principal: principal(user, device),
        instance_id: instance.to_owned(),
        primary,
        roles: Roles {
            target,
            requester: !target,
        },
        info: DeviceInfo {
            enrollment_name: format!("{device} enrollment"),
            advert: stored,
            ..DeviceInfo::default()
        },
    }
}

/// An in-memory WebSocket for the control loop.
struct MemorySocket {
    incoming: mpsc::UnboundedReceiver<Message>,
    outgoing: mpsc::UnboundedSender<Message>,
}

struct ClientEnd {
    to_server: mpsc::UnboundedSender<Message>,
    from_server: mpsc::UnboundedReceiver<Message>,
}

fn socket_pair() -> (MemorySocket, ClientEnd) {
    let (to_server, incoming) = mpsc::unbounded_channel();
    let (outgoing, from_server) = mpsc::unbounded_channel();
    (
        MemorySocket { incoming, outgoing },
        ClientEnd {
            to_server,
            from_server,
        },
    )
}

impl Stream for MemorySocket {
    type Item = Result<Message, axum::Error>;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        self.incoming.poll_recv(cx).map(|message| message.map(Ok))
    }
}

impl Sink<Message> for MemorySocket {
    type Error = axum::Error;

    fn poll_ready(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<Result<(), Self::Error>> {
        Poll::Ready(Ok(()))
    }

    fn start_send(self: Pin<&mut Self>, item: Message) -> Result<(), Self::Error> {
        self.outgoing
            .send(item)
            .map_err(|_| axum::Error::new("closed"))
    }

    fn poll_flush(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<Result<(), Self::Error>> {
        Poll::Ready(Ok(()))
    }

    fn poll_close(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<Result<(), Self::Error>> {
        Poll::Ready(Ok(()))
    }
}

fn spawn_loop(
    hub: &Arc<RemoteHub>,
    registered: Registered,
    who: &Principal,
) -> (ClientEnd, tokio::task::JoinHandle<Option<CloseReason>>) {
    let (socket, client) = socket_pair();
    let session = hub.watch_session(&who.session_id);
    let context = LoopContext {
        state: None,
        hub: hub.clone(),
        principal: who.clone(),
        connection_id: registered.connection_id,
    };
    (
        client,
        tokio::spawn(control::run(socket, context, registered, session)),
    )
}

/// Answers Pings like a live client and forwards text frames.
fn live_client(mut client: ClientEnd) -> mpsc::UnboundedReceiver<Value> {
    let (frames, received) = mpsc::unbounded_channel();
    tokio::spawn(async move {
        while let Some(message) = client.from_server.recv().await {
            match message {
                Message::Ping(payload) => {
                    let _ = client.to_server.send(Message::Pong(payload));
                }
                Message::Text(text) => {
                    let _ = frames.send(serde_json::from_str::<Value>(&text).unwrap());
                }
                Message::Close(_) => break,
                _ => {}
            }
        }
    });
    received
}

async fn next_close(client: &mut ClientEnd) -> u16 {
    loop {
        match client.from_server.recv().await {
            Some(Message::Close(Some(frame))) => return frame.code,
            Some(_) => continue,
            None => panic!("socket ended without a close frame"),
        }
    }
}

fn text(value: Value) -> Message {
    Message::Text(value.to_string().into())
}

#[tokio::test(start_paused = true)]
async fn remote_access_heartbeat_timeout_marks_offline_and_notifies_subscribers() {
    let hub = hub();
    let a = principal("user-u", "device-a");
    let b = principal("user-u", "device-b");
    let target = hub
        .register(admission(
            "user-u",
            "device-a",
            "inst-a",
            true,
            true,
            Some(advert("user-u", "device-a", 3, true, false, false)),
        ))
        .unwrap();
    let observer = hub
        .register(admission(
            "user-u", "device-b", "inst-b", false, false, None,
        ))
        .unwrap();
    hub.subscribe(observer.connection_id, true).unwrap();
    let started = tokio::time::Instant::now();
    let (mut silent, target_task) = spawn_loop(&hub, target, &a);
    let (observer_client, _observer_task) = spawn_loop(&hub, observer, &b);
    let mut observed = live_client(observer_client);

    let online = observed.recv().await.unwrap();
    assert_eq!(online["type"], "device.changed");
    assert_eq!(online["device"]["device_id"], "device-a");
    assert_eq!(online["device"]["online"], true);
    assert_eq!(online["device"]["self"], false);

    // The silent target answers no Ping: idle close at 100 s with 4408.
    assert_eq!(next_close(&mut silent).await, 4408);
    let closed_after = started.elapsed();
    assert!(closed_after >= Duration::from_secs(100), "{closed_after:?}");
    assert!(closed_after < Duration::from_secs(101), "{closed_after:?}");
    assert_eq!(target_task.await.unwrap(), Some(CloseReason::TIMEOUT));

    let offline = observed.recv().await.unwrap();
    assert_eq!(offline["type"], "device.changed");
    assert_eq!(offline["device"]["online"], false);
    assert_eq!(offline["device"]["instances"], json!([]));
    assert!(offline["device"]["last_online_at"].is_string());
    let notified_after = started.elapsed();
    assert!(
        notified_after <= closed_after + Duration::from_millis(300),
        "{notified_after:?}"
    );
    let live = hub.live_devices("user-u");
    assert!(!live["device-a"].online);
    // The observer answered every Ping and is still connected.
    assert_eq!(hub.stats().control_connections, 1);
}

#[tokio::test(start_paused = true)]
async fn remote_access_inbound_rate_closes_with_4429() {
    let hub = hub();
    let a = principal("user-u", "device-a");
    let registered = hub
        .register(admission(
            "user-u", "device-a", "inst-a", false, false, None,
        ))
        .unwrap();
    let (mut client, task) = spawn_loop(&hub, registered, &a);
    for _ in 0..61 {
        let frame = json!({"type": "unsubscribe", "id": Uuid::new_v4(), "topics": ["devices"]});
        client.to_server.send(text(frame)).unwrap();
    }
    assert_eq!(next_close(&mut client).await, 4429);
    assert_eq!(task.await.unwrap(), Some(CloseReason::RATE_LIMITED));
}

#[tokio::test(start_paused = true)]
async fn remote_access_control_frames_need_ids_and_known_schemas() {
    let hub = hub();
    let a = principal("user-u", "device-a");
    let registered = hub
        .register(admission(
            "user-u", "device-a", "inst-a", false, false, None,
        ))
        .unwrap();
    let (mut client, _task) = spawn_loop(&hub, registered, &a);
    client
        .to_server
        .send(text(json!({"type": "future.frame", "id": Uuid::new_v4()})))
        .unwrap();
    let Some(Message::Text(reply)) = client.from_server.recv().await else {
        panic!("expected an error frame");
    };
    let reply: Value = serde_json::from_str(&reply).unwrap();
    assert_eq!(
        reply["code"], "PROTOCOL_ERROR",
        "unknown types are answered, not fatal"
    );
    client
        .to_server
        .send(text(json!({"type": "subscribe", "topics": ["devices"]})))
        .unwrap();
    assert_eq!(
        next_close(&mut client).await,
        4400,
        "a missing id is a protocol error"
    );

    let registered = hub
        .register(admission(
            "user-u", "device-a", "inst-c", false, false, None,
        ))
        .unwrap();
    let (mut client, _task) = spawn_loop(&hub, registered, &a);
    client
        .to_server
        .send(Message::Binary(vec![1, 2, 3].into()))
        .unwrap();
    assert_eq!(
        next_close(&mut client).await,
        4400,
        "binary frames are refused"
    );

    // A requester-only socket cannot advertise or report state.
    let registered = hub
        .register(admission(
            "user-u", "device-a", "inst-d", false, false, None,
        ))
        .unwrap();
    let (client, _task) = spawn_loop(&hub, registered, &a);
    let to_server = client.to_server.clone();
    let mut frames = live_client(client);
    let id = Uuid::new_v4();
    to_server
        .send(text(json!({"type": "state.clear", "id": id})))
        .unwrap();
    assert_eq!(frames.recv().await.unwrap()["code"], "NOT_TARGET");
    to_server
        .send(text(
            json!({"type": "advertise", "id": id, "advert": {}, "signature": "x"}),
        ))
        .unwrap();
    assert_eq!(frames.recv().await.unwrap()["code"], "NOT_TARGET");
}

#[tokio::test]
async fn remote_access_accepting_requires_an_advert_on_the_current_connection() {
    let hub = hub();
    let requester = principal("user-u", "device-c");
    let mut revocations = hub.revocations();
    // A stored advert (from the database) alone does not make A accepting.
    let first = hub
        .register(admission(
            "user-u",
            "device-a",
            "inst-a",
            true,
            true,
            Some(advert("user-u", "device-a", 5, true, false, false)),
        ))
        .unwrap();
    assert!(!hub.is_accepting("device-a"));
    assert_eq!(
        hub.resolve_target(&requester, "device-a", None, Terminator::Device),
        Err(RouteError::RemoteAccessOff)
    );
    hub.accept_advert(
        first.connection_id,
        advert("user-u", "device-a", 6, true, false, false),
    );
    assert!(hub.is_accepting("device-a"));
    let resolved = hub
        .resolve_target(&requester, "device-a", None, Terminator::Device)
        .unwrap();
    assert_eq!(resolved.instance_id, "inst-a");
    assert_eq!(resolved.advert_seq, 6);
    assert_eq!(resolved.user_id, "user-u");

    // Reconnect: not accepting until an advert arrives on the new socket.
    drop(first);
    let second = hub
        .register(admission("user-u", "device-a", "inst-a", true, true, None))
        .unwrap();
    assert!(!hub.is_accepting("device-a"));
    assert_eq!(
        hub.resolve_target(&requester, "device-a", None, Terminator::Device),
        Err(RouteError::RemoteAccessOff)
    );
    // A stale (equal) seq on the new connection changes nothing.
    hub.accept_advert(
        second.connection_id,
        advert("user-u", "device-a", 6, true, false, false),
    );
    assert!(!hub.is_accepting("device-a"));
    hub.accept_advert(
        second.connection_id,
        advert("user-u", "device-a", 7, true, false, false),
    );
    assert!(hub.is_accepting("device-a"));

    // locked:true is not accepting and is broadcast as TargetDisabled.
    hub.accept_advert(
        second.connection_id,
        advert("user-u", "device-a", 8, true, true, false),
    );
    assert!(!hub.is_accepting("device-a"));
    assert_eq!(
        revocations.recv().await.unwrap(),
        RevocationEvent::TargetDisabled {
            user_id: "user-u".into(),
            device_id: "device-a".into()
        }
    );
    assert_eq!(
        hub.resolve_target(&requester, "device-a", None, Terminator::Device),
        Err(RouteError::RemoteAccessOff)
    );
    hub.accept_advert(
        second.connection_id,
        advert("user-u", "device-a", 9, false, false, false),
    );
    assert!(matches!(
        revocations.recv().await.unwrap(),
        RevocationEvent::TargetDisabled { .. }
    ));
    hub.accept_advert(
        second.connection_id,
        advert("user-u", "device-a", 10, true, false, false),
    );
    assert!(hub.is_accepting("device-a"));

    // A secondary instance of the same device can never advertise.
    let secondary = hub
        .register(admission("user-u", "device-a", "inst-s", false, true, None))
        .unwrap();
    assert_eq!(
        hub.connection_flags(secondary.connection_id)
            .map(|(_, primary)| primary),
        Some(false)
    );
    assert_eq!(
        hub.connection_flags(second.connection_id)
            .map(|(_, primary)| primary),
        Some(true)
    );
}

#[tokio::test]
async fn remote_access_resolve_target_is_uniform_for_foreign_and_unknown_devices() {
    let hub = hub();
    let target = hub
        .register(admission("user-u", "device-a", "inst-a", true, true, None))
        .unwrap();
    hub.accept_advert(
        target.connection_id,
        advert("user-u", "device-a", 1, true, false, false),
    );
    let foreign = principal("user-x", "device-x");
    let foreign_result = hub.resolve_target(&foreign, "device-a", None, Terminator::Device);
    let unknown_result = hub.resolve_target(
        &foreign,
        &Uuid::new_v4().to_string(),
        None,
        Terminator::Device,
    );
    assert_eq!(foreign_result, Err(RouteError::NotFound));
    assert_eq!(unknown_result, Err(RouteError::NotFound));
    assert_eq!(
        RouteError::NotFound.status(),
        axum::http::StatusCode::NOT_FOUND
    );
    assert_eq!(RouteError::NotFound.code(), "REMOTE_DEVICE_NOT_FOUND");
    assert!(
        hub.live_devices("user-x").is_empty(),
        "no foreign state is visible"
    );

    let own = principal("user-u", "device-c");
    assert_eq!(
        hub.resolve_target(
            &principal("user-u", "device-a"),
            "device-a",
            None,
            Terminator::Device
        ),
        Err(RouteError::Loop)
    );
    assert_eq!(
        hub.resolve_target(&own, "device-a", Some("inst-gone"), Terminator::Device),
        Err(RouteError::InstanceGone)
    );
    assert_eq!(
        hub.resolve_target(&own, "device-a", None, Terminator::Server),
        Err(RouteError::FeatureMissing)
    );
    assert_eq!(
        hub.resolve_target(&own, "device-a", Some("inst-a"), Terminator::Device)
            .map(|target| target.instance_id),
        Ok("inst-a".to_owned())
    );
    drop(target);
    assert_eq!(
        hub.resolve_target(&own, "device-a", None, Terminator::Device),
        Err(RouteError::Offline),
        "a known device of the same user that went away is offline"
    );
    assert_eq!(
        hub.resolve_target(&foreign, "device-a", None, Terminator::Device),
        Err(RouteError::NotFound),
        "offline foreign devices stay uniform"
    );
    hub.set_config(RemoteAccessConfig::default());
    assert_eq!(
        hub.resolve_target(&own, "device-a", None, Terminator::Device),
        Err(RouteError::Disabled)
    );
}

fn offer(link_id: Uuid, user: &str, target_device: &str, instance: &str) -> LinkOffer {
    LinkOffer {
        link_id,
        requester: OfferRequester {
            device_id: "device-c".into(),
            instance_id: Some("inst-c".into()),
            kind: RequesterKind::Device,
        },
        terminator: Terminator::Device,
        target: crate::remote_contracts::AcceptingTarget {
            user_id: user.into(),
            device_id: target_device.into(),
            instance_id: instance.into(),
            session_id: format!("session-{target_device}"),
            advert_seq: 1,
            features: vec![],
        },
        target_ticket: "T".repeat(43),
        expires_at: 1_796_378_400,
    }
}

#[tokio::test]
async fn remote_access_link_offers_reach_the_target_and_declines_reach_the_data_plane() {
    let hub = hub();
    let mut target = hub
        .register(admission("user-u", "device-a", "inst-a", true, true, None))
        .unwrap();
    let mut requester = hub
        .register(admission(
            "user-u", "device-c", "inst-c", false, false, None,
        ))
        .unwrap();
    let declines: Arc<Mutex<Vec<LinkDecline>>> = Arc::default();
    let sink = declines.clone();
    hub.set_link_decline_handler(move |decline| sink.lock().unwrap().push(decline));

    let link_id = Uuid::new_v4();
    assert_eq!(
        hub.deliver_offer(offer(link_id, "user-u", "device-a", "inst-a")),
        Err(RouteError::RemoteAccessOff),
        "no offer before an advert on the current connection"
    );
    hub.accept_advert(
        target.connection_id,
        advert("user-u", "device-a", 1, true, false, false),
    );
    hub.deliver_offer(offer(link_id, "user-u", "device-a", "inst-a"))
        .unwrap();
    let frame: Value = serde_json::from_str(&target.outbound.recv().await.unwrap()).unwrap();
    assert_eq!(
        frame,
        json!({
            "type": "link.offer",
            "link_id": link_id,
            "ticket": "T".repeat(43),
            "requester": {"device_id": "device-c", "instance_id": "inst-c", "kind": "device"},
            "terminator": "device",
            "expires_at": "2026-12-04T10:00:00Z",
        })
    );
    assert_eq!(
        hub.deliver_offer(offer(Uuid::new_v4(), "user-u", "device-a", "inst-missing")),
        Err(RouteError::Offline)
    );
    assert_eq!(
        hub.deliver_offer(offer(Uuid::new_v4(), "user-x", "device-a", "inst-a")),
        Err(RouteError::Offline),
        "an offer is only queued for a socket of the link's user"
    );

    // Only the device the offer went to can decline it.
    hub.decline(requester.connection_id, link_id, "PEER_DENIED");
    assert!(declines.lock().unwrap().is_empty());
    hub.decline(target.connection_id, link_id, "PEER_DENIED");
    assert_eq!(
        declines.lock().unwrap().as_slice(),
        &[LinkDecline {
            link_id,
            user_id: "user-u".into(),
            target_device_id: "device-a".into(),
            code: "PEER_DENIED"
        }]
    );
    hub.decline(target.connection_id, link_id, "PEER_DENIED");
    assert_eq!(
        declines.lock().unwrap().len(),
        1,
        "a decline is forwarded once"
    );

    // link.closed goes to both participants, only for the right user.
    let second = Uuid::new_v4();
    hub.deliver_offer(offer(second, "user-u", "device-a", "inst-a"))
        .unwrap();
    let _ = target.outbound.recv().await.unwrap();
    hub.link_closed(second, "user-x", "LINK_CLOSED");
    assert!(target.outbound.try_recv().is_err());
    hub.link_closed(second, "user-u", "PEER_DENIED");
    for outbound in [&mut target.outbound, &mut requester.outbound] {
        let closed: Value = serde_json::from_str(&outbound.recv().await.unwrap()).unwrap();
        assert_eq!(
            closed,
            json!({"type": "link.closed", "link_id": second, "code": "PEER_DENIED"})
        );
    }
}

#[tokio::test]
async fn remote_access_control_caps_per_device_per_user_and_global() {
    let hub = hub();
    let mut held = Vec::new();
    for index in 0..8 {
        held.push(
            hub.register(admission(
                "user-u",
                "device-a",
                &format!("inst-{index}"),
                false,
                false,
                None,
            ))
            .unwrap(),
        );
    }
    assert_eq!(
        hub.register(admission(
            "user-u", "device-a", "inst-9", false, false, None
        ))
        .err(),
        Some(AdmitError::DeviceLimit)
    );
    // Replacing an existing instance does not count twice.
    let mut replaced = held.remove(0);
    held.push(
        hub.register(admission(
            "user-u", "device-a", "inst-0", false, false, None,
        ))
        .unwrap(),
    );
    replaced.close.changed().await.unwrap();
    assert_eq!(*replaced.close.borrow(), Some(CloseReason::REPLACED));
    drop(replaced);
    assert_eq!(hub.stats().control_connections, 8);

    for device in 0..3 {
        for index in 0..8 {
            held.push(
                hub.register(admission(
                    "user-u",
                    &format!("device-{device}"),
                    &format!("inst-{index}"),
                    false,
                    false,
                    None,
                ))
                .unwrap(),
            );
        }
    }
    assert_eq!(hub.stats().control_connections, 32);
    assert_eq!(
        hub.register(admission(
            "user-u", "device-z", "inst-z", false, false, None
        ))
        .err(),
        Some(AdmitError::UserLimit)
    );
    hub.register(admission(
        "user-v", "device-v", "inst-v", false, false, None,
    ))
    .expect("another user is unaffected");

    let small = RemoteHub::with_control_capacity(enabled(), 2);
    small.attach_without_database(Some(ORIGIN.into()), false);
    let _one = small
        .register(admission("u1", "d1", "i1", false, false, None))
        .unwrap();
    let _two = small
        .register(admission("u2", "d2", "i2", false, false, None))
        .unwrap();
    assert_eq!(
        small
            .register(admission("u3", "d3", "i3", false, false, None))
            .err(),
        Some(AdmitError::GlobalLimit)
    );
}

#[tokio::test(start_paused = true)]
async fn remote_access_device_changed_never_reaches_another_user() {
    let hub = hub();
    let mut same_user = hub
        .register(admission(
            "user-u", "device-b", "inst-b", false, false, None,
        ))
        .unwrap();
    let mut other_user = hub
        .register(admission(
            "user-x", "device-x", "inst-x", false, false, None,
        ))
        .unwrap();
    let mut unsubscribed = hub
        .register(admission(
            "user-u", "device-c", "inst-c", false, false, None,
        ))
        .unwrap();
    hub.subscribe(same_user.connection_id, true).unwrap();
    hub.subscribe(other_user.connection_id, true).unwrap();
    let target = hub
        .register(admission(
            "user-u",
            "device-a",
            "inst-a",
            true,
            true,
            Some(advert("user-u", "device-a", 1, true, false, true)),
        ))
        .unwrap();
    hub.accept_advert(
        target.connection_id,
        advert("user-u", "device-a", 2, true, false, true),
    );
    tokio::time::sleep(Duration::from_millis(300)).await;
    let frame: Value = serde_json::from_str(&same_user.outbound.try_recv().unwrap()).unwrap();
    assert_eq!(frame["type"], "device.changed");
    assert_eq!(frame["device"]["accepting"], true);
    assert_eq!(frame["device"]["advert"]["seq"], 2);
    assert!(
        same_user.outbound.try_recv().is_err(),
        "changes within 250 ms are coalesced"
    );
    assert!(other_user.outbound.try_recv().is_err());
    assert!(unsubscribed.outbound.try_recv().is_err());

    // State updates fan out the same way, with label_ct passed through.
    hub.apply_state(
        target.connection_id,
        super::state::StateOp::Snapshot(vec![entry(1)]),
    )
    .unwrap();
    tokio::time::sleep(Duration::from_millis(300)).await;
    let frame: Value = serde_json::from_str(&same_user.outbound.try_recv().unwrap()).unwrap();
    assert_eq!(
        frame["device"]["sessions"][0]["label_ct"],
        json!("A".repeat(64))
    );
    assert_eq!(frame["device"]["sessions"][0]["instance_id"], "inst-a");
    assert!(other_user.outbound.try_recv().is_err());

    // At most 16 subscribed sockets per user.
    let mut extra = Vec::new();
    for index in 0..15 {
        let registered = hub
            .register(admission(
                "user-u",
                &format!("device-s{index}"),
                "inst",
                false,
                false,
                None,
            ))
            .unwrap();
        hub.subscribe(registered.connection_id, true).unwrap();
        extra.push(registered);
    }
    let last = hub
        .register(admission(
            "user-u",
            "device-s99",
            "inst",
            false,
            false,
            None,
        ))
        .unwrap();
    assert_eq!(hub.subscribe(last.connection_id, true), Err("LIMIT"));
}

#[tokio::test]
async fn remote_access_state_requires_session_sync_and_respects_limits() {
    let hub = hub();
    let target = hub
        .register(admission("user-u", "device-a", "inst-a", true, true, None))
        .unwrap();
    let snapshot = || super::state::StateOp::Snapshot(vec![entry(1)]);
    hub.accept_advert(
        target.connection_id,
        advert("user-u", "device-a", 1, true, false, false),
    );
    assert_eq!(
        hub.apply_state(target.connection_id, snapshot()),
        Err("SESSION_SYNC_OFF")
    );
    assert_eq!(
        hub.apply_state(target.connection_id, super::state::StateOp::Clear),
        Ok(())
    );
    hub.accept_advert(
        target.connection_id,
        advert("user-u", "device-a", 2, true, false, true),
    );
    hub.apply_state(target.connection_id, snapshot()).unwrap();
    assert_eq!(hub.live_devices("user-u")["device-a"].sessions.len(), 1);
    // Turning Session Sync off drops the reported sessions at once.
    hub.accept_advert(
        target.connection_id,
        advert("user-u", "device-a", 3, true, false, false),
    );
    assert!(hub.live_devices("user-u")["device-a"].sessions.is_empty());
    // Device-wide cap of 128 across instances.
    hub.accept_advert(
        target.connection_id,
        advert("user-u", "device-a", 4, true, false, true),
    );
    let second = hub
        .register(admission("user-u", "device-a", "inst-b", false, true, None))
        .unwrap();
    let third = hub
        .register(admission("user-u", "device-a", "inst-c", false, true, None))
        .unwrap();
    let batch =
        |offset: usize| super::state::StateOp::Snapshot((offset..offset + 64).map(entry).collect());
    hub.apply_state(target.connection_id, batch(0)).unwrap();
    hub.apply_state(second.connection_id, batch(100)).unwrap();
    assert_eq!(
        hub.apply_state(third.connection_id, batch(200)),
        Err("STATE_TOO_LARGE")
    );
}

#[tokio::test]
async fn remote_access_revocations_close_sockets_and_inform_peers() {
    let hub = hub();
    let mut revocations = hub.revocations();
    let victim = hub
        .register(admission(
            "user-u",
            "device-a",
            "inst-a",
            true,
            true,
            Some(advert("user-u", "device-a", 1, true, false, false)),
        ))
        .unwrap();
    let mut peer = hub
        .register(admission("user-u", "device-p", "inst-p", true, true, None))
        .unwrap();
    let mut subscriber = hub
        .register(admission(
            "user-u", "device-s", "inst-s", false, false, None,
        ))
        .unwrap();
    hub.subscribe(subscriber.connection_id, true).unwrap();
    let mut foreign = hub
        .register(admission("user-x", "device-x", "inst-x", true, true, None))
        .unwrap();
    let mut victim_close = victim.close.clone();

    hub.device_revoked("user-u", "device-a");
    victim_close.changed().await.unwrap();
    assert_eq!(*victim_close.borrow(), Some(CloseReason::FORBIDDEN));
    assert_eq!(
        revocations.recv().await.unwrap(),
        RevocationEvent::DeviceRevoked {
            user_id: "user-u".into(),
            device_id: "device-a".into()
        }
    );
    let frame: Value = serde_json::from_str(&peer.outbound.recv().await.unwrap()).unwrap();
    assert_eq!(
        frame,
        json!({"type": "peer.revoked", "device_id": "device-a", "reason": "device_revoked"})
    );
    let frame: Value = serde_json::from_str(&subscriber.outbound.recv().await.unwrap()).unwrap();
    assert_eq!(
        frame,
        json!({"type": "device.removed", "device_id": "device-a"})
    );
    assert!(
        foreign.outbound.try_recv().is_err(),
        "other accounts hear nothing"
    );
    assert!(!hub.live_devices("user-u").contains_key("device-a"));
    drop(victim);

    let signed_out = hub
        .register(admission(
            "user-u", "device-o", "inst-o", false, false, None,
        ))
        .unwrap();
    let watch = hub.watch_session("session-device-o");
    let mut signed_out_close = signed_out.close.clone();
    hub.device_signed_out("user-u", "device-o");
    signed_out_close.changed().await.unwrap();
    assert_eq!(*signed_out_close.borrow(), Some(CloseReason::AUTH));
    assert!(
        *watch.revoked.borrow(),
        "link watches of the session flip at once"
    );
    assert_eq!(
        revocations.recv().await.unwrap(),
        RevocationEvent::SessionInvalid {
            session_id: "session-device-o".into()
        }
    );
    let frame: Value = serde_json::from_str(&peer.outbound.recv().await.unwrap()).unwrap();
    assert_eq!(
        frame,
        json!({"type": "peer.revoked", "device_id": "device-o", "reason": "signed_out"})
    );

    // Sweeper outcomes: invalid sessions get 4401, closed accounts 4403.
    let sweep_target = hub
        .register(admission(
            "user-w", "device-w", "inst-w", false, false, None,
        ))
        .unwrap();
    let mut sweep_close = sweep_target.close.clone();
    let _watch = hub.watch_session("session-device-w");
    hub.inner.apply_sweep(super::sweeper::SweepOutcome {
        invalid_sessions: vec!["session-device-w".into()],
        closed_accounts: vec!["user-x".into()],
    });
    sweep_close.changed().await.unwrap();
    assert_eq!(*sweep_close.borrow(), Some(CloseReason::AUTH));
    foreign.close.changed().await.unwrap();
    assert_eq!(*foreign.close.borrow(), Some(CloseReason::FORBIDDEN));
    assert_eq!(
        revocations.recv().await.unwrap(),
        RevocationEvent::AccountClosed {
            user_id: "user-x".into()
        }
    );
    assert_eq!(
        revocations.recv().await.unwrap(),
        RevocationEvent::SessionInvalid {
            session_id: "session-device-w".into()
        }
    );
}

#[tokio::test(start_paused = true)]
async fn remote_access_shutdown_sends_bye_then_closes_with_1001() {
    let hub = hub();
    let mut revocations = hub.revocations();
    let a = principal("user-u", "device-a");
    let registered = hub
        .register(admission(
            "user-u", "device-a", "inst-a", false, false, None,
        ))
        .unwrap();
    let (mut client, task) = spawn_loop(&hub, registered, &a);
    hub.shutdown();
    let Some(Message::Text(bye)) = client.from_server.recv().await else {
        panic!("expected bye before the close");
    };
    assert_eq!(
        serde_json::from_str::<Value>(&bye).unwrap(),
        json!({"type": "bye", "code": "SERVER_SHUTDOWN"})
    );
    assert_eq!(next_close(&mut client).await, 1001);
    assert_eq!(task.await.unwrap(), Some(CloseReason::SHUTDOWN));
    assert_eq!(revocations.recv().await.unwrap(), RevocationEvent::Shutdown);
}

#[tokio::test]
async fn remote_access_session_watches_are_reference_counted() {
    let hub = hub();
    let first = hub.watch_session("session-1");
    let second = hub.watch_session("session-1");
    assert_eq!(hub.inner.sweeper.watched(), 1);
    drop(first);
    assert_eq!(hub.inner.sweeper.watched(), 1);
    drop(second);
    assert_eq!(hub.inner.sweeper.watched(), 0);
}

#[tokio::test]
async fn remote_access_pg_runtime_and_missing_origin_fail_closed() {
    let pg = RemoteHub::new(enabled());
    pg.attach_without_database(Some(ORIGIN.into()), true);
    assert!(!pg.enabled());
    pg.set_config(enabled());
    assert!(
        !pg.enabled(),
        "set_config cannot open the PostgreSQL runtime"
    );
    assert_eq!(
        pg.register(admission("u", "d", "i", true, true, None))
            .err(),
        Some(AdmitError::Disabled)
    );
    assert_eq!(
        pg.resolve_target(&principal("u", "c"), "d", None, Terminator::Device),
        Err(RouteError::Disabled)
    );
    let no_origin = RemoteHub::new(enabled());
    no_origin.attach_without_database(None, false);
    assert!(!no_origin.enabled());
    let unattached = RemoteHub::new(enabled());
    assert!(!unattached.enabled());
    assert!(hub().enabled());
}

mod with_database {
    use std::path::PathBuf;

    use axum::{body::Body, http::Request};
    use tower::ServiceExt;

    use super::*;
    use crate::{AppState, AuthRateLimits, Config, open_state};

    fn test_config(data_dir: PathBuf) -> Config {
        Config {
            backup_archive_dir: None,
            backup_key_file: None,
            mfa_encryption_key_file: None,
            database_key_file: None,
            backup_retention_count: None,
            backup_replication_env: crate::BackupReplicationEnv::default(),
            data_dir,
            registration_open: false,
            guacd_address: None,
            relay_enabled: false,
            terminal_collaboration_enabled: false,
            relay_max_connections_per_user: 4,
            public_origin: Some(ORIGIN.into()),
            web_dir: None,
            max_object_bytes: 64 * 1024 * 1024,
            max_request_bytes: 1024 * 1024,
            history_retention_days: 90,
            record_restore_retention_days: 30,
            vault_deletion_grace_seconds: 7 * 24 * 60 * 60,
            account_deletion_grace_seconds: 7 * 24 * 60 * 60,
            audit_retention_days: 365,
            object_gc_grace_seconds: 7 * 24 * 60 * 60,
            record_history_limit: 20,
            admin_usernames: Vec::new(),
            auth_rate_limits: AuthRateLimits::default(),
        }
    }

    async fn test_state() -> AppState {
        let dir = std::env::temp_dir().join(format!("atermius-remote-access-{}", Uuid::new_v4()));
        crate::secure_file::create_private_data_dir(&dir).unwrap();
        let database = format!("sqlite://{}/atermius.db?mode=rwc", dir.display());
        open_state(&database, test_config(dir)).await.unwrap()
    }

    async fn close_state(state: AppState) {
        let data_dir = state.config.data_dir.clone();
        state.db.close().await;
        let _ = tokio::fs::remove_dir_all(data_dir).await;
    }

    async fn capabilities(state: &AppState) -> Vec<String> {
        let app = crate::router(state.clone()).await;
        let response = app
            .oneshot(
                Request::get("/api/v1/instance")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        let bytes = axum::body::to_bytes(response.into_body(), 1 << 20)
            .await
            .unwrap();
        let value: Value = serde_json::from_slice(&bytes).unwrap();
        value["capabilities"]
            .as_array()
            .unwrap()
            .iter()
            .map(|value| value.as_str().unwrap().to_owned())
            .collect()
    }

    #[tokio::test]
    async fn remote_access_capability_follows_flag_and_malformed_env_closes_it() {
        let state = test_state().await;
        state
            .remote_access
            .set_config(RemoteAccessConfig::default());
        assert!(
            !capabilities(&state)
                .await
                .contains(&"remote_access".to_owned())
        );
        state.remote_access.set_config(enabled());
        assert!(
            capabilities(&state)
                .await
                .contains(&"remote_access".to_owned())
        );
        // What `open_state` would hold for a malformed environment.
        let malformed = RemoteAccessConfig::from_lookup(|name| match name {
            "ATERMIUS_REMOTE_ACCESS_ENABLED" => Some("true".into()),
            "ATERMIUS_REMOTE_ACCESS_MAX_LINKS_PER_USER" => Some("100".into()),
            _ => None,
        });
        assert_eq!(malformed, RemoteAccessConfig::default());
        state.remote_access.set_config(malformed);
        assert!(
            !capabilities(&state)
                .await
                .contains(&"remote_access".to_owned())
        );
        close_state(state).await;
    }

    #[tokio::test]
    async fn remote_access_sweeper_flags_revoked_and_expired_sessions() {
        let state = test_state().await;
        let now = chrono::Utc::now();
        let created = now.to_rfc3339();
        let users = [("user-live", "active"), ("user-closed", "disabled")];
        for (user, status) in users {
            sqlx::query("INSERT INTO users(user_id,username,status,created_at) VALUES(?,?,?,?)")
                .bind(user)
                .bind(format!("{user}@example.test"))
                .bind(status)
                .bind(&created)
                .execute(&state.db)
                .await
                .unwrap();
            sqlx::query("INSERT INTO devices(device_id,user_id,name,signing_public_key,encryption_public_key,created_at) VALUES(?,?,'d','s','e',?)")
                .bind(format!("device-{user}"))
                .bind(user)
                .bind(&created)
                .execute(&state.db)
                .await
                .unwrap();
        }
        let sessions = [
            ("live", "user-live", None, now + chrono::Duration::days(1)),
            (
                "revoked",
                "user-live",
                Some(created.clone()),
                now + chrono::Duration::days(1),
            ),
            (
                "expired",
                "user-live",
                None,
                now - chrono::Duration::seconds(1),
            ),
            (
                "closed",
                "user-closed",
                None,
                now + chrono::Duration::days(1),
            ),
        ];
        for (session, user, revoked, refresh) in &sessions {
            sqlx::query("INSERT INTO sessions(session_id,user_id,device_id,family_id,access_hash,refresh_hash,access_expires_at,refresh_expires_at,revoked_at,created_at) VALUES(?,?,?,'f',?,?,?,?,?,?)")
                .bind(session)
                .bind(user)
                .bind(format!("device-{user}"))
                .bind(format!("access-{session}"))
                .bind(format!("refresh-{session}"))
                .bind(refresh.to_rfc3339())
                .bind(refresh.to_rfc3339())
                .bind(revoked)
                .bind(&created)
                .execute(&state.db)
                .await
                .unwrap();
        }
        let ids: Vec<String> = ["live", "revoked", "expired", "closed", "missing"]
            .iter()
            .map(|id| (*id).to_owned())
            .collect();
        let outcome = super::super::sweeper::sweep(&state.db, &ids, now)
            .await
            .unwrap();
        let mut invalid = outcome.invalid_sessions.clone();
        invalid.sort();
        assert_eq!(invalid, vec!["closed", "expired", "missing", "revoked"]);
        assert_eq!(outcome.closed_accounts, vec!["user-closed".to_owned()]);

        // The background loop applies it: the watch flips within one sweep.
        let mut watch = state.remote_access.watch_session("revoked");
        tokio::time::timeout(Duration::from_secs(5), watch.revoked.changed())
            .await
            .expect("sweeper flags the revoked session")
            .unwrap();
        assert!(*watch.revoked.borrow());
        close_state(state).await;
    }
}
