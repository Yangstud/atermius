//! Forwarding between the two sockets of a paired link (design §4.4, §8.3;
//! protocol §9.3, §9.4).
//!
//! Two direction futures each read one frame from one socket, validate it
//! against the shared [`LinkFrames`] and await its write to the other socket
//! with a 30 s timeout. There is no queue beyond the frame in flight, so a
//! stalled reader stalls its writer's socket, never the server's memory. A
//! third future enforces the link timers and the bound login sessions.
//!
//! Whoever decides to close the link first writes a [`CloseCmd`] into the
//! link's close channel; every future stops on it and the close frames are
//! sent afterwards.

use std::{
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

use axum::extract::ws::{CloseFrame, Message};
use futures_util::{Sink, SinkExt, Stream, StreamExt};
use tokio::{
    sync::{Notify, watch},
    time::{Instant, MissedTickBehavior, interval_at, sleep_until, timeout},
};
use uuid::Uuid;

use super::{
    frame::{self, LinkFrames, MAX_MESSAGE, Side, Violation},
    limits::{LinkTimings, MAX_LINK_BYTES},
};
use crate::remote_contracts::SessionWatch;

/// Close codes a peer may pass to the other side through LINK_CLOSE
/// (§9.3 rule 6). Anything else becomes `4410`.
pub(crate) const COPYABLE_CLOSE_CODES: [u16; 5] = [1000, 4400, 4403, 4408, 4500];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct CloseSpec {
    pub code: u16,
    pub reason: &'static str,
}

impl CloseSpec {
    pub(crate) const fn new(code: u16, reason: &'static str) -> Self {
        Self { code, reason }
    }
}

pub(crate) const PROTOCOL: CloseSpec = CloseSpec::new(4400, "PROTOCOL_ERROR");
pub(crate) const PEER_CLOSED: CloseSpec = CloseSpec::new(4410, "LINK_CLOSED");

/// How a link ends. `None` for a side means its socket is already closing
/// on its own and gets no close frame from the server.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct CloseCmd {
    pub requester: Option<CloseSpec>,
    pub target: Option<CloseSpec>,
    /// Upper-case reason for logs, audit and `link.closed`.
    pub reason: &'static str,
}

impl CloseCmd {
    pub(crate) const fn both(code: u16, reason: &'static str) -> Self {
        Self {
            requester: Some(CloseSpec::new(code, reason)),
            target: Some(CloseSpec::new(code, reason)),
            reason,
        }
    }

    pub(crate) fn for_side(&self, side: Side) -> Option<CloseSpec> {
        match side {
            Side::Requester => self.requester,
            Side::Target => self.target,
        }
    }

    /// `side` closed its own socket with `code` (or without a close frame).
    pub(crate) fn peer_closed(side: Side, code: Option<u16>, after_link_close: bool) -> Self {
        let copied = code
            .filter(|code| after_link_close && COPYABLE_CLOSE_CODES.contains(code))
            .map(|code| CloseSpec::new(code, copied_reason(code)))
            .unwrap_or(PEER_CLOSED);
        let mut cmd = Self {
            requester: None,
            target: None,
            reason: if after_link_close {
                copied.reason
            } else {
                "PEER_CLOSED"
            },
        };
        match side.other() {
            Side::Requester => cmd.requester = Some(copied),
            Side::Target => cmd.target = Some(copied),
        }
        cmd
    }
}

fn copied_reason(code: u16) -> &'static str {
    match code {
        1000 => "LINK_CLOSED",
        4400 => "PROTOCOL_ERROR",
        4403 => "FORBIDDEN",
        4408 => "TIMEOUT",
        4500 => "INTERNAL",
        _ => "LINK_CLOSED",
    }
}

/// Writes `cmd` unless another close was decided first.
pub(crate) fn decide(close: &watch::Sender<Option<CloseCmd>>, cmd: CloseCmd) -> bool {
    close.send_if_modified(|current| {
        if current.is_none() {
            *current = Some(cmd);
            true
        } else {
            false
        }
    })
}

/// Resolves once a close has been decided.
pub(crate) async fn closed(close: &mut watch::Receiver<Option<CloseCmd>>) {
    let _ = close.wait_for(Option::is_some).await;
}

/// Byte counters of one link, read by `GET /api/v1/remote/links` and the
/// admin metrics.
#[derive(Debug, Default)]
pub(crate) struct LinkCounters {
    pub to_target: AtomicU64,
    pub to_requester: AtomicU64,
    pub channels_open: AtomicU64,
}

