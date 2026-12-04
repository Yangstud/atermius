//! `/remote/v1/link` (protocol §9.1): pre-auth permit, first frame with the
//! one-use ticket, session recheck, pairing and the pump.

use std::{net::SocketAddr, sync::Arc};

use axum::{
    extract::{
        ConnectInfo, State,
        ws::{CloseFrame, Message, WebSocket, WebSocketUpgrade},
    },
    http::HeaderMap,
    response::{IntoResponse, Response},
};
use chrono::Utc;
use futures_util::StreamExt;
use serde::Deserialize;
use tokio::time::{Instant, timeout};

use super::{
    AUDIT_LINK_CLOSED, AUDIT_LINK_OPENED, Arrival, FirstArrival, Inner, LinkInfo, audit,
    frame::{MAX_MESSAGE, Side},
    limits::{FIRST_FRAME_TIMEOUT, LINK_FIRST_FRAME_MAX_BYTES},
    pump::{self, CloseCmd, CloseSpec, PumpContext, decide},
};
use crate::{
    ApiError, AppState, device_activity, network_protection,
    remote_access::{
        control::{busy, disabled, origin_allowed},
        tickets::is_ticket,
    },
    remote_contracts::{Principal, SessionWatch},
};

/// Messages above this never reach the pump (the transport drops the
/// connection); between `MAX_MESSAGE` and this the pump closes with `4400`.
const TRANSPORT_MAX_MESSAGE: usize = 2 * MAX_MESSAGE;

pub(crate) const PROTOCOL: CloseSpec = pump::PROTOCOL;
pub(crate) const AUTH: CloseSpec = CloseSpec::new(4401, "AUTH_REQUIRED");
pub(crate) const FIRST_FRAME_TIMEOUT_CLOSE: CloseSpec = CloseSpec::new(4408, "TIMEOUT");
pub(crate) const INTERNAL: CloseSpec = CloseSpec::new(4500, "INTERNAL");

pub(crate) async fn connect(
    State(state): State<AppState>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    let registry = state.remote_links.inner().clone();
    if !registry.enabled() {
        return Err(disabled());
    }
    let Some(expected_origin) = state.remote_access.public_origin() else {
        return Err(disabled());
    };
    if !origin_allowed(&expected_origin, &headers) {
        return Err(ApiError::forbidden(
            "ORIGIN_DENIED",
            "websocket origin is not allowed",
        ));
    }
    let ip = device_activity::client_ip(peer.ip(), &headers, &state.device_trusted_proxies);
    let Some(permit) = registry
        .preauth()
        .try_acquire(network_protection::client_network(ip))
    else {
        return Err(busy());
    };
    Ok(ws
        .max_message_size(TRANSPORT_MAX_MESSAGE)
        .max_frame_size(TRANSPORT_MAX_MESSAGE)
        .on_upgrade(move |mut socket| async move {
            let ticket = first_frame(&mut socket).await;
            let ticket = match ticket {
                Ok(ticket) => ticket,
                Err(spec) => {
                    drop(permit);
                    if let Some(spec) = spec {
                        close_socket(&mut socket, spec, registry.timings().close_timeout).await;
                    }
                    return;
                }
            };
            let consumed = registry.consume_ticket(&ticket, Utc::now().timestamp());
            // The pre-auth permit covers the socket only until its ticket.
            drop(permit);
            let Some(ticket) = consumed else {
                close_socket(&mut socket, AUTH, registry.timings().close_timeout).await;
                return;
            };
            match session_active(&state, &ticket.principal).await {
                Ok(true) => {}
                Ok(false) => {
                    close_socket(&mut socket, AUTH, registry.timings().close_timeout).await;
                    return;
                }
                Err(()) => {
                    close_socket(&mut socket, INTERNAL, registry.timings().close_timeout).await;
                    return;
                }
            }
            let session = registry
                .router()
                .watch_session(&ticket.principal.session_id);
            match registry.arrive(&ticket, socket, session) {
                Err((mut socket, spec)) => {
                    close_socket(&mut socket, spec, registry.timings().close_timeout).await;
                }
                // Handed to the task that holds the peer.
                Ok(None) => {}
                Ok(Some(first)) => hold_first(state, registry, first).await,
            }
        })
        .into_response())
}

