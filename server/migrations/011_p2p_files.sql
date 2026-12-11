-- Peer-to-peer file transfer over the mesh, with server relay as fallback.
ALTER TABLE devices ADD COLUMN IF NOT EXISTS p2p_file_port INTEGER CHECK (p2p_file_port BETWEEN 1024 AND 65535);
ALTER TABLE leases ADD COLUMN IF NOT EXISTS transfer_token TEXT;

-- Which API replica holds a spooled file, so other replicas can forward requests to it.
ALTER TABLE session_files ADD COLUMN IF NOT EXISTS spool_node TEXT;
ALTER TABLE session_uploads ADD COLUMN IF NOT EXISTS spool_node TEXT;
