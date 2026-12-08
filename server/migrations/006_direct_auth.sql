-- Direct email & phone sign-up/sign-in without organization slug, pluggable SMS verification,
-- and user-owned one-step host enrollment grants.

ALTER TABLE users
  ADD COLUMN IF NOT EXISTS phone TEXT;

CREATE UNIQUE INDEX IF NOT EXISTS users_org_phone_idx
  ON users (org_id, phone) WHERE phone IS NOT NULL;

CREATE INDEX IF NOT EXISTS users_lower_email_idx
  ON users (LOWER(email));

CREATE INDEX IF NOT EXISTS users_phone_lookup_idx
  ON users (phone) WHERE phone IS NOT NULL;

ALTER TABLE deployments
  ADD COLUMN IF NOT EXISTS owner_user_id TEXT REFERENCES users(id) ON DELETE SET NULL;

CREATE TABLE IF NOT EXISTS sms_verifications (
  id TEXT PRIMARY KEY,
  phone TEXT NOT NULL,
  purpose TEXT NOT NULL CHECK (purpose IN ('register', 'login')),
  code_hash TEXT NOT NULL,
  attempts INTEGER NOT NULL DEFAULT 0,
  source_ip TEXT,
  created_at BIGINT NOT NULL,
  expires BIGINT NOT NULL
);

CREATE INDEX IF NOT EXISTS sms_verifications_phone_idx
  ON sms_verifications (phone, created_at DESC);