// No `Debug`: it carries the raw ticket.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LinkHello {
    #[serde(rename = "type")]
    kind: String,
    v: u32,
    ticket: String,
}

/// Reads `{"type":"link","v":1,"ticket":…}`: text, at most 1024 bytes,
/// within 10 s. `Err(None)`: the client already left.
async fn first_frame(socket: &mut WebSocket) -> Result<String, Option<CloseSpec>> {
    let deadline = Instant::now() + FIRST_FRAME_TIMEOUT;
    loop {
        let message = match tokio::time::timeout_at(deadline, socket.next()).await {
            Err(_) => return Err(Some(FIRST_FRAME_TIMEOUT_CLOSE)),
            Ok(None | Some(Err(_)) | Some(Ok(Message::Close(_)))) => return Err(None),
            Ok(Some(Ok(message))) => message,
        };
        match message {
            Message::Ping(_) | Message::Pong(_) => continue,
            Message::Text(text) if text.len() <= LINK_FIRST_FRAME_MAX_BYTES => {
                return match serde_json::from_str::<LinkHello>(&text) {
                    Ok(hello)
                        if hello.kind == "link" && hello.v == 1 && is_ticket(&hello.ticket) =>
                    {
                        Ok(hello.ticket)
                    }
                    _ => Err(Some(PROTOCOL)),
                };
            }
            _ => return Err(Some(PROTOCOL)),
        }
    }
}

pub(crate) async fn close_socket(
    socket: &mut WebSocket,
    spec: CloseSpec,
    within: std::time::Duration,
) {
    let _ = timeout(
        within,
        socket.send(Message::Close(Some(CloseFrame {
            code: spec.code,
            reason: spec.reason.into(),
        }))),
    )
    .await;
}

/// The ticket's login session is still valid and its user and device are
/// active (protocol §5: a consumed ticket of a dead session gets `4401`).
pub(crate) async fn session_active(state: &AppState, principal: &Principal) -> Result<bool, ()> {
    let row = sqlx::query_as::<_, (Option<String>, String, String, String)>(
        "SELECT s.revoked_at,s.refresh_expires_at,u.status,d.status FROM sessions s \
         JOIN users u ON u.user_id=s.user_id JOIN devices d ON d.device_id=s.device_id \
         WHERE s.session_id=? AND s.user_id=? AND s.device_id=?",
    )
    .bind(&principal.session_id)
    .bind(&principal.user_id)
    .bind(&principal.device_id)
    .fetch_optional(&state.db)
    .await
    .map_err(|_| ())?;
    let Some((revoked_at, refresh_expires_at, user_status, device_status)) = row else {
        return Ok(false);
    };
    let refresh_live = chrono::DateTime::parse_from_rfc3339(&refresh_expires_at)
        .is_ok_and(|expires| expires > Utc::now());
    Ok(
        revoked_at.is_none()
            && refresh_live
            && user_status == "active"
            && device_status == "active",
    )
}

/// The refresh expiry (unix seconds) of a live login session.
pub(crate) async fn refresh_expiry(
    state: &AppState,
    principal: &Principal,
) -> Result<Option<i64>, ApiError> {
    let value: Option<String> = sqlx::query_scalar(
        "SELECT refresh_expires_at FROM sessions WHERE session_id=? AND user_id=? AND device_id=? AND revoked_at IS NULL",
    )
    .bind(&principal.session_id)
    .bind(&principal.user_id)
    .bind(&principal.device_id)
    .fetch_optional(&state.db)
    .await
    .map_err(ApiError::internal)?;
    Ok(value
        .as_deref()
        .and_then(|value| chrono::DateTime::parse_from_rfc3339(value).ok())
        .map(|value| value.timestamp()))
}

