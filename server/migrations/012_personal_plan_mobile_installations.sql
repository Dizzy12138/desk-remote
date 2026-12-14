-- Consumer (direct-registration) workspaces move from the 14-day enterprise trial to the free,
-- non-expiring `personal` plan. Only workspaces created by `/v1/auth/direct/register` that are still
-- on the untouched trial are converted; organization signups and paid or operator-edited plans are left alone.
UPDATE organizations o
SET plan = 'personal', billing_status = 'active', expires_at = NULL, grace_until = NULL
WHERE o.plan = 'trial'
  AND o.billing_status = 'trialing'
  AND o.slug ~ '^u-[0-9a-f]{10}$'
  AND EXISTS (
    SELECT 1 FROM audit_events a
    WHERE a.org_id = o.id AND a.action = 'auth.direct-register'
  );

-- One personal mobile/web controller per app installation, so signing in on a second phone or the
-- PWA no longer rotates the key of the first. NULL keeps the legacy single shared controller.
ALTER TABLE controllers ADD COLUMN IF NOT EXISTS installation_id TEXT;
CREATE UNIQUE INDEX IF NOT EXISTS controllers_user_installation
  ON controllers (user_id, installation_id) WHERE installation_id IS NOT NULL;
