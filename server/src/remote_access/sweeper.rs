//! One batched session revalidation loop for every remote socket (design
//! §4.2): every 2 s, one read query per ≤ 500 bound sessions checks that the
//! login session is not revoked, its refresh has not expired, and its user and
//! device are active. Invalid sessions flip their `SessionWatch` and get
//! `RevocationEvent::SessionInvalid`.

use std::{
    collections::{HashMap, HashSet},
    sync::{
        Mutex, Weak,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

use chrono::{DateTime, Utc};
use sqlx::{QueryBuilder, Row, Sqlite, SqlitePool};
use tokio::sync::{Notify, watch};

use super::registry::HubInner;
use crate::remote_contracts::{RevocationEvent, SessionWatch};

pub(crate) const SWEEP_INTERVAL: Duration = Duration::from_secs(2);
pub(crate) const SWEEP_BATCH: usize = 500;

struct WatchEntry {
    sender: watch::Sender<bool>,
    refs: usize,
}

#[derive(Default)]
pub(crate) struct Sweeper {
    watches: Mutex<HashMap<String, WatchEntry>>,
    kick: Notify,
    started: AtomicBool,
}

/// Unregisters one watcher of a session when dropped.
pub(crate) struct WatchGuard {
    hub: Weak<HubInner>,
    session_id: String,
}

impl Drop for WatchGuard {
    fn drop(&mut self) {
        if let Some(hub) = self.hub.upgrade() {
            hub.sweeper.release(&self.session_id);
        }
    }
}

impl Sweeper {
    pub(crate) fn watch(&self, hub: Weak<HubInner>, session_id: &str) -> SessionWatch {
        let revoked = {
            let mut watches = self
                .watches
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            let entry = watches
                .entry(session_id.to_owned())
                .or_insert_with(|| WatchEntry {
                    sender: watch::channel(false).0,
                    refs: 0,
                });
            entry.refs += 1;
            entry.sender.subscribe()
        };
        SessionWatch {
            revoked,
            guard: Box::new(WatchGuard {
                hub,
                session_id: session_id.to_owned(),
            }),
        }
    }

    fn release(&self, session_id: &str) {
        let mut watches = self
            .watches
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if let Some(entry) = watches.get_mut(session_id) {
            entry.refs = entry.refs.saturating_sub(1);
            if entry.refs == 0 {
                watches.remove(session_id);
            }
        }
    }

    /// Wakes the loop for an immediate sweep (revocations, sign-out).
    pub(crate) fn kick(&self) {
        self.kick.notify_one();
    }

    /// Sessions still watched and not yet known to be revoked.
    fn pending_ids(&self) -> Vec<String> {
        let watches = self
            .watches
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        watches
            .iter()
            .filter(|(_, entry)| !*entry.sender.borrow())
            .map(|(id, _)| id.clone())
            .collect()
    }

    /// Flips the watches of `ids` to revoked; returns the ids that changed.
    pub(crate) fn mark_revoked(&self, ids: &[String]) -> Vec<String> {
        let watches = self
            .watches
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        ids.iter()
            .filter(|id| {
                watches.get(id.as_str()).is_some_and(|entry| {
                    entry
                        .sender
                        .send_if_modified(|value| !std::mem::replace(value, true))
                })
            })
            .cloned()
            .collect()
    }

    #[cfg(test)]
    pub(crate) fn watched(&self) -> usize {
        self.watches.lock().unwrap().len()
    }

    /// Starts the loop once. The task holds only a weak reference, so it ends
    /// when the hub is dropped or its database pool is closed.
    pub(crate) fn ensure_started(&self, hub: Weak<HubInner>) {
        if self.started.swap(true, Ordering::AcqRel) {
            return;
        }
        let Ok(runtime) = tokio::runtime::Handle::try_current() else {
            self.started.store(false, Ordering::Release);
            return;
        };
        runtime.spawn(run(hub));
    }
}

async fn run(hub: Weak<HubInner>) {
    let mut interval = tokio::time::interval(SWEEP_INTERVAL);
    interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        {
            // Holding the hub for one wait (≤ 2 s) is fine: the next
            // iteration's upgrade fails once every other owner is gone.
            let Some(inner) = hub.upgrade() else { return };
            tokio::select! {
                _ = interval.tick() => {}
                _ = inner.sweeper.kick.notified() => {}
            }
        }
        let Some(inner) = hub.upgrade() else { return };
        let Some(db) = inner.database() else { continue };
        let ids = inner.sweeper.pending_ids();
        if ids.is_empty() {
            continue;
        }
        match sweep(&db, &ids, Utc::now()).await {
            Ok(outcome) => inner.apply_sweep(outcome),
            Err(sqlx::Error::PoolClosed) => return,
            Err(_) => {
                tracing::warn!(
                    sessions = ids.len(),
                    "remote access session revalidation failed"
                );
            }
        }
    }
}

#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct SweepOutcome {
    pub invalid_sessions: Vec<String>,
    pub closed_accounts: Vec<String>,
}

/// Classifies `ids` with one query per batch of 500.
pub(crate) async fn sweep(
    db: &SqlitePool,
    ids: &[String],
    now: DateTime<Utc>,
) -> Result<SweepOutcome, sqlx::Error> {
    let mut valid = HashSet::new();
    let mut closed_accounts = HashSet::new();
    for chunk in ids.chunks(SWEEP_BATCH) {
        let mut query: QueryBuilder<Sqlite> = QueryBuilder::new(
            "SELECT s.session_id,s.user_id,s.revoked_at,s.refresh_expires_at,u.status AS user_status,d.status AS device_status \
             FROM sessions s JOIN users u ON u.user_id=s.user_id JOIN devices d ON d.device_id=s.device_id \
             WHERE s.session_id IN (",
        );
        let mut separated = query.separated(",");
        for id in chunk {
            separated.push_bind(id);
        }
        separated.push_unseparated(")");
        for row in query.build().fetch_all(db).await? {
            let session_id: String = row.try_get("session_id")?;
            let user_id: String = row.try_get("user_id")?;
            let revoked_at: Option<String> = row.try_get("revoked_at")?;
            let refresh_expires_at: String = row.try_get("refresh_expires_at")?;
            let user_status: String = row.try_get("user_status")?;
            let device_status: String = row.try_get("device_status")?;
            let refresh_live = DateTime::parse_from_rfc3339(&refresh_expires_at)
                .is_ok_and(|expires| expires > now);
            if user_status != "active" {
                closed_accounts.insert(user_id);
                continue;
            }
            if revoked_at.is_none() && refresh_live && device_status == "active" {
                valid.insert(session_id);
            }
        }
    }
    Ok(SweepOutcome {
        invalid_sessions: ids
            .iter()
            .filter(|id| !valid.contains(*id))
            .cloned()
            .collect(),
        closed_accounts: closed_accounts.into_iter().collect(),
    })
}

/// Revocation events for one sweep, in a stable order.
pub(crate) fn events(outcome: &SweepOutcome, changed: &[String]) -> Vec<RevocationEvent> {
    let mut events: Vec<RevocationEvent> = outcome
        .closed_accounts
        .iter()
        .map(|user_id| RevocationEvent::AccountClosed {
            user_id: user_id.clone(),
        })
        .collect();
    events.extend(
        changed
            .iter()
            .map(|session_id| RevocationEvent::SessionInvalid {
                session_id: session_id.clone(),
            }),
    );
    events
}