/// The first socket of a link waits here for its peer, then runs the pump.
async fn hold_first(state: AppState, registry: Arc<Inner>, first: FirstArrival) {
    let FirstArrival {
        side,
        info,
        mut peer,
        mut socket,
        session,
    } = first;
    let close_timeout = registry.timings().close_timeout;
    let mut close_rx = info.close_tx.subscribe();
    let waiting = serde_json::json!({ "type": "waiting" }).to_string();
    let _ = timeout(close_timeout, socket.send(Message::Text(waiting.into()))).await;
    let arrival = loop {
        tokio::select! {
            biased;
            arrival = &mut peer => break arrival.ok(),
            _ = pump::closed(&mut close_rx) => break None,
            message = socket.next() => match message {
                Some(Ok(Message::Ping(_) | Message::Pong(_))) => continue,
                Some(Ok(Message::Close(_))) | None | Some(Err(_)) => {
                    let mut cmd = CloseCmd::peer_closed(side, None, false);
                    cmd.reason = "PEER_LEFT";
                    decide(&info.close_tx, cmd);
                    break None;
                }
                // Nothing but pings before `linked`.
                Some(Ok(_)) => {
                    decide(&info.close_tx, CloseCmd::both(PROTOCOL.code, PROTOCOL.reason));
                    break None;
                }
            },
        }
    };
    // Once the receiver is closed no socket can be handed over any more; a
    // socket handed over just before is still taken here.
    let arrival = arrival.or_else(|| {
        peer.close();
        peer.try_recv().ok()
    });
    let Some(Arrival {
        socket: peer_socket,
        session: peer_session,
    }) = arrival
    else {
        // Still pending: the pending supervisor removes the link.
        let cmd = *close_rx.borrow();
        if let Some(spec) = cmd.and_then(|cmd| cmd.for_side(side)) {
            close_socket(&mut socket, spec, close_timeout).await;
        }
        return;
    };
    let (requester, requester_session, target, target_session) = match side {
        Side::Requester => (socket, session, peer_socket, peer_session),
        Side::Target => (peer_socket, peer_session, socket, session),
    };
    run_link(
        state,
        registry,
        info,
        requester,
        requester_session,
        target,
        target_session,
    )
    .await;
}

async fn run_link(
    state: AppState,
    registry: Arc<Inner>,
    info: LinkInfo,
    mut requester: WebSocket,
    requester_session: SessionWatch,
    mut target: WebSocket,
    target_session: SessionWatch,
) {
    let timings = registry.timings();
    let started = Instant::now();
    let linked = |side| Message::Text(info.linked_frame(side).to_string().into());
    let (sent_requester, sent_target) = tokio::join!(
        timeout(
            timings.close_timeout,
            requester.send(linked(Side::Requester))
        ),
        timeout(timings.close_timeout, target.send(linked(Side::Target))),
    );
    if !matches!(sent_requester, Ok(Ok(()))) || !matches!(sent_target, Ok(Ok(()))) {
        decide(&info.close_tx, CloseCmd::both(4410, "PEER_CLOSED"));
    }
    tracing::info!(
        link_id = %info.link_id,
        requester_device_id = %info.requester.device_id,
        target_device_id = %info.target.device_id,
        "remote link paired"
    );
    audit(
        &state,
        &info.user_id,
        &info.requester.device_id,
        AUDIT_LINK_OPENED,
        info.link_id,
    )
    .await;
    let cmd = pump::run(
        requester,
        target,
        PumpContext {
            link_id: info.link_id,
            close_tx: info.close_tx.clone(),
            sessions: vec![requester_session, target_session],
            counters: info.counters.clone(),
            bytes_total: registry.bytes_total(),
            timings,
        },
    )
    .await;
    finish(&state, &registry, &info, cmd, started).await;
}

/// Removes a paired link, notifies both control sockets and audits it.
pub(crate) async fn finish(
    state: &AppState,
    registry: &Inner,
    info: &LinkInfo,
    cmd: CloseCmd,
    started: Instant,
) {
    registry.finish_open(info.link_id);
    registry
        .router()
        .link_closed(info.link_id, &info.user_id, cmd.reason);
    tracing::info!(
        link_id = %info.link_id,
        requester_device_id = %info.requester.device_id,
        target_device_id = %info.target.device_id,
        reason = cmd.reason,
        requester_close_code = cmd.requester.map(|spec| spec.code),
        target_close_code = cmd.target.map(|spec| spec.code),
        bytes_to_target = info.counters.to_target.load(std::sync::atomic::Ordering::Relaxed),
        bytes_to_requester = info.counters.to_requester.load(std::sync::atomic::Ordering::Relaxed),
        duration_ms = started.elapsed().as_millis() as u64,
        "remote link closed"
    );
    audit(
        state,
        &info.user_id,
        &info.requester.device_id,
        AUDIT_LINK_CLOSED,
        info.link_id,
    )
    .await;
}
