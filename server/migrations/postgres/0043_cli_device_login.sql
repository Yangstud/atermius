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

CREATE FUNCTION invalidate_cli_logins_on_account_deactivation() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format('DELETE FROM %I.cli_device_logins WHERE user_id = $1', TG_TABLE_SCHEMA) USING NEW.user_id;
    RETURN NEW;
END;
$$;

CREATE TRIGGER invalidate_cli_logins_on_account_deactivation
AFTER UPDATE OF status ON users FOR EACH ROW
WHEN (OLD.status = 'active' AND NEW.status <> 'active')
EXECUTE FUNCTION invalidate_cli_logins_on_account_deactivation();


ALTER TABLE auth_rate_limits DROP CONSTRAINT auth_rate_limits_endpoint_check;
ALTER TABLE auth_rate_limits ADD CONSTRAINT auth_rate_limits_endpoint_check CHECK (endpoint IN (
        'prelogin', 'login', 'mfa_login', 'register', 'recovery_start', 'recovery_complete',
        'cli_device_start', 'cli_device_review'
));

INSERT INTO atermius_instance_schema(singleton,schema_version)
VALUES (1,43)
ON CONFLICT (singleton) DO UPDATE
    SET schema_version = GREATEST(atermius_instance_schema.schema_version, EXCLUDED.schema_version);
