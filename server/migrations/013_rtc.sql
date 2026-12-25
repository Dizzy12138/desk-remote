-- Signaling is scoped to a live lease and vanishes with it. Never write SDP into history.
ALTER TABLE devices ADD COLUMN rtc BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE leases ADD COLUMN rtc BOOLEAN NOT NULL DEFAULT FALSE,
  ADD COLUMN rtc_host JSONB NOT NULL DEFAULT '[]',
  ADD COLUMN rtc_controller JSONB NOT NULL DEFAULT '[]';
