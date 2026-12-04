//! The 14-byte link frame header and the per-link frame rules the server
//! enforces without decrypting anything (protocol §9.2, §9.3).
//!
//! `LinkFrames::accept` is called for every binary frame before it is
//! forwarded. It checks the header, the per-direction `seq`, the handshake
//! phase and the channel state machine. Anything it refuses is a violation
//! that closes the whole link with `4400`; it never asks the caller to drop a
//! single frame.

use std::collections::{HashMap, VecDeque};

pub(crate) const VERSION: u8 = 0x01;
pub(crate) const HEADER_LEN: usize = 14;
/// A payload of up to 32 KiB plus the 16-byte AEAD tag.
pub(crate) const MAX_BODY: usize = 32_784;
pub(crate) const MAX_PAYLOAD: usize = 32_768;
/// Largest WebSocket message accepted on a link socket.
pub(crate) const MAX_MESSAGE: usize = 36_864;
/// Channels open or pending at the same time.
pub(crate) const MAX_OPEN_CHANNELS: usize = 16;
pub(crate) const MAX_CHANNEL_ID: u32 = 0x7FFF_FFFF;
/// Rejected channels remembered for a crossing requester CLOSE (§9.3 rule 5).
const REJECTED_MEMORY: usize = 64;
/// Disjoint runs of used channel ids. Sequential allocation needs one; the
/// cap bounds memory against a requester that scatters ids on purpose.
const MAX_USED_RUNS: usize = 4096;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) enum FrameType {
    Hello,
    Open,
    Accept,
    Reject,
    Data,
    Window,
    Close,
    Ctrl,
    Ping,
    Pong,
    LinkClose,
}

impl FrameType {
    pub(crate) fn from_byte(byte: u8) -> Option<Self> {
        Some(match byte {
            0x01 => Self::Hello,
            0x02 => Self::Open,
            0x03 => Self::Accept,
            0x04 => Self::Reject,
            0x05 => Self::Data,
            0x06 => Self::Window,
            0x07 => Self::Close,
            0x08 => Self::Ctrl,
            0x09 => Self::Ping,
            0x0A => Self::Pong,
            0x0F => Self::LinkClose,
            _ => return None,
        })
    }

    pub(crate) fn byte(self) -> u8 {
        match self {
            Self::Hello => 0x01,
            Self::Open => 0x02,
            Self::Accept => 0x03,
            Self::Reject => 0x04,
            Self::Data => 0x05,
            Self::Window => 0x06,
            Self::Close => 0x07,
            Self::Ctrl => 0x08,
            Self::Ping => 0x09,
            Self::Pong => 0x0A,
            Self::LinkClose => 0x0F,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Header {
    pub frame_type: FrameType,
    pub channel_id: u32,
    pub seq: u64,
}

/// Why a frame closed the link. Used for logs only; on the wire every
/// violation is `4400`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Violation {
    TooLarge,
    Truncated,
    Version,
    UnknownType,
    Sequence,
    ChannelZero,
    HandshakePhase,
    Direction,
    ChannelId,
    ChannelReused,
    TooManyChannels,
    ChannelState,
    AfterLinkClose,
    TextFrame,
}

impl Violation {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::TooLarge => "too_large",
            Self::Truncated => "truncated",
            Self::Version => "version",
            Self::UnknownType => "unknown_type",
            Self::Sequence => "sequence",
            Self::ChannelZero => "channel_zero",
            Self::HandshakePhase => "handshake_phase",
            Self::Direction => "direction",
            Self::ChannelId => "channel_id",
            Self::ChannelReused => "channel_reused",
            Self::TooManyChannels => "too_many_channels",
            Self::ChannelState => "channel_state",
            Self::AfterLinkClose => "after_link_close",
            Self::TextFrame => "text_frame",
        }
    }
}

/// Splits a binary message into its header and body.
pub(crate) fn parse(message: &[u8]) -> Result<(Header, &[u8]), Violation> {
    if message.len() > MAX_MESSAGE {
        return Err(Violation::TooLarge);
    }
    if message.len() < HEADER_LEN {
        return Err(Violation::Truncated);
    }
    if message[0] != VERSION {
        return Err(Violation::Version);
    }
    let frame_type = FrameType::from_byte(message[1]).ok_or(Violation::UnknownType)?;
    let channel_id = u32::from_be_bytes(message[2..6].try_into().expect("4 bytes"));
    let seq = u64::from_be_bytes(message[6..14].try_into().expect("8 bytes"));
    let body = &message[HEADER_LEN..];
    if body.len() > MAX_BODY {
        return Err(Violation::TooLarge);
    }
    Ok((
        Header {
            frame_type,
            channel_id,
            seq,
        },
        body,
    ))
}

