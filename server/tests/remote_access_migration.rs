//! Migration 0062 (docs/REMOTE-ACCESS-DESIGN.md §16): applies every SQLite
//! migration in order to a fresh database, then checks the
//! `remote_access_devices` table, its index, its constraints and both
//! cascades (device deletion and account deletion).

use std::path::{Path, PathBuf};

use sqlx::{
    Row, SqlitePool,
    sqlite::{SqliteConnectOptions, SqlitePoolOptions},
};

fn migration_files() -> Vec<PathBuf> {
    let directory = Path::new(env!("CARGO_MANIFEST_DIR")).join("migrations");
    let mut files: Vec<PathBuf> = std::fs::read_dir(&directory)
        .expect("list migrations")
        .map(|entry| entry.expect("migration entry").path())
        .filter(|path| path.extension().is_some_and(|extension| extension == "sql"))
        .collect();
    files.sort();
    files
}

fn version(path: &Path) -> u32 {
    path.file_name()
        .and_then(|name| name.to_str())
        .and_then(|name| name.split('_').next())
        .and_then(|prefix| prefix.parse().ok())
        .expect("numbered migration")
}

async fn apply(pool: &SqlitePool, path: &Path) {
    let sql = std::fs::read_to_string(path).expect("read migration");
    sqlx::raw_sql(&sql)
        .execute(pool)
        .await
        .unwrap_or_else(|error| panic!("apply {}: {error}", path.display()));
}

async fn fresh_pool() -> SqlitePool {
    SqlitePoolOptions::new()
        .max_connections(1)
        .connect_with(
            "sqlite::memory:"
                .parse::<SqliteConnectOptions>()
                .expect("memory database options")
                .foreign_keys(true),
        )
        .await
        .expect("create temporary SQLite database")
}

async fn insert_account(pool: &SqlitePool, user: &str, devices: &[&str]) {
    sqlx::query(
        "INSERT INTO users(user_id,username,created_at) VALUES(?,?,'2026-12-04T00:00:00Z')",
    )
    .bind(user)
    .bind(format!("{user}@example.test"))
    .execute(pool)
    .await
    .expect("insert user");
    for device in devices {
        sqlx::query("INSERT INTO devices(device_id,user_id,name,signing_public_key,encryption_public_key,created_at) VALUES(?,?,'device','sign','enc','2026-12-04T00:00:00Z')")
            .bind(device)
            .bind(user)
            .execute(pool)
            .await
            .expect("insert device");
    }
}

async fn insert_advert(
    pool: &SqlitePool,
    user: &str,
    device: &str,
    seq: i64,
    enabled: i64,
) -> Result<(), sqlx::Error> {
    sqlx::query("INSERT INTO remote_access_devices(device_id,user_id,advert_json,advert_signature,advert_seq,remote_access_enabled,last_online_at,updated_at) VALUES(?,?,'{}','sig',?,?,NULL,'2026-12-04T00:00:00Z')")
        .bind(device)
        .bind(user)
        .bind(seq)
        .bind(enabled)
        .execute(pool)
        .await
        .map(|_| ())
}

async fn count(pool: &SqlitePool, sql: &str) -> i64 {
    sqlx::query_scalar(sql)
        .fetch_one(pool)
        .await
        .expect("count rows")
}

