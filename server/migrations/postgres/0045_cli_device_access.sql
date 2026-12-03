ALTER TABLE cli_device_logins ADD COLUMN encryption_public_key TEXT;
ALTER TABLE cli_device_logins ADD COLUMN cli_device_id TEXT REFERENCES devices(device_id) ON DELETE CASCADE;
ALTER TABLE cli_device_logins ADD COLUMN cli_bundle TEXT;

CREATE FUNCTION cli_device_session_issued() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format(
        'INSERT INTO %I.sessions(session_id,user_id,device_id,family_id,access_hash,refresh_hash,access_expires_at,refresh_expires_at,created_at)
         VALUES($1,$2,$3,$1,$4,$5,to_timestamp($6),to_timestamp($6),clock_timestamp())',
        TG_TABLE_SCHEMA)
    USING NEW.login_id,NEW.user_id,NEW.cli_device_id,NEW.token_hash,'cli.' || NEW.token_hash,NEW.expires_at;
    RETURN NEW;
END;
$$;
CREATE TRIGGER cli_device_session_issued
AFTER UPDATE OF token_hash ON cli_device_logins FOR EACH ROW
WHEN (NEW.token_hash IS NOT NULL AND OLD.token_hash IS NULL AND NEW.cli_device_id IS NOT NULL)
EXECUTE FUNCTION cli_device_session_issued();

CREATE FUNCTION cli_device_session_revoked() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format(
        'UPDATE %I.sessions SET revoked_at=COALESCE(revoked_at,clock_timestamp()) WHERE session_id=$1 AND user_id=$2',
        TG_TABLE_SCHEMA)
    USING OLD.login_id,OLD.user_id;
    EXECUTE format(
        'UPDATE %I.devices SET status=''revoked'',revoked_at=COALESCE(revoked_at,clock_timestamp())
         WHERE device_id=$1 AND user_id=$2', TG_TABLE_SCHEMA)
    USING OLD.cli_device_id,OLD.user_id;
    RETURN OLD;
END;
$$;
CREATE TRIGGER cli_device_session_revoked AFTER DELETE ON cli_device_logins FOR EACH ROW
WHEN (OLD.cli_device_id IS NOT NULL) EXECUTE FUNCTION cli_device_session_revoked();

INSERT INTO atermius_instance_schema(singleton,schema_version) VALUES(1,45)
ON CONFLICT(singleton) DO UPDATE SET schema_version=GREATEST(atermius_instance_schema.schema_version,EXCLUDED.schema_version);

CREATE FUNCTION cli_parent_device_revoked() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format('DELETE FROM %I.cli_device_logins WHERE approver_device_id=$1',TG_TABLE_SCHEMA)
    USING NEW.device_id;
    RETURN NEW;
END;
$$;
CREATE TRIGGER cli_parent_device_revoked AFTER UPDATE OF status ON devices FOR EACH ROW
WHEN (NEW.status <> 'active') EXECUTE FUNCTION cli_parent_device_revoked();
