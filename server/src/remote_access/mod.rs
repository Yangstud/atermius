//! Remote access: control and state planes (design §4.2–4.3, §7.1–7.4;
//! protocol §§2–8). The data plane (`/remote/v1/link`, the desktop bridge)
//! lives in `remote_link` and reaches this module only through
//! [`crate::remote_contracts::TargetRouter`].
//!
//! Single-process by design: the registry is authoritative only on the
//! SQLite runtime. The PostgreSQL runtime keeps the hub closed (§15).

mod advert;
pub(crate) mod api;
mod audit;
mod config;
pub(crate) mod control;
pub(crate) mod limits;
mod registry;
mod state;
mod sweeper;
pub(crate) mod tickets;

#[cfg(test)]
mod tests;

pub use registry::RemoteHub;
#[allow(unused_imports)]
pub(crate) use registry::{HubStats, LinkDecline};
