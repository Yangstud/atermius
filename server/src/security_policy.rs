use axum::{
    Json, Router,
    extract::{State, rejection::JsonRejection},
    http::{HeaderMap, StatusCode},
    routing::{get, post},
};
use chrono::Utc;
use ipnet::IpNet;
use serde::{Deserialize, Serialize};
use sqlx::{FromRow, Postgres, Sqlite, Transaction};
use tower_http::limit::RequestBodyLimitLayer;

use crate::{ApiError, AppState, admin, audit, auth};

pub(crate) const FAILURE_WINDOW_SECONDS: i64 = 900;
const BAN_LIST_LIMIT: usize = 100;
const MAX_REVISION: i64 = 9_007_199_254_740_991;

const SELECT_POLICY: &str = "SELECT cli_device_login_enabled,device_code_ttl_seconds,\
    network_protection_enabled,failure_threshold,ban_duration_seconds,revision \
    FROM instance_security_policy WHERE policy_id=1";

pub(crate) fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/v1/admin/security-policy", get(policy).put(update))
        .route("/api/v1/admin/security-policy/bans", get(bans))
        .route("/api/v1/admin/security-policy/bans/unblock", post(unblock))
        .layer(RequestBodyLimitLayer::new(2048))
}

#[derive(FromRow, Serialize)]
struct Policy {
    cli_device_login_enabled: bool,
    device_code_ttl_seconds: i64,
    network_protection_enabled: bool,
    failure_threshold: i64,
    ban_duration_seconds: i64,
    revision: i64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct UpdatePolicy {
    expected_revision: i64,
    cli_device_login_enabled: bool,
    device_code_ttl_seconds: i64,
    network_protection_enabled: bool,
    failure_threshold: i64,
    ban_duration_seconds: i64,
}

impl UpdatePolicy {
    fn is_valid(&self) -> bool {
        (0..=MAX_REVISION).contains(&self.expected_revision)
            && (30..=3600).contains(&self.device_code_ttl_seconds)
            && (1..=1000).contains(&self.failure_threshold)
            && (60..=86400).contains(&self.ban_duration_seconds)
    }