#[tokio::test]
async fn migration_0062_adds_remote_access_devices_with_index_checks_and_cascades() {
    let pool = fresh_pool().await;
    let files = migration_files();
    let (before, after): (Vec<_>, Vec<_>) = files.iter().partition(|path| version(path) < 62);
    assert!(
        after.first().is_some_and(|path| version(path) == 62),
        "0062 follows the existing migrations"
    );
    for path in &before {
        apply(&pool, path).await;
    }
    // Rows that exist before the migration are untouched by it.
    insert_account(&pool, "user-old", &["device-old"]).await;
    for path in &after {
        apply(&pool, path).await;
    }

    let columns: Vec<(String, String, i64, i64)> =
        sqlx::query("PRAGMA table_info(remote_access_devices)")
            .fetch_all(&pool)
            .await
            .expect("table info")
            .into_iter()
            .map(|row| {
                (
                    row.get("name"),
                    row.get("type"),
                    row.get("notnull"),
                    row.get("pk"),
                )
            })
            .collect();
    assert_eq!(
        columns,
        vec![
            ("device_id".to_owned(), "TEXT".to_owned(), 0, 1),
            ("user_id".to_owned(), "TEXT".to_owned(), 1, 0),
            ("advert_json".to_owned(), "TEXT".to_owned(), 1, 0),
            ("advert_signature".to_owned(), "TEXT".to_owned(), 1, 0),
            ("advert_seq".to_owned(), "INTEGER".to_owned(), 1, 0),
            (
                "remote_access_enabled".to_owned(),
                "INTEGER".to_owned(),
                1,
                0
            ),
            ("last_online_at".to_owned(), "TEXT".to_owned(), 0, 0),
            ("updated_at".to_owned(), "TEXT".to_owned(), 1, 0),
        ]
    );
    let index_columns: Vec<String> =
        sqlx::query("PRAGMA index_info(idx_remote_access_devices_user)")
            .fetch_all(&pool)
            .await
            .expect("index info")
            .into_iter()
            .map(|row| row.get("name"))
            .collect();
    assert_eq!(index_columns, vec!["user_id".to_owned()]);
    let foreign_keys: Vec<(String, String, String)> =
        sqlx::query("PRAGMA foreign_key_list(remote_access_devices)")
            .fetch_all(&pool)
            .await
            .expect("foreign keys")
            .into_iter()
            .map(|row| (row.get("table"), row.get("from"), row.get("on_delete")))
            .collect();
    let mut foreign_keys = foreign_keys;
    foreign_keys.sort();
    assert_eq!(
        foreign_keys,
        vec![
            (
                "devices".to_owned(),
                "device_id".to_owned(),
                "CASCADE".to_owned()
            ),
            (
                "users".to_owned(),
                "user_id".to_owned(),
                "CASCADE".to_owned()
            ),
        ]
    );

    insert_account(&pool, "user-a", &["device-a1", "device-a2"]).await;
    insert_account(&pool, "user-b", &["device-b1"]).await;
    insert_advert(&pool, "user-old", "device-old", 1, 1)
        .await
        .unwrap();
    insert_advert(&pool, "user-a", "device-a1", 1, 1)
        .await
        .unwrap();
    insert_advert(&pool, "user-a", "device-a2", 7, 0)
        .await
        .unwrap();
    insert_advert(&pool, "user-b", "device-b1", 3, 1)
        .await
        .unwrap();

    // Checks: seq >= 1, the enabled flag is 0/1, the device must exist and
    // has one row only.
    assert!(
        insert_advert(&pool, "user-b", "device-b1", 4, 1)
            .await
            .is_err(),
        "one row per device"
    );
    insert_account(&pool, "user-c", &["device-c1"]).await;
    assert!(
        insert_advert(&pool, "user-c", "device-c1", 0, 1)
            .await
            .is_err(),
        "seq starts at 1"
    );
    assert!(
        insert_advert(&pool, "user-c", "device-c1", 1, 2)
            .await
            .is_err(),
        "enabled is a boolean"
    );
    assert!(
        insert_advert(&pool, "user-c", "missing-device", 1, 1)
            .await
            .is_err(),
        "device must exist"
    );
    assert!(
        insert_advert(&pool, "missing-user", "device-c1", 1, 1)
            .await
            .is_err(),
        "user must exist"
    );

    // Device deletion cascades to its row only.
    sqlx::query("DELETE FROM devices WHERE device_id='device-a1'")
        .execute(&pool)
        .await
        .expect("delete device");
    assert_eq!(
        count(
            &pool,
            "SELECT COUNT(*) FROM remote_access_devices WHERE device_id='device-a1'"
        )
        .await,
        0
    );
    assert_eq!(
        count(
            &pool,
            "SELECT COUNT(*) FROM remote_access_devices WHERE user_id='user-a'"
        )
        .await,
        1
    );

    // Account deletion cascades to every row of the account.
    sqlx::query("DELETE FROM users WHERE user_id='user-a'")
        .execute(&pool)
        .await
        .expect("delete account");
    assert_eq!(
        count(
            &pool,
            "SELECT COUNT(*) FROM remote_access_devices WHERE user_id='user-a'"
        )
        .await,
        0
    );
    assert_eq!(
        count(&pool, "SELECT COUNT(*) FROM remote_access_devices").await,
        2,
        "other accounts keep their rows"
    );
}

#[tokio::test]
async fn migration_0062_is_part_of_the_embedded_migrator() {
    let pool = fresh_pool().await;
    sqlx::migrate!("./migrations")
        .run(&pool)
        .await
        .expect("run embedded migrations");
    let applied: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM _sqlx_migrations WHERE version=62 AND success=1")
            .fetch_one(&pool)
            .await
            .expect("read migration history");
    assert_eq!(applied, 1);
    assert_eq!(
        count(
            &pool,
            "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='remote_access_devices'"
        )
        .await,
        1
    );
}
