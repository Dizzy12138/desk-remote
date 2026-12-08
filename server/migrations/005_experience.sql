-- H6: unattended host mode, multi-display inventory & selection, session clipboard sync, and audited file transfer.

ALTER TABLE organizations
  ADD COLUMN allow_clipboard BOOLEAN NOT NULL DEFAULT TRUE,
  ADD COLUMN allow_file_transfer BOOLEAN NOT NULL DEFAULT TRUE,
  ADD COLUMN max_file_transfer_mb INTEGER NOT NULL DEFAULT 50
    CHECK (max_file_transfer_mb BETWEEN 1 AND 500);

ALTER TABLE devices
  ADD COLUMN unattended BOOLEAN NOT NULL DEFAULT FALSE,
  ADD COLUMN displays JSONB NOT NULL DEFAULT '[]'::jsonb;

ALTER TABLE leases
  ADD COLUMN display_index INTEGER NOT NULL DEFAULT 0;

CREATE TABLE session_clipboards (
  lease_id TEXT PRIMARY KEY REFERENCES leases(id) ON DELETE CASCADE,
  sequence BIGINT NOT NULL DEFAULT 1,
  direction TEXT NOT NULL CHECK (direction IN ('controller-to-host', 'host-to-controller')),
  text_content TEXT NOT NULL,
  updated_at BIGINT NOT NULL
);

CREATE TABLE session_files (
  id TEXT PRIMARY KEY,
  lease_id TEXT NOT NULL REFERENCES leases(id) ON DELETE CASCADE,
  direction TEXT NOT NULL CHECK (direction IN ('controller-to-host', 'host-to-controller')),
  file_name TEXT NOT NULL,
  byte_size INTEGER NOT NULL,
  sha256 TEXT NOT NULL,
  storage_path TEXT NOT NULL,
  created_at BIGINT NOT NULL
);
CREATE INDEX session_files_lease ON session_files(lease_id, created_at);
