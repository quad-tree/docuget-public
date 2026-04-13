-- 042_video_index.sql
--
-- Creates the four tables that back the Video Index Pipeline:
--   video_source     — uploaded/downloaded video metadata + processing state
--   video_transcript — full transcript with word-level timestamps + Spanish FTS
--   video_segment    — indexed chunks with LLM-generated titles/tags/summaries
--   video_assembly   — compiled highlight/digest videos (edit decision list)
--
-- Spec: docuget-skills/plans/modules/video/video_index_pipeline.md#postgresql-schema
-- Followup order: docuget-skills/plans/modules/video/video_index_followup.md
--
-- These tables coexist with the existing video_pack* tables (migration 041)
-- and the video_render / video_asset tables from earlier work. The split:
--   video_pack*    — content-as-data source of truth (YAML mirror)
--   video_source*  — raw uploaded MP4s, transcribed + indexed for search
--   video_asset    — per-template media library
--   video_render   — per-render output history
--
-- Pipeline: ingest → transcribe (whisper) → index (LLM topic extraction) →
-- search (FTS) → assemble (EDL) → export (ffmpeg complex_filter).
--
-- Why now: worker code lives at /home/docuget/video-worker/ (21 files, done
-- 2026-04-04). This migration is the first step to wiring it into Docuget
-- proper. Subsequent steps (P0-2..P0-5): Prisma models, backend fns, API
-- routes, worker deploy.

BEGIN;

-- ─── 1. video_source — the original uploaded/downloaded video ───────────
CREATE TABLE IF NOT EXISTS video_source (
  id          TEXT PRIMARY KEY DEFAULT typeid_generate_text('vsrc'),
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  company_id  UUID NOT NULL REFERENCES company(id) ON DELETE CASCADE,

  -- Source info
  title       VARCHAR(500) NOT NULL,
  description TEXT,
  source_url  TEXT,                    -- original URL (YouTube, etc.) if downloaded
  s3_key      TEXT NOT NULL,           -- stored copy in R2
  s3_url      TEXT NOT NULL,           -- CDN URL

  -- Extracted metadata (from ffprobe)
  duration_ms     INTEGER NOT NULL,
  width           INTEGER,
  height          INTEGER,
  codec           VARCHAR(50),
  bitrate_kbps    INTEGER,
  file_size_bytes BIGINT,

  -- Processing state
  status        VARCHAR(30) NOT NULL DEFAULT 'uploaded',  -- uploaded|extracting|transcribing|indexing|ready|error
  audio_s3_key  TEXT,                  -- extracted audio WAV
  metadata_json JSONB DEFAULT '{}',    -- full ffprobe output
  language      VARCHAR(10),           -- detected language (es, en, etc.)

  -- Tags
  tags          TEXT[] DEFAULT '{}',

  error_message TEXT
);

CREATE INDEX IF NOT EXISTS video_source_company_idx ON video_source (company_id);
CREATE INDEX IF NOT EXISTS video_source_status_idx  ON video_source (status);
CREATE INDEX IF NOT EXISTS video_source_tags_idx    ON video_source USING gin (tags);

COMMENT ON TABLE video_source IS 'Raw video files uploaded/ingested. Source of truth for the pipeline; children (transcript, segment) cascade on delete.';
COMMENT ON COLUMN video_source.status IS 'uploaded | extracting | transcribing | indexing | ready | error';