    fn matches(&self, policy: &Policy) -> bool {
        self.cli_device_login_enabled == policy.cli_device_login_enabled
            && self.device_code_ttl_seconds == policy.device_code_ttl_seconds
            && self.network_protection_enabled == policy.network_protection_enabled
            && self.failure_threshold == policy.failure_threshold
            && self.ban_duration_seconds == policy.ban_duration_seconds
    }
}

#[derive(Serialize)]
struct PolicyResponse {
    #[serde(flatten)]
    policy: Policy,
    failure_window_seconds: i64,
}

impl From<Policy> for PolicyResponse {
    fn from(policy: Policy) -> Self {
        Self {
            policy,
            failure_window_seconds: FAILURE_WINDOW_SECONDS,
        }
    }
}

#[derive(FromRow, Serialize)]
struct NetworkBan {
    network: String,
    failures: i64,
    blocked_until: i64,
}

#[derive(Serialize)]
struct BanList {
    bans: Vec<NetworkBan>,
    truncated: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct UnblockRequest {
    network: String,
}

enum AdminTransaction<'a> {
    Sqlite(Transaction<'a, Sqlite>),
    Postgres(Transaction<'a, Postgres>),
}

// These operations use SQL supported by both backends. The authorized
// transaction is shared by the operation and its audit event.
macro_rules! on_transaction {
    ($transaction:expr, $connection:ident => $query:expr) => {
        match $transaction {
            AdminTransaction::Sqlite(tx) => {
                let $connection = &mut **tx;
                $query
            }
            AdminTransaction::Postgres(tx) => {
                let $connection = &mut **tx;
                $query
            }
        }
        .map_err(ApiError::internal)
    };
}

impl<'a> AdminTransaction<'a> {
    async fn begin(
        state: &'a AppState,
        headers: &HeaderMap,
        write: bool,
    ) -> Result<(Self, auth::AuthUser), ApiError> {
        let actor = auth::authenticate(state, headers).await?;
        let transaction = if let Some(pool) = &state.pg_sync_pool {
            let mut tx = pool.begin().await.map_err(ApiError::internal)?;
            crate::pg_admin_jobs::require_instance_admin_tx(
                &mut tx,
                state,
                &actor,
                &state.config.admin_usernames,
            )
            .await?;
            Self::Postgres(tx)
        } else {
            let mut tx = state.db.begin().await.map_err(ApiError::internal)?;
            if write {
                admin::require_instance_admin_write_tx(&mut tx, state, &actor).await?;
            } else {
                admin::require_instance_admin_read_tx(&mut tx, state, &actor).await?;
            }
            Self::Sqlite(tx)
        };
        Ok((transaction, actor))
    }

    async fn policy(&mut self) -> Result<Policy, ApiError> {
        on_transaction!(self, db => sqlx::query_as::<_, Policy>(SELECT_POLICY).fetch_one(db).await)
    }

    async fn audit(
        &mut self,
        state: &AppState,
        actor: &auth::AuthUser,
        action: &str,
        resource_type: &str,
        resource_id: Option<&str>,
    ) -> Result<(), ApiError> {
        match self {
            Self::Sqlite(tx) => {
                audit::record_instance_admin_event_tx(
                    tx,
                    state,
                    &actor.user_id,
                    &actor.device_id,
                    action,
                    resource_type,
                    resource_id,
                    Utc::now().timestamp(),
                )
                .await
            }
            Self::Postgres(tx) => {
                audit::record_instance_admin_event_pg_tx(
                    tx,
                    state,
                    actor,
                    action,
                    resource_type,
                    resource_id,
                )
                .await
            }
        }
    }

    async fn commit(self) -> Result<(), ApiError> {
        match self {
            Self::Sqlite(tx) => tx.commit().await,
            Self::Postgres(tx) => tx.commit().await,
        }
        .map_err(ApiError::internal)
    }
}

async fn policy(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Result<Json<PolicyResponse>, ApiError> {
    let (mut tx, _) = AdminTransaction::begin(&state, &headers, false).await?;
    let current = tx.policy().await?;
    tx.commit().await?;
    Ok(Json(current.into()))
}

fn invalid_policy() -> ApiError {
    ApiError::bad_request(
        "INVALID_SECURITY_POLICY",
        "supply both switches, expected_revision, a code lifetime of 30 to 3600 seconds, \
         a failure threshold of 1 to 1000, and a ban duration of 60 to 86400 seconds",
    )
}

fn policy_conflict() -> ApiError {
    ApiError::conflict(
        "SECURITY_POLICY_CONFLICT",
        "security policy changed since it was read",
    )
}

async fn update(
    State(state): State<AppState>,
    headers: HeaderMap,
    request: Result<Json<UpdatePolicy>, JsonRejection>,
) -> Result<Json<PolicyResponse>, ApiError> {
    let (mut tx, actor) = AdminTransaction::begin(&state, &headers, true).await?;
    let Json(request) = request.map_err(|_| invalid_policy())?;
    if !request.is_valid() {
        return Err(invalid_policy());
    }
    let current = tx.policy().await?;
    if current.revision != request.expected_revision {
        return Err(policy_conflict());
    }
    if request.matches(&current) {
        tx.commit().await?;
        return Ok(Json(current.into()));
    }

    let updated = on_transaction!(&mut tx, db => sqlx::query_as::<_, Policy>(
        "UPDATE instance_security_policy SET cli_device_login_enabled=$1,device_code_ttl_seconds=$2,\
         network_protection_enabled=$3,failure_threshold=$4,ban_duration_seconds=$5,revision=revision+1 \
         WHERE policy_id=1 AND revision=$6 \
         RETURNING cli_device_login_enabled,device_code_ttl_seconds,network_protection_enabled,\
                   failure_threshold,ban_duration_seconds,revision",
    )
    .bind(request.cli_device_login_enabled)
    .bind(request.device_code_ttl_seconds)
    .bind(request.network_protection_enabled)
    .bind(request.failure_threshold)
    .bind(request.ban_duration_seconds)
    .bind(request.expected_revision)
    .fetch_optional(db)
    .await)?
    .ok_or_else(policy_conflict)?;

    if current.cli_device_login_enabled && !updated.cli_device_login_enabled {
        on_transaction!(&mut tx, db => sqlx::query(
            "DELETE FROM cli_device_logins WHERE token_hash IS NULL",
        )
        .execute(db)
        .await
        .map(|_| ()))?;
    }
    tx.audit(
        &state,
        &actor,
        "admin.security_policy_updated",
        "security_policy",
        None,
    )
    .await?;
    tx.commit().await?;
    Ok(Json(updated.into()))
}

async fn bans(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Result<Json<BanList>, ApiError> {
    let (mut tx, _) = AdminTransaction::begin(&state, &headers, false).await?;
    let mut rows = on_transaction!(&mut tx, db => sqlx::query_as::<_, NetworkBan>(
        "SELECT network,failures,blocked_until FROM auth_network_failures \
         WHERE blocked_until>$1 ORDER BY blocked_until DESC,network LIMIT $2",
    )
    .bind(Utc::now().timestamp())
    .bind((BAN_LIST_LIMIT + 1) as i64)
    .fetch_all(db)
    .await)?;
    tx.commit().await?;

    let truncated = rows.len() > BAN_LIST_LIMIT;
    rows.truncate(BAN_LIST_LIMIT);
    Ok(Json(BanList {
        bans: rows,
        truncated,
    }))
}

fn valid_network(input: &str) -> bool {
    let Ok(network) = input.parse::<IpNet>() else {
        return false;
    };
    let expected_prefix = if network.addr().is_ipv4() { 24 } else { 48 };
    network.prefix_len() == expected_prefix
        && network.addr() == network.network()
        && network.to_string() == input
}

fn invalid_network() -> ApiError {
    ApiError::bad_request(
        "INVALID_SECURITY_NETWORK",
        "supply a canonical IPv4 /24 or IPv6 /48 network",
    )
}

async fn unblock(
    State(state): State<AppState>,
    headers: HeaderMap,
    request: Result<Json<UnblockRequest>, JsonRejection>,
) -> Result<StatusCode, ApiError> {
    let (mut tx, actor) = AdminTransaction::begin(&state, &headers, true).await?;
    let Json(request) = request.map_err(|_| invalid_network())?;
    if !valid_network(&request.network) {
        return Err(invalid_network());
    }
    let removed = on_transaction!(&mut tx, db => sqlx::query(
        "DELETE FROM auth_network_failures WHERE network=$1",
    )
    .bind(&request.network)
    .execute(db)
    .await
    .map(|result| result.rows_affected() > 0))?;
    if removed {
        tx.audit(
            &state,
            &actor,
            "admin.security_network_unblocked",
            "security_network",
            Some(&request.network),
        )
        .await?;
    }
    tx.commit().await?;
    Ok(StatusCode::NO_CONTENT)
}
