-- H5: commercial plans, quotas, trial/grace expiration, custom domains, self-service signup & billing webhooks.

ALTER TABLE organizations
  ADD COLUMN user_limit INTEGER,
  ADD COLUMN concurrent_session_limit INTEGER,
  ADD COLUMN billing_status TEXT NOT NULL DEFAULT 'active'
    CHECK (billing_status IN ('trialing', 'active', 'past_due', 'canceled')),
  ADD COLUMN expires_at BIGINT,
  ADD COLUMN grace_until BIGINT,
  ADD COLUMN custom_domain TEXT UNIQUE,
  ADD COLUMN billing_customer_id TEXT,
  ADD COLUMN billing_email TEXT;

CREATE TABLE signup_verifications (
  token_hash TEXT PRIMARY KEY,
  org_name TEXT NOT NULL,
  slug TEXT NOT NULL,
  owner_name TEXT NOT NULL,
  email TEXT NOT NULL,
  password_hash TEXT NOT NULL,
  source_ip TEXT NOT NULL,
  created_at BIGINT NOT NULL,
  expires BIGINT NOT NULL
);
CREATE INDEX signup_verifications_expires ON signup_verifications(expires);
CREATE INDEX signup_verifications_slug ON signup_verifications(slug);

CREATE TABLE billing_events (
  event_id TEXT PRIMARY KEY,
  org_id TEXT REFERENCES organizations(id) ON DELETE SET NULL,
  event_type TEXT NOT NULL,
  payload JSONB NOT NULL,
  received_at BIGINT NOT NULL
);
CREATE INDEX billing_events_org ON billing_events(org_id, received_at DESC);
