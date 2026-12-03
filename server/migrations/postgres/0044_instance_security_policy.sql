CREATE TABLE instance_security_policy (
    policy_id INTEGER PRIMARY KEY CHECK (policy_id = 1),
    cli_device_login_enabled BOOLEAN NOT NULL CHECK (cli_device_login_enabled IN (TRUE, FALSE)),
    device_code_ttl_seconds BIGINT NOT NULL CHECK (device_code_ttl_seconds BETWEEN 30 AND 3600),
    network_protection_enabled BOOLEAN NOT NULL CHECK (network_protection_enabled IN (TRUE, FALSE)),
    failure_threshold BIGINT NOT NULL CHECK (failure_threshold BETWEEN 1 AND 1000),
    ban_duration_seconds BIGINT NOT NULL CHECK (ban_duration_seconds BETWEEN 60 AND 86400),
    revision BIGINT NOT NULL CHECK (revision BETWEEN 0 AND 9007199254740991)
);

INSERT INTO instance_security_policy VALUES (1, TRUE, 600, TRUE, 30, 900, 0);

CREATE TABLE auth_network_failures (
    network TEXT PRIMARY KEY NOT NULL,
    failures BIGINT NOT NULL CHECK (failures > 0),
    window_expires_at BIGINT NOT NULL CHECK (window_expires_at >= 0),
    blocked_until BIGINT NOT NULL DEFAULT 0 CHECK (blocked_until >= 0)
);

CREATE INDEX idx_auth_network_failures_expiry ON auth_network_failures(window_expires_at);
CREATE INDEX idx_auth_network_failures_blocked ON auth_network_failures(blocked_until DESC, network);

INSERT INTO atermius_instance_schema(singleton,schema_version)
VALUES (1,44)
ON CONFLICT (singleton) DO UPDATE
    SET schema_version = GREATEST(atermius_instance_schema.schema_version, EXCLUDED.schema_version);
