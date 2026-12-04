-- Remote access (docs/REMOTE-ACCESS-DESIGN.md §16): the latest signed advert
-- of each device, so offline devices keep their last state in the directory.
-- Single-node; the PostgreSQL runtime keeps remote access fail-closed.
CREATE TABLE remote_access_devices (
    device_id TEXT PRIMARY KEY REFERENCES devices(device_id) ON DELETE CASCADE,
    user_id TEXT NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
    advert_json TEXT NOT NULL,            -- canonical JSON (JCS), <= 4096 bytes
    advert_signature TEXT NOT NULL,       -- b64url Ed25519
    advert_seq INTEGER NOT NULL CHECK (advert_seq >= 1),
    remote_access_enabled INTEGER NOT NULL CHECK (remote_access_enabled IN (0, 1)),
    last_online_at TEXT,
    updated_at TEXT NOT NULL
);
CREATE INDEX idx_remote_access_devices_user ON remote_access_devices(user_id);
