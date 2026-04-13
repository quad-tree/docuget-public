-- worker_role.sql — Create and grant permissions for the video worker role.
--
-- Run this as a superuser (e.g. neondb_owner or your admin account)
-- AFTER applying prelude.sql + 042_video_index.sql.
--
-- Usage:
--   psql $SUPERUSER_URL -f worker_role.sql
--
-- The password below is a placeholder — replace with a real secret before
-- running in production.

-- ── Create the worker role (skip if already exists) ────────────────────
DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'worker') THEN
    CREATE ROLE worker WITH LOGIN PASSWORD 'CHANGE_ME';
  END IF;
END $$;

-- ── Grant connect + schema usage ───────────────────────────────────────
GRANT USAGE ON SCHEMA public TO worker;

-- ── Video Index Pipeline tables (from migration 042) ──────────────────
GRANT SELECT, INSERT, UPDATE, DELETE ON
  video_source,
  video_transcript,
  video_segment,
  video_assembly
TO worker;

-- ── Sequences (needed for TypeID default generation on INSERT) ─────────
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO worker;

-- ── Functions (typeid_generate_text is called by DEFAULT clauses) ──────
GRANT EXECUTE ON FUNCTION typeid_generate_text(text) TO worker;

-- ── Future tables (so you don't have to re-grant when adding more) ─────
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO worker;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT USAGE, SELECT ON SEQUENCES TO worker;
