-- Security and correctness hardening: shared policy publish state, verification channels, billing event ordering,
-- and indexes for periodic sweeps and cascades.

-- Last network policy digest written to each Headscale shard by any API instance.
CREATE TABLE IF NOT EXISTS network_policy_state (
  shard_id TEXT PRIMARY KEY,
  digest TEXT NOT NULL,
  published_at BIGINT NOT NULL
);

-- Verification codes are also sent by email; for channel 'email' the `phone` column holds the email address.
ALTER TABLE sms_verifications ADD COLUMN IF NOT EXISTS channel TEXT NOT NULL DEFAULT 'sms';
ALTER TABLE sms_verifications DROP CONSTRAINT IF EXISTS sms_verifications_channel_check;
ALTER TABLE sms_verifications ADD CONSTRAINT sms_verifications_channel_check CHECK (channel IN ('sms', 'email'));
CREATE INDEX IF NOT EXISTS sms_verifications_expires_idx ON sms_verifications (expires);
CREATE INDEX IF NOT EXISTS sms_verifications_ip_idx ON sms_verifications (source_ip, created_at DESC);

-- Ignore billing events older than the last one applied to an organization.
ALTER TABLE organizations ADD COLUMN IF NOT EXISTS billing_event_at BIGINT;
CREATE UNIQUE INDEX IF NOT EXISTS organizations_billing_customer_idx
  ON organizations (billing_customer_id) WHERE billing_customer_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS connection_attempts_window_idx ON connection_attempts (window_ends);
CREATE INDEX IF NOT EXISTS network_admissions_expires_idx ON network_admissions (expires);
CREATE INDEX IF NOT EXISTS pairing_jobs_expires_idx ON pairing_jobs (expires);
CREATE INDEX IF NOT EXISTS leases_controller_idx ON leases (controller_id);
CREATE INDEX IF NOT EXISTS leases_expires_idx ON leases (expires);

-- Failed approval-code guesses per actor (pending device / controller requests).
CREATE TABLE IF NOT EXISTS approval_attempts (
  actor TEXT PRIMARY KEY,
  failures INTEGER NOT NULL DEFAULT 0,
  window_ends BIGINT NOT NULL
);