impl LinkCounters {
    fn add(&self, from: Side, bytes: u64) {
        match from {
            Side::Requester => self.to_target.fetch_add(bytes, Ordering::Relaxed),
            Side::Target => self.to_requester.fetch_add(bytes, Ordering::Relaxed),
        };
    }

    pub(crate) fn total(&self) -> u64 {
        self.to_target
            .load(Ordering::Relaxed)
            .saturating_add(self.to_requester.load(Ordering::Relaxed))
    }
}

pub(crate) struct PumpContext {
    pub link_id: Uuid,
    pub close_tx: Arc<watch::Sender<Option<CloseCmd>>>,
    pub sessions: Vec<SessionWatch>,
    pub counters: Arc<LinkCounters>,
    /// Instance-wide `link_bytes_total`.
    pub bytes_total: Arc<AtomicU64>,
    pub timings: LinkTimings,
}

struct PumpState {
    frames: LinkFrames,
    last_seen: [Instant; 2],
    /// Since when the link has had no live channel (meaningful once both
    /// sides left the handshake phase).
    idle_since: Instant,
}

struct Shared<'a> {
    state: Mutex<PumpState>,
    changed: Notify,
    context: &'a PumpContext,
    linked_at: Instant,
}

impl Shared<'_> {
    fn lock(&self) -> std::sync::MutexGuard<'_, PumpState> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn decide(&self, cmd: CloseCmd) {
        decide(&self.context.close_tx, cmd);
    }

    fn violation(&self, side: Side, violation: Violation) {
        tracing::info!(
            link_id = %self.context.link_id,
            side = side.as_str(),
            violation = violation.as_str(),
            "remote link protocol violation"
        );
        self.decide(CloseCmd::both(PROTOCOL.code, PROTOCOL.reason));
    }
}

/// Runs a paired link until it closes and returns how it closed. Close
/// frames are sent before this returns.
pub(crate) async fn run<S>(requester: S, target: S, mut context: PumpContext) -> CloseCmd
where
    S: Stream<Item = Result<Message, axum::Error>> + Sink<Message, Error = axum::Error> + Send,
{
    let now = Instant::now();
    let mut sessions = std::mem::take(&mut context.sessions);
    let shared = Shared {
        state: Mutex::new(PumpState {
            frames: LinkFrames::default(),
            last_seen: [now; 2],
            idle_since: now,
        }),
        changed: Notify::new(),
        context: &context,
        linked_at: now,
    };
    let (mut requester_sink, mut requester_stream) = requester.split();
    let (mut target_sink, mut target_stream) = target.split();
    tokio::join!(
        direction(
            Side::Requester,
            &mut requester_stream,
            &mut target_sink,
            &shared
        ),
        direction(
            Side::Target,
            &mut target_stream,
            &mut requester_sink,
            &shared
        ),
        monitor(&shared, &mut sessions),
    );
    let cmd = context
        .close_tx
        .borrow()
        .unwrap_or(CloseCmd::both(4500, "INTERNAL"));
    let close_timeout = context.timings.close_timeout;
    tokio::join!(
        send_close(&mut requester_sink, cmd.requester, close_timeout),
        send_close(&mut target_sink, cmd.target, close_timeout),
    );
    drop(sessions);
    cmd
}

pub(crate) async fn send_close<Si>(sink: &mut Si, spec: Option<CloseSpec>, within: Duration)
where
    Si: Sink<Message, Error = axum::Error> + Unpin,
{
    let Some(spec) = spec else {
        // The side closed itself: flush the transport's close echo.
        let _ = timeout(within, sink.flush()).await;
        return;
    };
    let _ = timeout(
        within,
        sink.send(Message::Close(Some(CloseFrame {
            code: spec.code,
            reason: spec.reason.into(),
        }))),
    )
    .await;
}

enum Write {
    Done,
    Closed,
    TimedOut,
    Failed,
}

async fn write<Si>(
    sink: &mut Si,
    message: Message,
    close: &mut watch::Receiver<Option<CloseCmd>>,
    within: Duration,
) -> Write
where
    Si: Sink<Message, Error = axum::Error> + Unpin,
{
    tokio::select! {
        biased;
        _ = closed(close) => Write::Closed,
        result = timeout(within, sink.send(message)) => match result {
            Ok(Ok(())) => Write::Done,
            Ok(Err(_)) => Write::Failed,
            Err(_) => Write::TimedOut,
        },
    }
}

