-- Privacy screen / remote lock controls, measured stream path and resumable large-file uploads.
ALTER TABLE leases ADD COLUMN IF NOT EXISTS controls JSONB NOT NULL DEFAULT '{}'::jsonb;
ALTER TABLE leases ADD COLUMN IF NOT EXISTS stream_path TEXT CHECK (stream_path IN ('direct', 'relay', 'local'));
ALTER TABLE leases ADD COLUMN IF NOT EXISTS stream_tier TEXT;

ALTER TABLE organizations ADD COLUMN IF NOT EXISTS allow_privacy_screen BOOLEAN NOT NULL DEFAULT TRUE;
ALTER TABLE organizations ADD COLUMN IF NOT EXISTS allow_remote_lock BOOLEAN NOT NULL DEFAULT TRUE;

-- Large files exceed 2 GiB.
ALTER TABLE session_files ALTER COLUMN byte_size TYPE BIGINT;

CREATE TABLE IF NOT EXISTS session_uploads (
  id TEXT PRIMARY KEY,
  lease_id TEXT NOT NULL REFERENCES leases(id) ON DELETE CASCADE,
  direction TEXT NOT NULL CHECK (direction IN ('controller-to-host', 'host-to-controller')),
  actor_type TEXT NOT NULL,
  actor_id TEXT NOT NULL,
  file_name TEXT NOT NULL,
  byte_size BIGINT NOT NULL CHECK (byte_size > 0),
  sha256 TEXT NOT NULL,
  received BIGINT NOT NULL DEFAULT 0,
  storage_path TEXT NOT NULL,
  writer TEXT,
  writer_until BIGINT,
  created_at BIGINT NOT NULL,
  updated_at BIGINT NOT NULL
);
CREATE INDEX IF NOT EXISTS session_uploads_lease ON session_uploads(lease_id);

ALTER TABLE organizations DROP CONSTRAINT IF EXISTS organizations_max_file_transfer_mb_check;
ALTER TABLE organizations ADD CONSTRAINT organizations_max_file_transfer_mb_check
  CHECK (max_file_transfer_mb BETWEEN 1 AND 102400);
