//! Audit events of the control plane (design §19). Metadata only: the
//! resource is the device id; no advert body, signature or ticket.

use sqlx::Sqlite;

use crate::{ApiError, AppState, audit::AuditSource};

pub(crate) const ADVERT_UPDATED: &str = "remote_access.advert_updated";

pub(crate) async fn record_advert_updated_tx(
    tx: &mut sqlx::Transaction<'_, Sqlite>,
    state: &AppState,
    user_id: &str,
    device_id: &str,
    occurred_at: i64,
) -> Result<(), ApiError> {
    crate::audit::record_account_event_tx(
        tx,
        state,
        user_id,
        Some(device_id),
        ADVERT_UPDATED,
        "device",
        Some(device_id),
        AuditSource::Api,
        occurred_at,
    )
    .await
}
