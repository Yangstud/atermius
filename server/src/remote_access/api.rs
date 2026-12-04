//! REST endpoints of the control plane: `GET /api/v1/remote/devices` and
//! `POST /api/v1/remote/control-tickets` (protocol §4.1, §4.2).

use axum::{
    Json,
    body::Bytes,
    extract::State,
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
};
use chrono::{DateTime, SecondsFormat, Utc};
use serde::Deserialize;
use serde_json::{Value, json};
use sqlx::Row;

use super::{
    control::{busy, disabled, is_instance_id},
    limits::{CONTROL_TICKETS_PER_SESSION_PER_MINUTE, CONTROL_TICKETS_PER_USER_PER_MINUTE},
    registry::{ControlTicket, LiveDevice, StoredAdvert, device_item},
    tickets::TICKET_TTL_SECONDS,
};
use crate::{
    ApiError, AppState,
    remote_contracts::{CONTROL_CONNECT_PATH, Principal, TargetRouter},
};

const TICKET_RATE_WINDOW_SECONDS: i64 = 60;

fn invalid_request() -> ApiError {
    ApiError::bad_request(
        "REMOTE_INVALID_REQUEST",
        "the remote access request is malformed",
    )
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ControlTicketRequest {
    instance_id: String,
}

pub(crate) async fn create_control_ticket(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Response, ApiError> {
    let hub = state.remote_access.clone();
    if !hub.enabled() {
        return Err(disabled());
    }
    let user = crate::current_user(&state, &headers).await?;
    let request: ControlTicketRequest =
        serde_json::from_slice(&body).map_err(|_| invalid_request())?;
    if !is_instance_id(&request.instance_id) {
        return Err(invalid_request());
    }
    let now = Utc::now();
    let user_key = format!("user:{}", user.user_id);
    let session_key = format!("session:{}", user.session_id);
    if let Err(retry_after) = hub.inner.ticket_rate.check_all(
        &[
            (&user_key, CONTROL_TICKETS_PER_USER_PER_MINUTE),
            (&session_key, CONTROL_TICKETS_PER_SESSION_PER_MINUTE),
        ],
        TICKET_RATE_WINDOW_SECONDS,
        now.timestamp(),
    ) {
        return Err(ApiError::new(
            StatusCode::TOO_MANY_REQUESTS,
            "REMOTE_RATE_LIMITED",
            "too many remote access tickets were requested",
        )
        .with_retry_after(retry_after));
    }
    // The ticket never outlives the login session's refresh window.
    let refresh_expires_at: Option<String> =
        sqlx::query_scalar("SELECT refresh_expires_at FROM sessions WHERE session_id=? AND user_id=? AND revoked_at IS NULL")
            .bind(&user.session_id)
            .bind(&user.user_id)
            .fetch_optional(&state.db)
            .await
            .map_err(ApiError::internal)?;
    let refresh_expiry = refresh_expires_at
        .as_deref()
        .and_then(|value| DateTime::parse_from_rfc3339(value).ok())
        .map(|value| value.timestamp())
        .ok_or_else(ApiError::unauthorized)?;
    let expires_at = now
        .timestamp()
        .saturating_add(TICKET_TTL_SECONDS)
        .min(refresh_expiry);
    if expires_at <= now.timestamp() {
        return Err(ApiError::unauthorized());
    }
    let ticket = hub
        .inner
        .tickets
        .issue(
            ControlTicket {
                principal: Principal {
                    user_id: user.user_id.clone(),
                    device_id: user.device_id.clone(),
                    session_id: user.session_id.clone(),
                },
                instance_id: request.instance_id,
            },
            expires_at,
            now.timestamp(),
        )
        .map_err(|_| busy())?;
    let expires_at = DateTime::<Utc>::from_timestamp(expires_at, 0)
        .ok_or_else(|| ApiError::internal("ticket expiry"))?
        .to_rfc3339_opts(SecondsFormat::Secs, true);
    Ok((
        StatusCode::CREATED,
        Json(json!({
            "ticket": ticket,
            "expires_at": expires_at,
            "connect_path": CONTROL_CONNECT_PATH,
        })),
    )
        .into_response())
}

pub(crate) async fn list_devices(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Result<Json<Value>, ApiError> {
    let hub = state.remote_access.clone();
    if !hub.enabled() {
        return Err(disabled());
    }
    let user = crate::current_user(&state, &headers).await?;
    let rows = sqlx::query(
        "SELECT r.device_id,r.advert_json,r.advert_signature,r.last_online_at,d.name,a.device_name,a.platform \
         FROM remote_access_devices r JOIN devices d ON d.device_id=r.device_id AND d.user_id=r.user_id \
         LEFT JOIN device_activity a ON a.device_id=r.device_id \
         WHERE r.user_id=? AND d.status='active' ORDER BY d.created_at,d.device_id",
    )
    .bind(&user.user_id)
    .fetch_all(&state.db)
    .await
    .map_err(ApiError::internal)?;
    let live = hub.live_devices(&user.user_id);
    let mut devices = Vec::with_capacity(rows.len());
    for row in rows {
        let device_id: String = row.try_get("device_id").map_err(ApiError::internal)?;
        let advert = StoredAdvert::from_row(
            row.try_get("advert_json").map_err(ApiError::internal)?,
            row.try_get("advert_signature")
                .map_err(ApiError::internal)?,
        );
        let enrollment_name: String = row.try_get("name").map_err(ApiError::internal)?;
        let activity_name: Option<String> =
            row.try_get("device_name").map_err(ApiError::internal)?;
        let activity_platform: Option<String> =
            row.try_get("platform").map_err(ApiError::internal)?;
        let last_online_at: Option<String> =
            row.try_get("last_online_at").map_err(ApiError::internal)?;
        let state_now = live
            .get(&device_id)
            .cloned()
            .unwrap_or_else(LiveDevice::default);
        devices.push(device_item(
            &device_id,
            device_id == user.device_id,
            &enrollment_name,
            activity_name.as_deref(),
            activity_platform.as_deref(),
            advert.as_ref(),
            last_online_at.as_deref(),
            &state_now,
        ));
    }
    Ok(Json(json!({
        "server_time": Utc::now().to_rfc3339_opts(SecondsFormat::Secs, true),
        "devices": devices,
    })))
}