async fn direction<St, Si>(from: Side, source: &mut St, sink: &mut Si, shared: &Shared<'_>)
where
    St: Stream<Item = Result<Message, axum::Error>> + Unpin,
    Si: Sink<Message, Error = axum::Error> + Unpin,
{
    let context = shared.context;
    let timings = context.timings;
    let mut close = context.close_tx.subscribe();
    let mut ping = interval_at(
        shared.linked_at + timings.ping_interval,
        timings.ping_interval,
    );
    ping.set_missed_tick_behavior(MissedTickBehavior::Delay);
    // Set once this side sent LINK_CLOSE: it must now close its socket.
    let mut link_close_deadline: Option<Instant> = None;
    loop {
        let grace = link_close_deadline;
        tokio::select! {
            biased;
            _ = closed(&mut close) => return,
            _ = sleep_until(grace.unwrap_or_else(Instant::now)), if grace.is_some() => {
                let mut cmd = CloseCmd::both(4408, "TIMEOUT");
                match from.other() {
                    Side::Requester => cmd.requester = Some(PEER_CLOSED),
                    Side::Target => cmd.target = Some(PEER_CLOSED),
                }
                shared.decide(cmd);
                return;
            }
            _ = ping.tick() => {
                // Pings the socket this direction writes to.
                match write(sink, Message::Ping(Default::default()), &mut close, timings.write_timeout).await {
                    Write::Done => {}
                    outcome => return write_failed(outcome, from, shared, &mut close).await,
                }
            }
            message = source.next() => {
                let message = match message {
                    None | Some(Err(_)) => {
                        shared.decide(CloseCmd::peer_closed(from, None, false));
                        return;
                    }
                    Some(Ok(message)) => message,
                };
                shared.lock().last_seen[from.index()] = Instant::now();
                let bytes = match message {
                    Message::Close(frame) => {
                        let code = frame.map(|frame| frame.code);
                        shared.decide(CloseCmd::peer_closed(from, code, link_close_deadline.is_some()));
                        return;
                    }
                    Message::Ping(_) | Message::Pong(_) => continue,
                    Message::Text(_) => {
                        shared.violation(from, Violation::TextFrame);
                        return;
                    }
                    Message::Binary(bytes) => bytes,
                };
                if bytes.len() > MAX_MESSAGE {
                    shared.violation(from, Violation::TooLarge);
                    return;
                }
                let (header, body) = match frame::parse(&bytes) {
                    Ok(parsed) => parsed,
                    Err(violation) => {
                        shared.violation(from, violation);
                        return;
                    }
                };
                let accepted = {
                    let mut state = shared.lock();
                    match state.frames.accept(from, &header) {
                        Ok(accepted) => {
                            if (accepted.channels_changed || accepted.left_handshake)
                                && state.frames.handshake_over()
                                && state.frames.live_channels() == 0
                            {
                                state.idle_since = Instant::now();
                            }
                            context
                                .counters
                                .channels_open
                                .store(state.frames.live_channels() as u64, Ordering::Relaxed);
                            accepted
                        }
                        Err(violation) => {
                            drop(state);
                            shared.violation(from, violation);
                            return;
                        }
                    }
                };
                if accepted.channels_changed || accepted.left_handshake {
                    shared.changed.notify_one();
                }
                let length = bytes.len() as u64;
                if context.counters.total().saturating_add(length) > MAX_LINK_BYTES {
                    shared.decide(CloseCmd::both(4429, "BYTES"));
                    return;
                }
                if let Some(during_handshake) = accepted.link_close {
                    log_link_close(context.link_id, from, during_handshake.then_some(body));
                }
                match write(sink, Message::Binary(bytes), &mut close, timings.write_timeout).await {
                    Write::Done => {
                        context.counters.add(from, length);
                        context.bytes_total.fetch_add(length, Ordering::Relaxed);
                    }
                    outcome => return write_failed(outcome, from, shared, &mut close).await,
                }
                if accepted.link_close.is_some() {
                    link_close_deadline = Some(Instant::now() + timings.link_close_grace);
                }
            }
        }
    }
}

/// A write towards `from.other()` did not complete.
async fn write_failed(
    outcome: Write,
    from: Side,
    shared: &Shared<'_>,
    close: &mut watch::Receiver<Option<CloseCmd>>,
) {
    match outcome {
        Write::Done | Write::Closed => {}
        Write::TimedOut => {
            tracing::info!(
                link_id = %shared.context.link_id,
                stalled = from.other().as_str(),
                "remote link write timed out"
            );
            shared.decide(CloseCmd::both(4408, "WRITE_TIMEOUT"));
        }
        Write::Failed => {
            // The destination is gone. Its reader reports how it closed;
            // without that report the sender gets 4410.
            let waited = timeout(shared.context.timings.close_timeout, closed(close)).await;
            if waited.is_err() {
                shared.decide(CloseCmd::peer_closed(from.other(), None, false));
            }
        }
    }
}

fn log_link_close(link_id: Uuid, from: Side, plaintext: Option<&[u8]>) {
    // Only a handshake-phase LINK_CLOSE is plaintext; its code is logged
    // when it is a plain upper-case code. Sealed bodies are never parsed.
    let code = plaintext
        .and_then(|body| serde_json::from_slice::<serde_json::Value>(body).ok())
        .and_then(|value| {
            value
                .get("code")
                .and_then(|code| code.as_str())
                .map(str::to_owned)
        })
        .filter(|code| {
            !code.is_empty()
                && code.len() <= 64
                && code
                    .bytes()
                    .all(|byte| byte.is_ascii_uppercase() || byte.is_ascii_digit() || byte == b'_')
        });
    tracing::info!(
        link_id = %link_id,
        side = from.as_str(),
        code = code.as_deref().unwrap_or("sealed"),
        "remote link LINK_CLOSE forwarded"
    );
}

/// Link timers (lifetime, handshake phase, idle, liveness) and the bound
/// login sessions.
async fn monitor(shared: &Shared<'_>, sessions: &mut [SessionWatch]) {
    let context = shared.context;
    let timings = context.timings;
    let mut close = context.close_tx.subscribe();
    if sessions.iter().any(|session| *session.revoked.borrow()) {
        shared.decide(CloseCmd::both(4401, "SESSION_INVALID"));
        return;
    }
    // A link watches at most two login sessions: requester and target.
    let (mut a, mut b) = match sessions {
        [] => (None, None),
        [one] => (Some(&mut one.revoked), None),
        [one, two, ..] => (Some(&mut one.revoked), Some(&mut two.revoked)),
    };
    loop {
        let (deadline, expired) = {
            let state = shared.lock();
            next_deadline(&state, shared.linked_at, &timings)
        };
        if let Some(cmd) = expired {
            shared.decide(cmd);
            return;
        }
        tokio::select! {
            biased;
            _ = closed(&mut close) => return,
            changed = async { a.as_mut().expect("guarded").changed().await }, if a.is_some() => {
                if changed.is_err() {
                    a = None;
                } else if *a.as_ref().expect("guarded").borrow() {
                    shared.decide(CloseCmd::both(4401, "SESSION_INVALID"));
                    return;
                }
            }
            changed = async { b.as_mut().expect("guarded").changed().await }, if b.is_some() => {
                if changed.is_err() {
                    b = None;
                } else if *b.as_ref().expect("guarded").borrow() {
                    shared.decide(CloseCmd::both(4401, "SESSION_INVALID"));
                    return;
                }
            }
            _ = shared.changed.notified() => {}
            _ = sleep_until(deadline) => {}
        }
    }
}

/// The earliest timer of the link, or the close it calls for if one has
/// already expired.
fn next_deadline(
    state: &PumpState,
    linked_at: Instant,
    timings: &LinkTimings,
) -> (Instant, Option<CloseCmd>) {
    let now = Instant::now();
    let mut candidates = vec![(
        linked_at + timings.lifetime,
        CloseCmd::both(4408, "LIFETIME"),
    )];
    if state.frames.handshake_over() {
        if state.frames.live_channels() == 0 {
            candidates.push((
                state.idle_since + timings.idle_timeout,
                CloseCmd::both(4408, "IDLE"),
            ));
        }
    } else {
        candidates.push((
            linked_at + timings.handshake_cap,
            CloseCmd::both(4408, "HANDSHAKE_TIMEOUT"),
        ));
    }
    for seen in state.last_seen {
        candidates.push((
            seen + timings.pong_timeout,
            CloseCmd::both(4408, "PONG_TIMEOUT"),
        ));
    }
    let (deadline, cmd) = candidates
        .into_iter()
        .min_by_key(|(deadline, _)| *deadline)
        .expect("lifetime is always a candidate");
    (deadline, (deadline <= now).then_some(cmd))
}

#[cfg(test)]
pub(crate) mod tests {
    use std::{
        pin::Pin,
        sync::atomic::AtomicBool,
        task::{Context, Poll},
    };

    use axum::body::Bytes;
    use tokio::sync::mpsc;

    use super::*;
    use crate::remote_link::frame::{FrameType, Header, encode};

    /// An in-memory WebSocket. The server end's sink can be blocked to model
    /// a reader that stopped reading.
    pub(crate) struct MemorySocket {
        incoming: mpsc::Receiver<Result<Message, axum::Error>>,
        outgoing: mpsc::UnboundedSender<Message>,
        blocked: Arc<AtomicBool>,
        pulled: Arc<AtomicU64>,
    }

    pub(crate) struct ClientEnd {
        pub to_server: mpsc::Sender<Result<Message, axum::Error>>,
        pub from_server: mpsc::UnboundedReceiver<Message>,
        pub blocked: Arc<AtomicBool>,
        /// Messages the server has read from this client.
        pub pulled: Arc<AtomicU64>,
    }

    pub(crate) fn socket_pair(capacity: usize) -> (MemorySocket, ClientEnd) {
        let (to_server, incoming) = mpsc::channel(capacity);
        let (outgoing, from_server) = mpsc::unbounded_channel();
        let blocked = Arc::new(AtomicBool::new(false));
        let pulled = Arc::new(AtomicU64::new(0));
        (
            MemorySocket {
                incoming,
                outgoing,
                blocked: blocked.clone(),
                pulled: pulled.clone(),
            },
            ClientEnd {
                to_server,
                from_server,
                blocked,
                pulled,
            },
        )
    }

    impl Stream for MemorySocket {
        type Item = Result<Message, axum::Error>;

        fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
            let polled = self.incoming.poll_recv(cx);
            if let Poll::Ready(Some(_)) = &polled {
                self.pulled.fetch_add(1, Ordering::SeqCst);
            }
            polled
        }
    }

    impl Sink<Message> for MemorySocket {
        type Error = axum::Error;

        fn poll_ready(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<Result<(), Self::Error>> {
            if self.blocked.load(Ordering::SeqCst) {
                // Never woken: only a timeout or a close ends the wait.
                Poll::Pending
            } else {
                Poll::Ready(Ok(()))
            }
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

    impl ClientEnd {
        pub(crate) async fn send_frame(
            &self,
            frame_type: FrameType,
            channel_id: u32,
            seq: u64,
            body: &[u8],
        ) {
            let message = encode(
                Header {
                    frame_type,
                    channel_id,
                    seq,
                },
                body,
            );
            self.to_server
                .send(Ok(Message::Binary(Bytes::from(message))))
                .await
                .expect("server reads");
        }

        pub(crate) async fn send(&self, message: Message) {
            self.to_server
                .send(Ok(message))
                .await
                .expect("server reads");
        }

        /// The next non-ping message from the server.
        pub(crate) async fn next(&mut self) -> Message {
            loop {
                match self.from_server.recv().await.expect("server open") {
                    Message::Ping(_) => continue,
                    message => return message,
                }
            }
        }

        pub(crate) async fn expect_frame(&mut self) -> (Header, Vec<u8>) {
            match self.next().await {
                Message::Binary(bytes) => {
                    let (header, body) = frame::parse(&bytes).expect("valid frame");
                    (header, body.to_vec())
                }
                other => panic!("expected a binary frame, got {other:?}"),
            }
        }

        pub(crate) async fn expect_close(&mut self) -> u16 {
            loop {
                match self.next().await {
                    Message::Close(Some(frame)) => return frame.code,
                    Message::Close(None) => panic!("close without a code"),
                    _ => continue,
                }
            }
        }

        /// Whether the server sent anything but pings so far.
        pub(crate) fn quiet(&mut self) -> bool {
            loop {
                match self.from_server.try_recv() {
                    Ok(Message::Ping(_)) => continue,
                    Ok(_) => return false,
                    Err(_) => return true,
                }
            }
        }
    }

    struct Harness {
        requester: ClientEnd,
        target: ClientEnd,
        close_tx: Arc<watch::Sender<Option<CloseCmd>>>,
        task: tokio::task::JoinHandle<CloseCmd>,
        counters: Arc<LinkCounters>,
    }

    fn start(sessions: Vec<SessionWatch>) -> Harness {
        let (requester_socket, requester) = socket_pair(64);
        let (target_socket, target) = socket_pair(64);
        let close_tx = Arc::new(watch::channel(None).0);
        let counters = Arc::new(LinkCounters::default());
        let context = PumpContext {
            link_id: Uuid::new_v4(),
            close_tx: close_tx.clone(),
            sessions,
            counters: counters.clone(),
            bytes_total: Arc::new(AtomicU64::new(0)),
            timings: LinkTimings::default(),
        };
        let task = tokio::spawn(run(requester_socket, target_socket, context));
        Harness {
            requester,
            target,
            close_tx,
            task,
            counters,
        }
    }

    use FrameType::*;

    /// Both sides finish a handshake and the requester opens channel 1.
    async fn handshake(harness: &mut Harness) {
        harness
            .requester
            .send_frame(Hello, 0, 0, b"{\"msg\":\"client_hello\"}")
            .await;
        assert_eq!(harness.target.expect_frame().await.0.frame_type, Hello);
        harness
            .target
            .send_frame(Hello, 0, 0, b"{\"msg\":\"target_hello\"}")
            .await;
        assert_eq!(harness.requester.expect_frame().await.0.frame_type, Hello);
        harness
            .requester
            .send_frame(Open, 1, 1, b"sealed-open")
            .await;
        assert_eq!(harness.target.expect_frame().await.0.frame_type, Open);
        harness
            .target
            .send_frame(Accept, 1, 1, b"sealed-accept")
            .await;
        assert_eq!(harness.requester.expect_frame().await.0.frame_type, Accept);
    }

    #[tokio::test(start_paused = true)]
    async fn remote_link_pump_forwards_every_frame_in_order_and_counts_bytes() {
        let mut harness = start(Vec::new());
        handshake(&mut harness).await;
        for seq in 2..20 {
            harness
                .requester
                .send_frame(Data, 1, seq, &[seq as u8; 100])
                .await;
        }
        for seq in 2..20 {
            let (header, body) = harness.target.expect_frame().await;
            assert_eq!((header.frame_type, header.seq), (Data, seq));
            assert_eq!(body, vec![seq as u8; 100]);
        }
        harness.target.send_frame(Window, 1, 2, &[0, 1, 0, 0]).await;
        assert_eq!(harness.requester.expect_frame().await.0.frame_type, Window);
        assert_eq!(
            harness.counters.to_target.load(Ordering::Relaxed),
            (14 + 22) + 14 + 11 + 18 * (14 + 100)
        );
        assert_eq!(harness.counters.channels_open.load(Ordering::Relaxed), 1);
        decide(&harness.close_tx, CloseCmd::both(4410, "DELETED"));
        assert_eq!(harness.requester.expect_close().await, 4410);
        assert_eq!(harness.target.expect_close().await, 4410);
        assert_eq!(harness.task.await.unwrap().reason, "DELETED");
    }

    #[tokio::test(start_paused = true)]
    async fn remote_link_pump_violations_close_both_sides_with_4400() {
        // Text after linked.
        let mut harness = start(Vec::new());
        harness.requester.send(Message::Text("{}".into())).await;
        assert_eq!(harness.requester.expect_close().await, 4400);
        assert_eq!(harness.target.expect_close().await, 4400);

        // A seq gap.
        let mut harness = start(Vec::new());
        harness.requester.send_frame(Hello, 0, 0, b"a").await;
        harness.target.expect_frame().await;
        harness.requester.send_frame(Hello, 0, 2, b"b").await;
        assert_eq!(harness.target.expect_close().await, 4400);
        assert_eq!(harness.requester.expect_close().await, 4400);

        // A duplicate seq is never forwarded.
        let mut harness = start(Vec::new());
        harness.target.send_frame(Hello, 0, 0, b"a").await;
        harness.requester.expect_frame().await;
        harness.target.send_frame(Hello, 0, 0, b"a").await;
        assert_eq!(harness.requester.expect_close().await, 4400);
        assert_eq!(harness.target.expect_close().await, 4400);

        // OPEN from the target.
        let mut harness = start(Vec::new());
        harness.target.send_frame(Open, 1, 0, b"x").await;
        assert_eq!(harness.requester.expect_close().await, 4400);

        // An oversized message.
        let mut harness = start(Vec::new());
        harness
            .requester
            .send(Message::Binary(Bytes::from(vec![1_u8; MAX_MESSAGE + 1])))
            .await;
        assert_eq!(harness.requester.expect_close().await, 4400);
        assert!(harness.target.expect_close().await == 4400);
    }

    #[tokio::test(start_paused = true)]
    async fn remote_link_pump_link_close_copies_the_senders_close_code() {
        for (sender_code, expected) in [
            (4403, 4403),
            (1000, 1000),
            (4408, 4408),
            (4404, 4410),
            (4429, 4410),
        ] {
            let mut harness = start(Vec::new());
            handshake(&mut harness).await;
            harness.target.send_frame(LinkClose, 0, 2, b"sealed").await;
            let (header, body) = harness.requester.expect_frame().await;
            assert_eq!(
                (header.frame_type, body.as_slice()),
                (LinkClose, &b"sealed"[..])
            );
            harness
                .target
                .send(Message::Close(Some(CloseFrame {
                    code: sender_code,
                    reason: "".into(),
                })))
                .await;
            assert_eq!(
                harness.requester.expect_close().await,
                expected,
                "sender {sender_code}"
            );
            harness.task.await.unwrap();
            assert!(harness.target.quiet(), "the sender gets no second close");
        }
        // Without LINK_CLOSE, a peer close becomes 4410 even for 4403.
        let mut harness = start(Vec::new());
        handshake(&mut harness).await;
        harness
            .requester
            .send(Message::Close(Some(CloseFrame {
                code: 4403,
                reason: "".into(),
            })))
            .await;
        assert_eq!(harness.target.expect_close().await, 4410);
        // A socket that vanishes without a close frame: 4410 to the peer.
        let mut harness = start(Vec::new());
        handshake(&mut harness).await;
        drop(harness.target.to_server);
        assert_eq!(harness.requester.expect_close().await, 4410);
        // Anything after LINK_CLOSE from the same side is a violation, and a
        // sender that never closes is closed after the grace period.
        let mut harness = start(Vec::new());
        handshake(&mut harness).await;
        harness
            .requester
            .send_frame(LinkClose, 0, 2, b"sealed")
            .await;
        harness.target.expect_frame().await;
        harness.requester.send_frame(Ctrl, 0, 3, b"late").await;
        assert_eq!(harness.target.expect_close().await, 4400);
        let mut harness = start(Vec::new());
        handshake(&mut harness).await;
        harness
            .requester
            .send_frame(LinkClose, 0, 2, b"sealed")
            .await;
        harness.target.expect_frame().await;
        let started = Instant::now();
        assert_eq!(harness.requester.expect_close().await, 4408);
        assert_eq!(harness.target.expect_close().await, 4410);
        assert!(started.elapsed() >= Duration::from_secs(5));
    }

    /// Answers server pings so liveness does not interfere with the timers
    /// under test.
    fn keep_alive(mut end: ClientEnd) -> tokio::task::JoinHandle<(ClientEnd, Vec<Message>)> {
        tokio::spawn(async move {
            let mut seen = Vec::new();
            while let Some(message) = end.from_server.recv().await {
                match message {
                    Message::Ping(payload) => {
                        if end
                            .to_server
                            .send(Ok(Message::Pong(payload)))
                            .await
                            .is_err()
                        {
                            break;
                        }
                    }
                    Message::Close(frame) => {
                        seen.push(Message::Close(frame));
                        break;
                    }
                    other => seen.push(other),
                }
            }
            (end, seen)
        })
    }

    fn close_code(seen: &[Message]) -> Option<u16> {
        seen.iter().find_map(|message| match message {
            Message::Close(Some(frame)) => Some(frame.code),
            _ => None,
        })
    }

    #[tokio::test(start_paused = true)]
    async fn remote_link_pump_handshake_phase_survives_100s_and_ends_at_150s() {
        let harness = start(Vec::new());
        harness
            .requester
            .send_frame(Hello, 0, 0, b"client_hello")
            .await;
        let requester = keep_alive(harness.requester);
        let target = keep_alive(harness.target);
        // A PIN typed after 100 s still lands: the link is alive.
        tokio::time::sleep(Duration::from_secs(100)).await;
        assert!(!harness.task.is_finished());
        tokio::time::sleep(Duration::from_secs(49)).await;
        assert!(!harness.task.is_finished());
        tokio::time::sleep(Duration::from_secs(2)).await;
        let cmd = harness.task.await.unwrap();
        assert_eq!(cmd.reason, "HANDSHAKE_TIMEOUT");
        let (_, seen) = requester.await.unwrap();
        assert_eq!(close_code(&seen), Some(4408));
        let (_, seen) = target.await.unwrap();
        assert_eq!(close_code(&seen), Some(4408));
    }

    #[tokio::test(start_paused = true)]
    async fn remote_link_pump_idle_timer_starts_after_the_handshake_and_waits_for_no_channels() {
        let mut harness = start(Vec::new());
        handshake(&mut harness).await;
        let started = Instant::now();
        let requester_tx = harness.requester.to_server.clone();
        let target_tx = harness.target.to_server.clone();
        let requester = keep_alive(harness.requester);
        let target = keep_alive(harness.target);
        // A channel is open: no idle close however long it stays.
        tokio::time::sleep(Duration::from_secs(300)).await;
        assert!(!harness.task.is_finished());
        // Close it from both sides: now 120 s without channels closes.
        let close = |seq| {
            Message::Binary(Bytes::from(encode(
                Header {
                    frame_type: Close,
                    channel_id: 1,
                    seq,
                },
                b"c",
            )))
        };
        requester_tx.send(Ok(close(2))).await.unwrap();
        target_tx.send(Ok(close(2))).await.unwrap();
        tokio::time::sleep(Duration::from_secs(119)).await;
        assert!(!harness.task.is_finished());
        tokio::time::sleep(Duration::from_secs(2)).await;
        assert_eq!(harness.task.await.unwrap().reason, "IDLE");
        assert!(started.elapsed() >= Duration::from_secs(420));
        assert_eq!(close_code(&requester.await.unwrap().1), Some(4408));
        assert_eq!(close_code(&target.await.unwrap().1), Some(4408));
    }

    #[tokio::test(start_paused = true)]
    async fn remote_link_pump_closes_a_silent_socket_after_75s() {
        let harness = start(Vec::new());
        // Only the requester answers pings.
        let requester = keep_alive(harness.requester);
        let started = Instant::now();
        let cmd = harness.task.await.unwrap();
        assert_eq!(cmd.reason, "PONG_TIMEOUT");
        assert!(started.elapsed() >= Duration::from_secs(75));
        assert!(started.elapsed() < Duration::from_secs(80));
        assert_eq!(close_code(&requester.await.unwrap().1), Some(4408));
    }

    #[tokio::test(start_paused = true)]
    async fn remote_link_pump_slow_reader_stalls_the_writer_without_buffering() {
        let mut harness = start(Vec::new());
        handshake(&mut harness).await;
        let pulled_before = harness.requester.pulled.load(Ordering::SeqCst);
        harness.target.blocked.store(true, Ordering::SeqCst);
        // The requester keeps writing; only one frame may be in flight.
        for seq in 2..40 {
            if harness
                .requester
                .to_server
                .try_send(Ok(Message::Binary(Bytes::from(encode(
                    Header {
                        frame_type: Data,
                        channel_id: 1,
                        seq,
                    },
                    &[7; 32_768],
                )))))
                .is_err()
            {
                break;
            }
        }
        tokio::time::sleep(Duration::from_secs(10)).await;
        let pulled = harness.requester.pulled.load(Ordering::SeqCst) - pulled_before;
        assert_eq!(pulled, 1, "the server holds exactly the frame in flight");
        assert_eq!(
            harness.counters.to_target.load(Ordering::Relaxed),
            (14 + 22) + 14 + 11
        );
        // The stalled write times out after 30 s and closes the link.
        let cmd = harness.task.await.unwrap();
        assert_eq!(cmd.reason, "WRITE_TIMEOUT");
        assert_eq!(harness.requester.expect_close().await, 4408);
    }

    #[tokio::test(start_paused = true)]
    async fn remote_link_pump_session_revocation_closes_with_4401() {
        let (sender, revoked) = watch::channel(false);
        let watch = SessionWatch {
            revoked,
            guard: Box::new(()),
        };
        let mut harness = start(vec![watch]);
        handshake(&mut harness).await;
        sender.send_replace(true);
        assert_eq!(harness.requester.expect_close().await, 4401);
        assert_eq!(harness.target.expect_close().await, 4401);
        assert_eq!(harness.task.await.unwrap().reason, "SESSION_INVALID");
    }
}
