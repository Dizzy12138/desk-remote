-- Host media capabilities (hardware encoders Sunshine found) used to negotiate stream profiles.
ALTER TABLE devices ADD COLUMN IF NOT EXISTS media JSONB;
