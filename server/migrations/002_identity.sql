-- H2: people, roles, sign-in, single sign-on, groups and grants.

-- Controllers that belong to a person disappear with that person.
ALTER TABLE controllers DROP CONSTRAINT controllers_user_id_fkey;
ALTER TABLE controllers ADD CONSTRAINT controllers_user_id_fkey
  FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE;
CREATE INDEX controllers_user ON controllers(user_id) WHERE user_id IS NOT NULL;

ALTER TABLE users
  ADD COLUMN password_hash TEXT,
  ADD COLUMN totp_secret TEXT,                     -- encrypted; set during enrollment, active once totp_enabled
  ADD COLUMN totp_enabled BOOLEAN NOT NULL DEFAULT FALSE,
  ADD COLUMN totp_last_step BIGINT,                -- last accepted time step, prevents code reuse
  ADD COLUMN oidc_subject TEXT,
  ADD COLUMN failed_logins INTEGER NOT NULL DEFAULT 0,
  ADD COLUMN locked_until BIGINT,
  ADD COLUMN last_login_at BIGINT,
  ADD CONSTRAINT users_role CHECK (role IN ('owner', 'admin', 'operator', 'auditor', 'member'));
CREATE UNIQUE INDEX users_oidc_subject ON users(org_id, oidc_subject) WHERE oidc_subject IS NOT NULL;

ALTER TABLE organizations ADD COLUMN require_totp BOOLEAN NOT NULL DEFAULT FALSE;

ALTER TABLE api_tokens ADD CONSTRAINT api_tokens_role CHECK (role IN ('owner', 'admin', 'operator', 'auditor'));

-- One-time links for setting the first password or resetting it.
CREATE TABLE user_setup_tokens (
  token_hash TEXT PRIMARY KEY,
  user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  expires BIGINT NOT NULL
);
CREATE INDEX user_setup_tokens_user ON user_setup_tokens(user_id);

-- Browser sessions for the web console (cookie holds the token; only its hash is stored).
CREATE TABLE web_sessions (
  token_hash TEXT PRIMARY KEY,
  user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  csrf TEXT NOT NULL,
  method TEXT NOT NULL,                            -- 'password' | 'oidc'
  restricted BOOLEAN NOT NULL DEFAULT FALSE,       -- must enroll two-factor authentication before anything else
  source_ip TEXT,
  created_at BIGINT NOT NULL,
  last_seen_at BIGINT NOT NULL,
  expires_at BIGINT NOT NULL
);
CREATE INDEX web_sessions_user ON web_sessions(user_id);

CREATE TABLE oidc_configs (
  org_id TEXT PRIMARY KEY REFERENCES organizations(id) ON DELETE CASCADE,
  enabled BOOLEAN NOT NULL DEFAULT TRUE,
  issuer TEXT NOT NULL,
  client_id TEXT NOT NULL,
  client_secret TEXT NOT NULL,                     -- encrypted
  allowed_domains TEXT[] NOT NULL DEFAULT '{}',
  auto_create_role TEXT CHECK (auto_create_role IN ('member', 'auditor', 'operator')),
  updated_at BIGINT NOT NULL
);

CREATE TABLE oidc_states (
  state TEXT PRIMARY KEY,
  org_id TEXT NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  nonce TEXT NOT NULL,
  code_verifier TEXT NOT NULL,
  redirect_uri TEXT NOT NULL,
  return_to TEXT,
  expires BIGINT NOT NULL
);

CREATE TABLE device_groups (
  id TEXT PRIMARY KEY,
  org_id TEXT NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  created_at BIGINT NOT NULL,
  UNIQUE (org_id, name)
);
CREATE TABLE device_group_members (
  group_id TEXT NOT NULL REFERENCES device_groups(id) ON DELETE CASCADE,
  device_id TEXT NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
  PRIMARY KEY (group_id, device_id)
);
CREATE INDEX device_group_members_device ON device_group_members(device_id);

CREATE TABLE user_groups (
  id TEXT PRIMARY KEY,
  org_id TEXT NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  created_at BIGINT NOT NULL,
  UNIQUE (org_id, name)
);
CREATE TABLE user_group_members (
  group_id TEXT NOT NULL REFERENCES user_groups(id) ON DELETE CASCADE,
  user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  PRIMARY KEY (group_id, user_id)
);
CREATE INDEX user_group_members_user ON user_group_members(user_id);

-- Access grants: who (a person, a group of people, or a legacy machine controller) may control what
-- (a device or a group of devices). Subjects and targets always belong to the grant's organization;
-- rows pointing at deleted objects are removed by the application and ignored by the view below.
CREATE TABLE grants (
  id TEXT PRIMARY KEY,
  org_id TEXT NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  subject_type TEXT NOT NULL CHECK (subject_type IN ('user', 'user_group', 'controller')),
  subject_id TEXT NOT NULL,
  target_type TEXT NOT NULL CHECK (target_type IN ('device', 'device_group')),
  target_id TEXT NOT NULL,
  created_at BIGINT NOT NULL,
  UNIQUE (subject_type, subject_id, target_type, target_id)
);
CREATE INDEX grants_org ON grants(org_id);
CREATE INDEX grants_target ON grants(target_type, target_id);

-- Every (controller, device) pair allowed to start an assigned session, from direct assignments and grants.
CREATE VIEW effective_assignments AS
WITH grant_devices AS (
  SELECT g.org_id, g.subject_type, g.subject_id, d.id AS device_id
  FROM grants g JOIN devices d ON d.id = g.target_id AND d.org_id = g.org_id
  WHERE g.target_type = 'device'
  UNION
  SELECT g.org_id, g.subject_type, g.subject_id, m.device_id
  FROM grants g
  JOIN device_groups dg ON dg.id = g.target_id AND dg.org_id = g.org_id
  JOIN device_group_members m ON m.group_id = dg.id
  WHERE g.target_type = 'device_group'
),
controller_subjects AS (
  SELECT c.id AS controller_id, c.org_id, 'controller' AS subject_type, c.id AS subject_id FROM controllers c
  UNION ALL
  SELECT c.id, c.org_id, 'user', u.id FROM controllers c JOIN users u ON u.id = c.user_id
  UNION ALL
  SELECT c.id, c.org_id, 'user_group', m.group_id
  FROM controllers c JOIN user_group_members m ON m.user_id = c.user_id
)
SELECT a.controller_id, a.device_id FROM assignments a
UNION
SELECT s.controller_id, gd.device_id
FROM controller_subjects s
JOIN grant_devices gd ON gd.subject_type = s.subject_type AND gd.subject_id = s.subject_id AND gd.org_id = s.org_id;