pub(crate) fn encode(header: Header, body: &[u8]) -> Vec<u8> {
    let mut message = Vec::with_capacity(HEADER_LEN + body.len());
    message.push(VERSION);
    message.push(header.frame_type.byte());
    message.extend_from_slice(&header.channel_id.to_be_bytes());
    message.extend_from_slice(&header.seq.to_be_bytes());
    message.extend_from_slice(body);
    message
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) enum Side {
    Requester,
    Target,
}

impl Side {
    pub(crate) fn other(self) -> Self {
        match self {
            Self::Requester => Self::Target,
            Self::Target => Self::Requester,
        }
    }

    pub(crate) fn index(self) -> usize {
        match self {
            Self::Requester => 0,
            Self::Target => 1,
        }
    }

    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Requester => "requester",
            Self::Target => "target",
        }
    }
}

/// `pending → open → closing(by r|t) → closed`, with REJECT ending a pending
/// channel. A channel that reached `closed` is removed; its id stays used.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Channel {
    Pending { closed_by: Option<Side> },
    Open { closed_by: Option<Side> },
}

/// Channel ids ever used on a link, as sorted inclusive runs of `k` where
/// `id = 2k + 1`.
#[derive(Debug, Default)]
struct UsedIds {
    runs: Vec<(u32, u32)>,
}

impl UsedIds {
    fn contains(&self, k: u32) -> bool {
        let index = self.runs.partition_point(|(_, end)| *end < k);
        self.runs.get(index).is_some_and(|(start, _)| *start <= k)
    }

    /// Inserts `k`; `false` when the run budget is exhausted.
    fn insert(&mut self, k: u32) -> bool {
        let index = self
            .runs
            .partition_point(|(_, end)| end.saturating_add(1) < k);
        let joins_next = self
            .runs
            .get(index)
            .is_some_and(|(start, _)| *start <= k.saturating_add(1));
        if joins_next {
            let (start, end) = self.runs[index];
            let start = start.min(k);
            let end = end.max(k);
            self.runs[index] = (start, end);
            // The extended run may now touch the following one.
            if let Some(&(next_start, next_end)) = self.runs.get(index + 1)
                && next_start <= end.saturating_add(1)
            {
                self.runs[index] = (start, end.max(next_end));
                self.runs.remove(index + 1);
            }
            return true;
        }
        if self.runs.len() >= MAX_USED_RUNS {
            return false;
        }
        self.runs.insert(index, (k, k));
        true
    }
}

/// What a valid frame changed, for the pump's bookkeeping.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Accepted {
    /// The live channel count changed.
    pub channels_changed: bool,
    /// This side left the handshake phase with this frame.
    pub left_handshake: bool,
    /// The frame is a LINK_CLOSE; `Some(true)` when it was sent during the
    /// sender's handshake phase (plaintext body).
    pub link_close: Option<bool>,
}

/// Per-link frame state shared by both directions.
#[derive(Debug, Default)]
pub(crate) struct LinkFrames {
    next_seq: [u64; 2],
    left_handshake: [bool; 2],
    link_closed: [bool; 2],
    channels: HashMap<u32, Channel>,
    rejected: VecDeque<u32>,
    used: UsedIds,
}

impl LinkFrames {
    /// Channels open, pending or half-closed.
    pub(crate) fn live_channels(&self) -> usize {
        self.channels.len()
    }

    /// Both sides have sent a non-HELLO frame.
    pub(crate) fn handshake_over(&self) -> bool {
        self.left_handshake[0] && self.left_handshake[1]
    }

    /// The `seq` the next frame from `side` must carry.
    pub(crate) fn next_seq(&self, side: Side) -> u64 {
        self.next_seq[side.index()]
    }