-- ─── 2. video_transcript — full transcript with timing ─────────────────
CREATE TABLE IF NOT EXISTS video_transcript (
  id          TEXT PRIMARY KEY DEFAULT typeid_generate_text('vtrans'),
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  source_id   TEXT NOT NULL REFERENCES video_source(id) ON DELETE CASCADE,

  -- Transcript data
  format      VARCHAR(10) NOT NULL DEFAULT 'vtt',  -- vtt|srt|json
  content     TEXT NOT NULL,            -- full WebVTT/SRT text
  word_json   JSONB,                    -- word-level timestamps (from whisper)
  language    VARCHAR(10) NOT NULL,     -- detected language
  model       VARCHAR(100),             -- whisper model used (e.g., "medium")

  -- Full-text search — language-aware via CASE dispatch on the `language`
  -- column. Each branch resolves to a constant regconfig so the whole
  -- expression stays IMMUTABLE, which is required for STORED generation.
  -- Languages not listed fall through to `simple` (no stemming, no
  -- stopword filtering) — works for any text, just less clever. Add more
  -- language branches here as needed.
  plain_text    TEXT NOT NULL,
  search_vector TSVECTOR GENERATED ALWAYS AS (
    to_tsvector(
      CASE language
        WHEN 'es' THEN 'spanish'::regconfig
        WHEN 'en' THEN 'english'::regconfig
        WHEN 'fr' THEN 'french'::regconfig
        WHEN 'pt' THEN 'portuguese'::regconfig
        WHEN 'de' THEN 'german'::regconfig
        WHEN 'it' THEN 'italian'::regconfig
        ELSE 'simple'::regconfig
      END,
      plain_text
    )
  ) STORED,

  UNIQUE (source_id, language)           -- one transcript per language
);

CREATE INDEX IF NOT EXISTS video_transcript_source_idx ON video_transcript (source_id);
CREATE INDEX IF NOT EXISTS video_transcript_search_idx ON video_transcript USING gin (search_vector);

COMMENT ON TABLE video_transcript IS 'Full transcripts (WebVTT/SRT) keyed by source + language. One row per language per source.';
COMMENT ON COLUMN video_transcript.word_json IS 'Whisper word-level timing array: [{start_ms, end_ms, word, confidence}, ...]';

-- ─── 3. video_segment — indexed chunk with topic metadata ──────────────
CREATE TABLE IF NOT EXISTS video_segment (
  id            TEXT PRIMARY KEY DEFAULT typeid_generate_text('vseg'),
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  source_id     TEXT NOT NULL REFERENCES video_source(id) ON DELETE CASCADE,
  transcript_id TEXT NOT NULL REFERENCES video_transcript(id) ON DELETE CASCADE,

  -- Timing
  start_ms    INTEGER NOT NULL,
  end_ms      INTEGER NOT NULL,
  duration_ms INTEGER GENERATED ALWAYS AS (end_ms - start_ms) STORED,

  -- Content (LLM-extracted)
  text        TEXT NOT NULL,             -- transcript text for this segment
  title       VARCHAR(500),              -- LLM-generated title
  summary     TEXT,                      -- LLM-generated summary
  tags        TEXT[] DEFAULT '{}',       -- LLM-extracted topic tags
  key_terms   TEXT[] DEFAULT '{}',       -- important terms/phrases
  difficulty  VARCHAR(20),               -- beginner|intermediate|advanced
  language    VARCHAR(10),

  -- Visual reference
  thumbnail_s3_key TEXT,                 -- keyframe thumbnail

  -- Weighted FTS (title > text), language-aware via the same CASE
  -- dispatch pattern as video_transcript. See that table for the full
  -- explanation. Tags are NOT in the search_vector because array_to_string
  -- and tags::text are STABLE (not IMMUTABLE) and can't be used in a
  -- STORED generated column. Tag search uses the dedicated GIN index on
  -- `tags` below via `@>` / `&&` — faster for exact-tag lookups anyway.
  search_vector TSVECTOR GENERATED ALWAYS AS (
    setweight(
      to_tsvector(
        CASE language
          WHEN 'es' THEN 'spanish'::regconfig
          WHEN 'en' THEN 'english'::regconfig
          WHEN 'fr' THEN 'french'::regconfig
          WHEN 'pt' THEN 'portuguese'::regconfig
          WHEN 'de' THEN 'german'::regconfig
          WHEN 'it' THEN 'italian'::regconfig
          ELSE 'simple'::regconfig
        END,
        coalesce(title, '')
      ),
      'A'
    ) ||
    setweight(
      to_tsvector(
        CASE language
          WHEN 'es' THEN 'spanish'::regconfig
          WHEN 'en' THEN 'english'::regconfig
          WHEN 'fr' THEN 'french'::regconfig
          WHEN 'pt' THEN 'portuguese'::regconfig
          WHEN 'de' THEN 'german'::regconfig
          WHEN 'it' THEN 'italian'::regconfig
          ELSE 'simple'::regconfig
        END,
        text
      ),
      'B'
    )
  ) STORED,

  -- Ordering
  segment_index INTEGER NOT NULL,        -- 0-based position in video

  metadata      JSONB DEFAULT '{}'
);

