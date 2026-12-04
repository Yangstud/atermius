//! One-use WebSocket tickets kept in memory as SHA-256 hashes only
//! (protocol §5). A raw ticket exists only in the HTTP response that issued
//! it; consuming removes the record, so a replay finds nothing.

use std::{collections::HashMap, sync::Mutex};

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use rand::RngCore;
use sha2::{Digest, Sha256};

/// At most this many tickets are outstanding across the instance.
pub(crate) const MAX_OUTSTANDING_TICKETS: usize = 4096;
/// Ticket lifetime before the session-expiry cap.
pub(crate) const TICKET_TTL_SECONDS: i64 = 30;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum TicketError {
    /// The store holds `MAX_OUTSTANDING_TICKETS` live tickets.
    Busy,
}

struct Entry<R> {
    record: R,
    expires_at: i64,
}

pub(crate) struct TicketStore<R> {
    entries: Mutex<HashMap<[u8; 32], Entry<R>>>,
    capacity: usize,
}

impl<R> Default for TicketStore<R> {
    fn default() -> Self {
        Self::with_capacity(MAX_OUTSTANDING_TICKETS)
    }
}

/// `t43`: 32 bytes of canonical base64url without padding.
pub(crate) fn is_ticket(value: &str) -> bool {
    value.len() == 43
        && URL_SAFE_NO_PAD
            .decode(value)
            .is_ok_and(|bytes| bytes.len() == 32)
}

fn hash(raw: &str) -> [u8; 32] {
    Sha256::digest(raw.as_bytes()).into()
}

impl<R> TicketStore<R> {
    pub(crate) fn with_capacity(capacity: usize) -> Self {
        Self {
            entries: Mutex::new(HashMap::new()),
            capacity,
        }
    }

    /// Mints a fresh ticket for `record`, valid until `expires_at` (unix
    /// seconds). Returns the raw ticket, which the store does not keep.
    pub(crate) fn issue(
        &self,
        record: R,
        expires_at: i64,
        now: i64,
    ) -> Result<String, TicketError> {
        let mut entries = self.entries.lock().map_err(|_| TicketError::Busy)?;
        if entries.len() >= self.capacity {
            entries.retain(|_, entry| entry.expires_at > now);
            if entries.len() >= self.capacity {
                return Err(TicketError::Busy);
            }
        }
        loop {
            let mut raw = [0_u8; 32];
            rand::thread_rng().fill_bytes(&mut raw);
            let ticket = URL_SAFE_NO_PAD.encode(raw);
            let key = hash(&ticket);
            if let std::collections::hash_map::Entry::Vacant(slot) = entries.entry(key) {
                slot.insert(Entry { record, expires_at });
                return Ok(ticket);
            }
        }
    }

    /// Removes and returns the record of a live ticket. An unknown, consumed
    /// or expired ticket returns `None`; an expired record is dropped too.
    pub(crate) fn consume(&self, raw: &str, now: i64) -> Option<R> {
        if !is_ticket(raw) {
            return None;
        }
        let mut entries = self.entries.lock().ok()?;
        let entry = entries.remove(&hash(raw))?;
        (entry.expires_at > now).then_some(entry.record)
    }

    #[allow(dead_code)] // metrics and tests
    pub(crate) fn outstanding(&self) -> usize {
        self.entries
            .lock()
            .map(|entries| entries.len())
            .unwrap_or(0)
    }

    #[cfg(test)]
    pub(crate) fn holds_raw_value(&self, raw: &str) -> bool
    where
        R: std::fmt::Debug,
    {
        // Debug output of every record must not contain the raw ticket, and
        // the key is the hash, never the raw value.
        let entries = self.entries.lock().unwrap();
        entries.iter().any(|(key, entry)| {
            key.as_slice() == raw.as_bytes() || format!("{:?}", entry.record).contains(raw)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Debug, Clone, PartialEq, Eq)]
    struct Record(&'static str);

    #[test]
    fn tickets_are_one_use_hash_only_and_expire() {
        let store = TicketStore::default();
        let ticket = store.issue(Record("a"), 130, 100).unwrap();
        assert!(is_ticket(&ticket));
        assert!(!store.holds_raw_value(&ticket));
        assert_eq!(store.consume(&ticket, 101), Some(Record("a")));
        assert_eq!(store.consume(&ticket, 101), None, "replay finds nothing");

        let expired = store.issue(Record("b"), 130, 100).unwrap();
        assert_eq!(store.consume(&expired, 130), None);
        assert_eq!(store.outstanding(), 0, "the expired record is dropped");
        assert_eq!(store.consume("not-a-ticket", 100), None);
    }

    #[test]
    fn capacity_prunes_expired_entries_then_refuses() {
        let store = TicketStore::with_capacity(2);
        store.issue(Record("a"), 110, 100).unwrap();
        store.issue(Record("b"), 200, 100).unwrap();
        assert_eq!(store.issue(Record("c"), 200, 105), Err(TicketError::Busy));
        // At 111 the first entry has expired and is pruned to make room.
        store.issue(Record("c"), 200, 111).unwrap();
        assert_eq!(store.outstanding(), 2);
    }
}