    /// Validates one frame from `side` and applies it.
    pub(crate) fn accept(&mut self, side: Side, header: &Header) -> Result<Accepted, Violation> {
        let s = side.index();
        if header.seq != self.next_seq[s] {
            return Err(Violation::Sequence);
        }
        if self.link_closed[s] {
            return Err(Violation::AfterLinkClose);
        }
        self.next_seq[s] = self.next_seq[s].checked_add(1).ok_or(Violation::Sequence)?;
        let channel = header.channel_id;
        let mut accepted = Accepted::default();
        if header.frame_type == FrameType::Hello {
            if channel != 0 {
                return Err(Violation::ChannelZero);
            }
            if self.left_handshake[s] {
                return Err(Violation::HandshakePhase);
            }
            return Ok(accepted);
        }
        let was_in_handshake = !self.left_handshake[s];
        if was_in_handshake {
            // §9.3 rule 1: what may end each side's handshake phase. A
            // LINK_CLOSE may end the link at any time.
            let allowed = match (side, header.frame_type) {
                (_, FrameType::LinkClose) => true,
                (_, FrameType::Ctrl) => channel == 0,
                (Side::Requester, FrameType::Open) => true,
                (Side::Target, FrameType::Accept | FrameType::Reject) => true,
                _ => false,
            };
            if !allowed {
                return Err(Violation::HandshakePhase);
            }
            self.left_handshake[s] = true;
            accepted.left_handshake = true;
        }
        let before = self.channels.len();
        match header.frame_type {
            FrameType::Hello => unreachable!("handled above"),
            FrameType::Ping | FrameType::Pong => {
                if channel != 0 {
                    return Err(Violation::ChannelZero);
                }
            }
            FrameType::LinkClose => {
                if channel != 0 {
                    return Err(Violation::ChannelZero);
                }
                self.link_closed[s] = true;
                accepted.link_close = Some(was_in_handshake);
            }
            FrameType::Ctrl if channel == 0 => {}
            FrameType::Open => self.open(side, channel)?,
            FrameType::Accept | FrameType::Reject => {
                self.answer(side, channel, header.frame_type == FrameType::Accept)?;
            }
            FrameType::Data | FrameType::Window | FrameType::Ctrl => {
                match self.channels.get(&channel) {
                    Some(Channel::Open { closed_by }) if *closed_by != Some(side) => {}
                    _ => return Err(Violation::ChannelState),
                }
            }
            FrameType::Close => self.close(side, channel)?,
        }
        accepted.channels_changed = before != self.channels.len();
        Ok(accepted)
    }

    fn open(&mut self, side: Side, channel: u32) -> Result<(), Violation> {
        if side != Side::Requester {
            return Err(Violation::Direction);
        }
        if channel == 0 || channel > MAX_CHANNEL_ID || channel % 2 == 0 {
            return Err(Violation::ChannelId);
        }
        let k = (channel - 1) / 2;
        if self.used.contains(k) {
            return Err(Violation::ChannelReused);
        }
        if self.channels.len() >= MAX_OPEN_CHANNELS {
            return Err(Violation::TooManyChannels);
        }
        if !self.used.insert(k) {
            return Err(Violation::TooManyChannels);
        }
        self.channels
            .insert(channel, Channel::Pending { closed_by: None });
        Ok(())
    }

    fn answer(&mut self, side: Side, channel: u32, accept: bool) -> Result<(), Violation> {
        if side != Side::Target {
            return Err(Violation::Direction);
        }
        let closed_by = match self.channels.get(&channel) {
            Some(Channel::Pending { closed_by }) if *closed_by != Some(Side::Target) => *closed_by,
            _ => return Err(Violation::ChannelState),
        };
        if accept {
            self.channels.insert(channel, Channel::Open { closed_by });
        } else {
            self.channels.remove(&channel);
            if closed_by.is_none() {
                // A requester CLOSE may already be crossing this REJECT.
                if self.rejected.len() >= REJECTED_MEMORY {
                    self.rejected.pop_front();
                }
                self.rejected.push_back(channel);
            }
        }
        Ok(())
    }

