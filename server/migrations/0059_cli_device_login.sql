CREATE TABLE cli_device_logins (
    login_id TEXT PRIMARY KEY,
    generation TEXT NOT NULL,
    device_code_hash TEXT UNIQUE,
    user_code_hash TEXT UNIQUE,
    device_name TEXT NOT NULL,
    requested_at BIGINT NOT NULL,
    expires_at BIGINT NOT NULL,
    next_poll_at BIGINT NOT NULL,
    user_id TEXT REFERENCES users(user_id) ON DELETE CASCADE,
    approver_device_id TEXT REFERENCES devices(device_id) ON DELETE CASCADE,
    approver_session_id TEXT REFERENCES sessions(session_id) ON DELETE CASCADE,
    credential_version BIGINT,
    token_hash TEXT UNIQUE,
    signed_in_at BIGINT
);
CREATE INDEX idx_cli_device_logins_expiry ON cli_device_logins(expires_at);
CREATE INDEX idx_cli_device_logins_account ON cli_device_logins(user_id, signed_in_at);

CREATE TRIGGER invalidate_cli_logins_on_account_deactivation
AFTER UPDATE OF status ON users
WHEN OLD.status = 'active' AND NEW.status <> 'active'
BEGIN
    DELETE FROM cli_device_logins WHERE user_id = NEW.user_id;
END;


DROP TRIGGER IF EXISTS auth_rate_limits_count_insert;
DROP TRIGGER IF EXISTS auth_rate_limits_count_delete;
DROP INDEX IF EXISTS idx_auth_rate_limits_expiry;
ALTER TABLE auth_rate_limits RENAME TO auth_rate_limits_old;
CREATE TABLE auth_rate_limits (
    scope TEXT NOT NULL CHECK (scope IN ('user', 'pair', 'ip')),
    endpoint TEXT NOT NULL CHECK (endpoint IN (
        'prelogin', 'login', 'mfa_login', 'register', 'recovery_start', 'recovery_complete',
        'cli_device_start', 'cli_device_review'
    )),
    subject_hash TEXT NOT NULL,
    window_started INTEGER NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    PRIMARY KEY(scope, endpoint, subject_hash, window_started)
);
INSERT INTO auth_rate_limits(scope, endpoint, subject_hash, window_started, attempts)
SELECT scope, endpoint, subject_hash, window_started, attempts FROM auth_rate_limits_old;
DROP TABLE auth_rate_limits_old;
CREATE INDEX idx_auth_rate_limits_expiry ON auth_rate_limits(window_started);
CREATE TRIGGER auth_rate_limits_count_insert
AFTER INSERT ON auth_rate_limits
BEGIN
    UPDATE auth_rate_limit_meta SET bucket_count=bucket_count+1 WHERE id=1;
END;
CREATE TRIGGER auth_rate_limits_count_delete
AFTER DELETE ON auth_rate_limits
BEGIN
    UPDATE auth_rate_limit_meta SET bucket_count=bucket_count-1 WHERE id=1;
END;
