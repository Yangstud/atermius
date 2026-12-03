ALTER TABLE cli_device_logins ADD COLUMN encryption_public_key TEXT;
ALTER TABLE cli_device_logins ADD COLUMN cli_device_id TEXT REFERENCES devices(device_id) ON DELETE CASCADE;
ALTER TABLE cli_device_logins ADD COLUMN cli_bundle TEXT;

CREATE TRIGGER cli_device_session_issued
AFTER UPDATE OF token_hash ON cli_device_logins
WHEN NEW.token_hash IS NOT NULL AND OLD.token_hash IS NULL AND NEW.cli_device_id IS NOT NULL
BEGIN
    INSERT INTO sessions(session_id,user_id,device_id,family_id,access_hash,refresh_hash,access_expires_at,refresh_expires_at,created_at)
    VALUES(NEW.login_id,NEW.user_id,NEW.cli_device_id,NEW.login_id,NEW.token_hash,
           'cli.' || NEW.token_hash,
           strftime('%Y-%m-%dT%H:%M:%f+00:00',NEW.expires_at,'unixepoch'),
           strftime('%Y-%m-%dT%H:%M:%f+00:00',NEW.expires_at,'unixepoch'),
           strftime('%Y-%m-%dT%H:%M:%f+00:00','now'));
END;

CREATE TRIGGER cli_device_session_revoked
AFTER DELETE ON cli_device_logins
WHEN OLD.cli_device_id IS NOT NULL
BEGIN
    UPDATE sessions SET revoked_at=COALESCE(revoked_at,strftime('%Y-%m-%dT%H:%M:%f+00:00','now'))
    WHERE session_id=OLD.login_id AND user_id=OLD.user_id;
    UPDATE devices SET status='revoked',
        revoked_at=COALESCE(revoked_at,strftime('%Y-%m-%dT%H:%M:%f+00:00','now'))
    WHERE device_id=OLD.cli_device_id AND user_id=OLD.user_id;
END;

CREATE TRIGGER cli_parent_device_revoked
AFTER UPDATE OF status ON devices
WHEN NEW.status <> 'active'
BEGIN
    DELETE FROM cli_device_logins WHERE approver_device_id=NEW.device_id;
END;