    fn close(&mut self, side: Side, channel: u32) -> Result<(), Violation> {
        if channel == 0 {
            return Err(Violation::ChannelZero);
        }
        match self.channels.get(&channel).copied() {
            Some(Channel::Pending { closed_by: None }) => {
                self.channels.insert(
                    channel,
                    Channel::Pending {
                        closed_by: Some(side),
                    },
                );
            }
            Some(Channel::Open { closed_by: None }) => {
                self.channels.insert(
                    channel,
                    Channel::Open {
                        closed_by: Some(side),
                    },
                );
            }
            Some(
                Channel::Pending {
                    closed_by: Some(by),
                }
                | Channel::Open {
                    closed_by: Some(by),
                },
            ) if by != side => {
                self.channels.remove(&channel);
            }
            Some(_) => return Err(Violation::ChannelState),
            None => {
                // The one CLOSE that crossed the target's REJECT.
                let position = self.rejected.iter().position(|id| *id == channel);
                match position {
                    Some(index) if side == Side::Requester => {
                        self.rejected.remove(index);
                    }
                    _ => return Err(Violation::ChannelState),
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn h(frame_type: FrameType, channel_id: u32, seq: u64) -> Header {
        Header {
            frame_type,
            channel_id,
            seq,
        }
    }

    /// Feeds frames, tracking each side's seq automatically.
    struct Feed {
        frames: LinkFrames,
    }

    impl Feed {
        fn new() -> Self {
            let mut feed = Self {
                frames: LinkFrames::default(),
            };
            // Both sides finish a handshake.
            feed.ok(Side::Requester, FrameType::Hello, 0);
            feed.ok(Side::Target, FrameType::Hello, 0);
            feed
        }

        fn send(
            &mut self,
            side: Side,
            frame_type: FrameType,
            channel: u32,
        ) -> Result<Accepted, Violation> {
            let seq = self.frames.next_seq(side);
            self.frames.accept(side, &h(frame_type, channel, seq))
        }

        fn ok(&mut self, side: Side, frame_type: FrameType, channel: u32) -> Accepted {
            self.send(side, frame_type, channel)
                .unwrap_or_else(|violation| {
                    panic!("{side:?} {frame_type:?} {channel}: {violation:?}")
                })
        }

        fn bad(&mut self, side: Side, frame_type: FrameType, channel: u32) -> Violation {
            self.send(side, frame_type, channel)
                .expect_err("frame must be a violation")
        }
    }

    use FrameType::*;
    use Side::{Requester as R, Target as T};

    #[test]
    fn remote_link_header_round_trips_and_rejects_malformed_frames() {
        let header = h(Data, 7, 0x0102_0304_0506_0708);
        let message = encode(header, b"body");
        assert_eq!(message.len(), HEADER_LEN + 4);
        assert_eq!(&message[..6], &[1, 5, 0, 0, 0, 7]);
        assert_eq!(parse(&message), Ok((header, &b"body"[..])));
        assert_eq!(parse(&message[..13]), Err(Violation::Truncated));
        let mut wrong_version = message.clone();
        wrong_version[0] = 2;
        assert_eq!(parse(&wrong_version), Err(Violation::Version));
        let mut unknown = message.clone();
        unknown[1] = 0x0B;
        assert_eq!(parse(&unknown), Err(Violation::UnknownType));
        let max = encode(header, &vec![0; MAX_BODY]);
        assert!(parse(&max).is_ok());
        let over = encode(header, &vec![0; MAX_BODY + 1]);
        assert_eq!(parse(&over), Err(Violation::TooLarge));
        assert_eq!(parse(&vec![1; MAX_MESSAGE + 1]), Err(Violation::TooLarge));
    }

    #[test]
    fn remote_link_seq_is_per_direction_and_strict() {
        let mut frames = LinkFrames::default();
        frames.accept(R, &h(Hello, 0, 0)).unwrap();
        frames.accept(T, &h(Hello, 0, 0)).unwrap();
        frames.accept(R, &h(Hello, 0, 1)).unwrap();
        assert_eq!(
            frames.accept(R, &h(Hello, 0, 1)),
            Err(Violation::Sequence),
            "duplicate"
        );
        let mut frames = LinkFrames::default();
        assert_eq!(
            frames.accept(R, &h(Hello, 0, 1)),
            Err(Violation::Sequence),
            "gap"
        );
        let mut frames = LinkFrames::default();
        frames.accept(T, &h(Hello, 0, 0)).unwrap();
        frames.accept(T, &h(Hello, 0, 1)).unwrap();
        assert_eq!(
            frames.accept(T, &h(Hello, 0, 0)),
            Err(Violation::Sequence),
            "decrease"
        );
    }

    #[test]
    fn remote_link_hello_only_before_the_first_other_frame_of_that_side() {
        let mut feed = Feed::new();
        feed.ok(R, Hello, 0);
        assert_eq!(feed.bad(R, Hello, 3), Violation::ChannelZero);
        let mut feed = Feed::new();
        assert!(!feed.frames.handshake_over());
        let accepted = feed.ok(T, Ctrl, 0);
        assert!(accepted.left_handshake);
        assert!(!feed.frames.handshake_over());
        assert_eq!(feed.bad(T, Hello, 0), Violation::HandshakePhase);
        feed.ok(R, Hello, 0);
        feed.ok(R, Open, 1);
        assert!(feed.frames.handshake_over());
        assert_eq!(feed.bad(R, Hello, 0), Violation::HandshakePhase);
    }

    #[test]
    fn remote_link_open_rules_direction_parity_reuse_and_cap() {
        let mut feed = Feed::new();
        feed.ok(T, Ctrl, 0);
        assert_eq!(
            feed.bad(T, Open, 1),
            Violation::Direction,
            "OPEN from the target"
        );
        let mut feed = Feed::new();
        assert_eq!(feed.bad(R, Open, 2), Violation::ChannelId, "even id");
        let mut feed = Feed::new();
        assert_eq!(feed.bad(R, Open, 0), Violation::ChannelId);
        let mut feed = Feed::new();
        assert_eq!(feed.bad(R, Open, MAX_CHANNEL_ID + 2), Violation::ChannelId);
        let mut feed = Feed::new();
        feed.ok(R, Open, MAX_CHANNEL_ID);
        let mut feed = Feed::new();
        for index in 0..MAX_OPEN_CHANNELS as u32 {
            feed.ok(R, Open, 2 * index + 1);
        }
        assert_eq!(feed.frames.live_channels(), 16);
        assert_eq!(
            feed.bad(R, Open, 99),
            Violation::TooManyChannels,
            "17th channel"
        );

        let mut feed = Feed::new();
        feed.ok(R, Open, 5);
        feed.ok(T, Reject, 5);
        assert_eq!(feed.frames.live_channels(), 0);
        assert_eq!(feed.bad(R, Open, 5), Violation::ChannelReused);
    }

    #[test]
    fn remote_link_channel_lifecycle_and_half_close_races() {
        let mut feed = Feed::new();
        feed.ok(R, Ctrl, 0);
        assert_eq!(
            feed.bad(R, Data, 1),
            Violation::ChannelState,
            "DATA before OPEN"
        );
        let mut feed = Feed::new();
        feed.ok(R, Open, 1);
        assert_eq!(
            feed.bad(R, Data, 1),
            Violation::ChannelState,
            "DATA while pending"
        );
        let mut feed = Feed::new();
        feed.ok(R, Open, 1);
        assert_eq!(
            feed.bad(R, Accept, 1),
            Violation::Direction,
            "ACCEPT from the requester"
        );
        let mut feed = Feed::new();
        feed.ok(R, Open, 1);
        let accepted = feed.ok(T, Accept, 1);
        assert!(!accepted.channels_changed);
        feed.ok(R, Data, 1);
        feed.ok(T, Data, 1);
        feed.ok(T, Window, 1);
        feed.ok(R, Ctrl, 1);
        // Requester closes; the target's in-flight DATA is still valid.
        feed.ok(R, Close, 1);
        assert_eq!(feed.bad(R, Data, 1), Violation::ChannelState);
        let mut feed2 = Feed::new();
        feed2.ok(R, Open, 1);
        feed2.ok(T, Accept, 1);
        feed2.ok(R, Close, 1);
        feed2.ok(T, Data, 1);
        feed2.ok(T, Window, 1);
        let closed = feed2.ok(T, Close, 1);
        assert!(closed.channels_changed);
        assert_eq!(feed2.frames.live_channels(), 0);
        assert_eq!(
            feed2.bad(T, Data, 1),
            Violation::ChannelState,
            "after closed"
        );
        let mut feed3 = Feed::new();
        feed3.ok(R, Open, 1);
        feed3.ok(T, Accept, 1);
        feed3.ok(R, Close, 1);
        assert_eq!(
            feed3.bad(R, Close, 1),
            Violation::ChannelState,
            "duplicate CLOSE"
        );

        // A requester CLOSE on a pending channel crossing the ACCEPT.
        let mut feed = Feed::new();
        feed.ok(R, Open, 3);
        feed.ok(R, Close, 3);
        feed.ok(T, Accept, 3);
        feed.ok(T, Data, 3);
        feed.ok(T, Close, 3);
        assert_eq!(feed.frames.live_channels(), 0);

        // A requester CLOSE before the REJECT: REJECT ends it.
        let mut feed = Feed::new();
        feed.ok(R, Open, 3);
        feed.ok(R, Close, 3);
        feed.ok(T, Reject, 3);
        assert_eq!(feed.bad(R, Close, 3), Violation::ChannelState);

        // A requester CLOSE crossing the REJECT is forwarded exactly once.
        let mut feed = Feed::new();
        feed.ok(R, Open, 3);
        feed.ok(T, Reject, 3);
        feed.ok(R, Close, 3);
        assert_eq!(feed.bad(R, Close, 3), Violation::ChannelState);
        let mut feed = Feed::new();
        feed.ok(R, Open, 3);
        feed.ok(T, Reject, 3);
        assert_eq!(
            feed.bad(T, Close, 3),
            Violation::ChannelState,
            "target after REJECT"
        );

        // The target may close a pending channel instead of rejecting it.
        let mut feed = Feed::new();
        feed.ok(T, Ctrl, 0);
        feed.ok(R, Open, 7);
        feed.ok(T, Close, 7);
        assert_eq!(feed.bad(T, Accept, 7), Violation::ChannelState);
        let mut feed = Feed::new();
        feed.ok(T, Ctrl, 0);
        feed.ok(R, Open, 7);
        feed.ok(T, Close, 7);
        feed.ok(R, Close, 7);
        assert_eq!(feed.frames.live_channels(), 0);
    }

    #[test]
    fn remote_link_first_frame_after_the_handshake_follows_rule_1() {
        for (side, frame_type, channel) in [
            (R, Ping, 0),
            (R, Pong, 0),
            (R, Data, 1),
            (R, Ctrl, 1),
            (R, Close, 1),
            (T, Ping, 0),
            (T, Open, 1),
            (T, Data, 1),
        ] {
            let mut feed = Feed::new();
            assert_eq!(
                feed.bad(side, frame_type, channel),
                Violation::HandshakePhase,
                "{side:?} {frame_type:?}"
            );
        }
        let mut feed = Feed::new();
        feed.ok(R, Ctrl, 0);
        feed.ok(T, Ctrl, 0);
        let mut feed = Feed::new();
        feed.ok(T, LinkClose, 0);
        let mut feed = Feed::new();
        assert_eq!(feed.bad(R, Ctrl, 3), Violation::HandshakePhase);
    }

    #[test]
    fn remote_link_channel_zero_frames_and_link_close() {
        let mut feed = Feed::new();
        feed.ok(R, Ctrl, 0);
        assert_eq!(feed.bad(R, Ping, 1), Violation::ChannelZero);
        let mut feed = Feed::new();
        feed.ok(R, Ctrl, 0);
        assert_eq!(feed.bad(R, Close, 0), Violation::ChannelZero);
        let mut feed = Feed::new();
        feed.ok(R, Ctrl, 0);
        feed.ok(T, Ctrl, 0);
        feed.ok(R, Ping, 0);
        feed.ok(T, Pong, 0);
        feed.ok(T, Ctrl, 0);
        let link_close = feed.ok(R, LinkClose, 0);
        assert_eq!(link_close.link_close, Some(false));
        assert_eq!(feed.bad(R, Ctrl, 0), Violation::AfterLinkClose);

        let mut frames = LinkFrames::default();
        frames.accept(T, &h(Hello, 0, 0)).unwrap();
        let during = frames.accept(T, &h(LinkClose, 0, 1)).unwrap();
        assert_eq!(during.link_close, Some(true), "handshake-phase LINK_CLOSE");
    }

    #[test]
    fn remote_link_used_ids_merge_runs_and_cap_fragmentation() {
        let mut used = UsedIds::default();
        for k in [0, 2, 1, 5, 4, 3] {
            assert!(used.insert(k));
        }
        assert_eq!(used.runs, vec![(0, 5)]);
        assert!(used.contains(3));
        assert!(!used.contains(6));
        let mut scattered = UsedIds::default();
        for index in 0..MAX_USED_RUNS as u32 {
            assert!(scattered.insert(index * 2));
        }
        assert!(!scattered.insert(u32::MAX - 1), "the run budget is bounded");
        assert!(scattered.insert(1), "filling a gap merges runs");
        assert_eq!(scattered.runs.len(), MAX_USED_RUNS - 1);
    }
}
