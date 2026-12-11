-- Indexes for the periodic sweeper (runs every few seconds on every API pod) and for foreign keys whose
-- ON DELETE actions would otherwise scan the whole referencing table.

-- Expired browser sessions, SSO states and password setup links are deleted by the sweeper.
CREATE INDEX IF NOT EXISTS web_sessions_expires_idx ON web_sessions (expires_at);
CREATE INDEX IF NOT EXISTS web_sessions_last_seen_idx ON web_sessions (last_seen_at);
CREATE INDEX IF NOT EXISTS oidc_states_expires_idx ON oidc_states (expires);
CREATE INDEX IF NOT EXISTS user_setup_tokens_expires_idx ON user_setup_tokens (expires);

-- Pending registration requests are counted by expiry on every unauthenticated request.
CREATE INDEX IF NOT EXISTS device_requests_expires_idx ON device_requests (expires);
CREATE INDEX IF NOT EXISTS controller_requests_expires_idx ON controller_requests (expires);

-- Foreign keys: deleting a device, user or controller must not scan these tables.
CREATE INDEX IF NOT EXISTS controllers_host_device_idx ON controllers (host_device_id) WHERE host_device_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS deployments_owner_user_idx ON deployments (owner_user_id) WHERE owner_user_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS invitations_device_idx ON invitations (device_id) WHERE device_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS controller_requests_controller_idx ON controller_requests (controller_id) WHERE controller_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS controller_invitations_controller_idx ON controller_invitations (controller_id);
CREATE INDEX IF NOT EXISTS deployments_org_idx ON deployments (org_id);
