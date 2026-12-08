-- Desk Remote hosted schema, version 1.
-- Timestamps are Unix epoch milliseconds (BIGINT) so that the application clock stays the single source of time.

CREATE TABLE organizations (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  slug TEXT NOT NULL UNIQUE,
  plan TEXT NOT NULL DEFAULT 'standard',
  device_limit INTEGER,
  -- Whether controllers from other organizations may use one-time assistance passwords on this organization's devices.
  allow_external_assistance BOOLEAN NOT NULL DEFAULT TRUE,
  network_shard TEXT NOT NULL DEFAULT 'default',
  disabled BOOLEAN NOT NULL DEFAULT FALSE,
  created_at BIGINT NOT NULL
);

-- People. Controllers will be bound to users in H2 (SSO sign-in); the column is reserved now.
CREATE TABLE users (
  id TEXT PRIMARY KEY,
  org_id TEXT NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  email TEXT NOT NULL,
  name TEXT NOT NULL,
  role TEXT NOT NULL DEFAULT 'member',
  disabled BOOLEAN NOT NULL DEFAULT FALSE,
  created_at BIGINT NOT NULL,
  UNIQUE (org_id, email)
);

-- Organization administration tokens (hashed). Replaced by admin accounts and sessions in H2.
CREATE TABLE api_tokens (
  id TEXT PRIMARY KEY,
  org_id TEXT NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  token_hash TEXT NOT NULL UNIQUE,
  role TEXT NOT NULL DEFAULT 'owner',
  created_at BIGINT NOT NULL,
  last_used_at BIGINT,
  revoked_at BIGINT
);

CREATE TABLE devices (
  id TEXT PRIMARY KEY,
  org_id TEXT NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  address TEXT NOT NULL DEFAULT '',
  credential TEXT NOT NULL UNIQUE,
  access_code TEXT NOT NULL UNIQUE,
  last_seen BIGINT,
  ready BOOLEAN NOT NULL DEFAULT FALSE,
  health_reason TEXT,
  registered_at BIGINT NOT NULL,
  disabled BOOLEAN NOT NULL DEFAULT FALSE,
  connection_password TEXT,
  assistance_password TEXT,
  assistance_expires BIGINT
);
CREATE INDEX devices_org ON devices(org_id);

CREATE TABLE controllers (
  id TEXT PRIMARY KEY,
  org_id TEXT NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  user_id TEXT REFERENCES users(id) ON DELETE SET NULL,
  name TEXT NOT NULL,
  credential TEXT NOT NULL UNIQUE,
  disabled BOOLEAN NOT NULL DEFAULT FALSE,
  created_at BIGINT NOT NULL
);
CREATE INDEX controllers_org ON controllers(org_id);

CREATE TABLE invitations (
  code TEXT PRIMARY KEY,
  org_id TEXT NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  expires BIGINT NOT NULL,
  device_id TEXT REFERENCES devices(id) ON DELETE SET NULL,
  redeemed BOOLEAN NOT NULL DEFAULT FALSE
);
CREATE INDEX invitations_org ON invitations(org_id);

-- Self-service registration requests do not belong to an organization until an administrator approves them.
CREATE TABLE device_requests (
  credential TEXT PRIMARY KEY,
  code TEXT NOT NULL UNIQUE,
  id TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL,
  source_ip TEXT,
  expires BIGINT NOT NULL
);
CREATE INDEX device_requests_source ON device_requests(source_ip);

CREATE TABLE controller_requests (
  credential TEXT PRIMARY KEY,
  code TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL,
  source_ip TEXT,
  expires BIGINT NOT NULL,
  controller_id TEXT REFERENCES controllers(id) ON DELETE CASCADE
);
CREATE INDEX controller_requests_source ON controller_requests(source_ip);

CREATE TABLE controller_invitations (
  code TEXT PRIMARY KEY,
  controller_id TEXT NOT NULL REFERENCES controllers(id) ON DELETE CASCADE,
  expires BIGINT NOT NULL,
  redeemed_by TEXT
);

CREATE TABLE deployments (
  code TEXT PRIMARY KEY,
  org_id TEXT NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  expires BIGINT NOT NULL,
  remaining INTEGER NOT NULL
);

CREATE TABLE deployment_devices (
  device_id TEXT PRIMARY KEY REFERENCES devices(id) ON DELETE CASCADE
);

CREATE TABLE assignments (
  controller_id TEXT NOT NULL REFERENCES controllers(id) ON DELETE CASCADE,
  device_id TEXT NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
  PRIMARY KEY (controller_id, device_id)
);
CREATE INDEX assignments_device ON assignments(device_id);

-- Active remote-control leases. Finished sessions live in sessions_history.
CREATE TABLE leases (
  device_id TEXT PRIMARY KEY REFERENCES devices(id) ON DELETE CASCADE,
  id TEXT NOT NULL UNIQUE,
  expires BIGINT NOT NULL,
  controller_id TEXT REFERENCES controllers(id) ON DELETE CASCADE,
  temporary BOOLEAN NOT NULL DEFAULT FALSE
);

CREATE TABLE pairing_jobs (
  device_id TEXT PRIMARY KEY REFERENCES devices(id) ON DELETE CASCADE,
  lease TEXT NOT NULL,
  pin TEXT NOT NULL,
  source TEXT NOT NULL,
  expires BIGINT NOT NULL
);

-- One-time network enrollment keys, shared by concurrent requests for the same node tag.
CREATE TABLE network_admissions (
  tag TEXT PRIMARY KEY,
  server TEXT NOT NULL,
  key TEXT NOT NULL,
  expires BIGINT NOT NULL
);

-- Failed direct-connection attempts, counted per controller and per device code.
CREATE TABLE connection_attempts (
  subject TEXT PRIMARY KEY,
  count INTEGER NOT NULL,
  window_ends BIGINT NOT NULL
);

-- Session history is append-only and keeps name snapshots so it survives device or controller deletion.
CREATE TABLE sessions_history (
  id TEXT PRIMARY KEY,
  device_org_id TEXT NOT NULL,
  controller_org_id TEXT NOT NULL,
  device_id TEXT NOT NULL,
  device_name TEXT NOT NULL,
  controller_id TEXT NOT NULL,
  controller_name TEXT NOT NULL,
  method TEXT NOT NULL,
  source_ip TEXT,
  started_at BIGINT NOT NULL,
  ended_at BIGINT,
  end_reason TEXT
);
CREATE INDEX sessions_history_device_org ON sessions_history(device_org_id, started_at DESC, id DESC);
CREATE INDEX sessions_history_controller_org ON sessions_history(controller_org_id, started_at DESC, id DESC);
CREATE INDEX sessions_history_open ON sessions_history(started_at) WHERE ended_at IS NULL;

CREATE TABLE audit_events (
  id BIGSERIAL PRIMARY KEY,
  org_id TEXT,
  actor_type TEXT NOT NULL,
  actor_id TEXT,
  action TEXT NOT NULL,
  target_type TEXT,
  target_id TEXT,
  source_ip TEXT,
  detail JSONB NOT NULL DEFAULT '{}'::jsonb,
  at BIGINT NOT NULL
);
CREATE INDEX audit_events_org ON audit_events(org_id, id DESC);