CREATE INDEX IF NOT EXISTS video_segment_source_idx ON video_segment (source_id);
CREATE INDEX IF NOT EXISTS video_segment_timing_idx ON video_segment (source_id, start_ms);
CREATE INDEX IF NOT EXISTS video_segment_search_idx ON video_segment USING gin (search_vector);
CREATE INDEX IF NOT EXISTS video_segment_tags_idx   ON video_segment USING gin (tags);

COMMENT ON TABLE video_segment IS 'LLM-indexed chunks of a transcript with topic metadata. Multi-language FTS (es/en/fr/pt/de/it + simple fallback) on title+text; tag queries use the dedicated GIN index on `tags`.';
COMMENT ON COLUMN video_segment.search_vector IS 'Weighted tsvector: title=A, text=B. Language is dispatched via CASE on the `language` column. Tag search is not in the tsvector (array_to_string is STABLE, incompatible with STORED generation); use the tags GIN index with @>/&& instead.';

-- ─── 4. video_assembly — a compiled highlight/digest ───────────────────
CREATE TABLE IF NOT EXISTS video_assembly (
  id          TEXT PRIMARY KEY DEFAULT typeid_generate_text('vasm'),
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  company_id  UUID NOT NULL REFERENCES company(id) ON DELETE CASCADE,
  created_by  TEXT,                       -- user who created the assembly

  -- Assembly info
  title       VARCHAR(500) NOT NULL,
  description TEXT,

  -- Edit Decision List (the recipe)
  edl_json    JSONB NOT NULL,             -- segments, transitions, intro/outro

  -- Processing
  status      VARCHAR(30) NOT NULL DEFAULT 'draft',  -- draft|queued|processing|ready|error

  -- Output
  output_s3_key      TEXT,
  output_s3_url      TEXT,
  output_duration_ms INTEGER,
  output_file_size   BIGINT,
  thumbnail_s3_key   TEXT,

  -- Script (the generated ffmpeg commands)
  render_script TEXT,                     -- bash script for ffmpeg assembly

  -- Metadata
  tags          TEXT[] DEFAULT '{}',
  metadata      JSONB DEFAULT '{}',
  error_message TEXT
);

CREATE INDEX IF NOT EXISTS video_assembly_company_idx ON video_assembly (company_id);
CREATE INDEX IF NOT EXISTS video_assembly_status_idx  ON video_assembly (status);

COMMENT ON TABLE video_assembly IS 'Compiled highlight/digest videos built from an EDL referencing video_segment rows. Assembled by ffmpeg complex_filter.';
COMMENT ON COLUMN video_assembly.edl_json IS 'Edit Decision List: { segments: [{segment_id, trim?, transition?}], intro?, outro?, title_cards? }';
COMMENT ON COLUMN video_assembly.status IS 'draft | queued | processing | ready | error';

COMMIT;

-- ─── Rollback (manual, if needed) ──────────────────────────────────────
-- BEGIN;
-- DROP TABLE IF EXISTS video_assembly;
-- DROP TABLE IF EXISTS video_segment;
-- DROP TABLE IF EXISTS video_transcript;
-- DROP TABLE IF EXISTS video_source;
-- COMMIT;
