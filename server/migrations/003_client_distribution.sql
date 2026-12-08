-- H3: host-only deployment tickets, host connection consent & active session state, client version tracking.

ALTER TABLE organizations
  ADD COLUMN require_host_consent BOOLEAN NOT NULL DEFAULT FALSE;

ALTER TABLE deployments
  ADD COLUMN host_only BOOLEAN NOT NULL DEFAULT TRUE;

ALTER TABLE devices
  ADD COLUMN platform TEXT,
  ADD COLUMN client_version TEXT,
  ADD COLUMN deployed BOOLEAN NOT NULL DEFAULT FALSE;

ALTER TABLE controllers
  ADD COLUMN host_device_id TEXT REFERENCES devices(id) ON DELETE SET NULL;

ALTER TABLE leases
  ADD COLUMN state TEXT NOT NULL DEFAULT 'active' CHECK (state IN ('pending', 'active')),
  ADD COLUMN method TEXT NOT NULL DEFAULT 'assigned',
  ADD COLUMN controller_name TEXT NOT NULL DEFAULT '',
  ADD COLUMN controller_org_id TEXT,
  ADD COLUMN controller_org_name TEXT NOT NULL DEFAULT '',
  ADD COLUMN source_address TEXT,
  ADD COLUMN started_at BIGINT;
