-- PACT-home schema (revised). PostgreSQL 15+.
-- Three API roles: caregiver_api, admin_api, device_api.
-- Raw records are append-only: no role can UPDATE or DELETE them.

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE SCHEMA core;      -- families, accounts, devices, settings
CREATE SCHEMA profile;   -- identifying and background information (admin only)
CREATE SCHEMA episodes;  -- marks, reviews, presence (caregiver: own family; admin: all)
CREATE SCHEMA signals;   -- sensor data and rollups (admin only; watch writes)

-- ───────────────────────── roles
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'caregiver_api') THEN CREATE ROLE caregiver_api NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'admin_api')     THEN CREATE ROLE admin_api NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'device_api')    THEN CREATE ROLE device_api NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pacthome_app')  THEN
    CREATE ROLE pacthome_app LOGIN IN ROLE caregiver_api, admin_api, device_api;  -- set the password outside the repo
  END IF;
END $$;

-- ───────────────────────── settings (one place for study parameters)
CREATE TABLE core.study_config (
  key   TEXT PRIMARY KEY,
  value NUMERIC NOT NULL,
  note  TEXT
);
INSERT INTO core.study_config VALUES
 ('eda_min_us',        0.05, 'Kleckner et al. 2018, rule 1'),
 ('eda_max_us',        60,   'Kleckner et al. 2018, rule 1'),
 ('eda_max_slope_us_s',10,   'Kleckner et al. 2018, rule 2'),
 ('temp_min_c',        30,   'Kleckner et al. 2018, rule 3; check against Galaxy Watch8 values'),
 ('temp_max_c',        40,   'Kleckner et al. 2018, rule 3'),
 ('transition_s',      5,    'Kleckner et al. 2018, rule 4'),
 ('warmup_min',        15,   'R21: first 15 minutes of each wear period excluded'),
 ('valid_day_hours',   8,    'R21: tolerated day = at least 8 hours of wear'),
 ('upload_interval_min',10,  'Watch uploads a batch this often while connected');

-- ───────────────────────── core
CREATE TABLE core.families (
  family_id        TEXT PRIMARY KEY,                 -- D-01, D-02 …
  cohort_label     TEXT,
  started_on       DATE,
  time_zone        TEXT NOT NULL DEFAULT 'America/New_York',
  comm_groups      TEXT[],                           -- from caregiver app setup
  watch_marking_on BOOLEAN NOT NULL DEFAULT TRUE,
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE SEQUENCE core.family_seq START 1;

CREATE TABLE core.accounts (
  account_id   TEXT PRIMARY KEY,                     -- caregiver: family ID; admin: staff login
  role         TEXT NOT NULL CHECK (role IN ('caregiver','admin')),
  family_id    TEXT REFERENCES core.families,        -- required for caregivers
  secret_hash  TEXT NOT NULL,                        -- bcrypt hash of PIN or password
  active       BOOLEAN NOT NULL DEFAULT TRUE,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (role = 'admin' OR family_id IS NOT NULL)
);

CREATE TABLE core.devices (
  device_id   TEXT PRIMARY KEY,
  family_id   TEXT NOT NULL REFERENCES core.families,
  device_type TEXT NOT NULL CHECK (device_type IN ('watch','phone')),
  paired_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  unpaired_at TIMESTAMPTZ
);

-- ───────────────────────── profile (admin only)
CREATE TABLE profile.family_profile (
  family_id              TEXT PRIMARY KEY REFERENCES core.families,
  adult_name             TEXT,
  caregiver_name         TEXT,
  caregiver_relationship TEXT,
  date_of_birth          DATE,
  age_at_enrolment       SMALLINT,
  gender                 TEXT,
  state                  TEXT,
  diagnosis              TEXT,
  intellectual_disability BOOLEAN,
  minimally_speaking     BOOLEAN,
  support_needs          TEXT,
  household              TEXT,
  caregiver_may_view_eda BOOLEAN NOT NULL DEFAULT FALSE,  -- adult/LAR permission for the interview
  notes                  TEXT,
  recorded_at            TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ───────────────────────── episodes
CREATE TABLE episodes.episode_labels (
  label_id   UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  family_id  TEXT NOT NULL REFERENCES core.families,
  text       TEXT NOT NULL,
  position   SMALLINT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  retired_at TIMESTAMPTZ                               -- set once; label is never deleted
);

-- One row per button press, exactly as recorded. Never edited.
CREATE TABLE episodes.marks (
  mark_id      UUID PRIMARY KEY,                      -- generated on the device, so re-sends are ignored
  family_id    TEXT NOT NULL REFERENCES core.families,
  source       TEXT NOT NULL CHECK (source IN ('watch','app')),
  device_id    TEXT REFERENCES core.devices,
  pressed_at   TIMESTAMPTZ NOT NULL,
  reported_lag INTERVAL,                              -- app: "how long ago did it begin?"
  label_id     UUID REFERENCES episodes.episode_labels,
  signs        TEXT,
  received_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Evening review decisions. One decision per press; added episodes have no press.
CREATE TABLE episodes.review_entries (
  entry_id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  family_id            TEXT NOT NULL REFERENCES core.families,
  review_day           DATE NOT NULL,
  mark_id              UUID UNIQUE REFERENCES episodes.marks,
  decision             TEXT NOT NULL CHECK (decision IN ('confirmed','rejected','added')),
  linked_mark_id       UUID REFERENCES episodes.marks,  -- second press for the same episode
  added_start          TIMESTAMPTZ,                      -- for added (missed) episodes
  device_reported_lag  INTERVAL,                         -- lag for a watch press, asked at review
  episode_type         TEXT CHECK (episode_type IN ('distress','agitation','withdrawal')),
  severity             SMALLINT CHECK (severity BETWEEN 1 AND 5),
  aggression           BOOLEAN,
  property_destruction BOOLEAN,
  self_injury          BOOLEAN,
  first_signs_at       TIMESTAMPTZ,
  entered_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK ((decision = 'added') = (mark_id IS NULL)),
  CHECK (decision <> 'added' OR added_start IS NOT NULL)
);

CREATE TABLE episodes.evening_reviews (
  family_id         TEXT NOT NULL REFERENCES core.families,
  review_day        DATE NOT NULL,
  submitted_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  auto_submitted    BOOLEAN NOT NULL DEFAULT FALSE,     -- the 11:59 PM submission
  triggers          TEXT,
  context           TEXT,
  device_discomfort TEXT,
  seizure_occurred  BOOLEAN,
  seizure_notes     TEXT,
  prn_medication    BOOLEAN,
  prn_notes         TEXT,
  PRIMARY KEY (family_id, review_day)
);

CREATE TABLE episodes.device_removals (
  removal_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  family_id  TEXT NOT NULL REFERENCES core.families,
  review_day DATE NOT NULL,
  removed_at TIMESTAMPTZ NOT NULL,
  put_back_at TIMESTAMPTZ,
  reason     TEXT
);

-- Check-in / check-out as events, so nothing is ever overwritten.
CREATE TABLE episodes.presence_events (
  event_id  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  family_id TEXT NOT NULL REFERENCES core.families,
  kind      TEXT NOT NULL CHECK (kind IN ('check_in','check_out')),
  at        TIMESTAMPTZ NOT NULL,
  automatic BOOLEAN NOT NULL DEFAULT FALSE           -- closed by the nightly job
);

-- ───────────────────────── signals
CREATE TABLE signals.uploads (
  upload_id   UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  device_id   TEXT NOT NULL REFERENCES core.devices,
  family_id   TEXT NOT NULL REFERENCES core.families,
  sha256      TEXT NOT NULL UNIQUE,                   -- same batch twice = no-op
  batch_start TIMESTAMPTZ NOT NULL,
  batch_end   TIMESTAMPTZ NOT NULL,
  raw_path    TEXT,                                   -- original file as received
  received_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 1 Hz streams. One row per second. Partition by month in production.
CREATE TABLE signals.samples (
  family_id   TEXT NOT NULL REFERENCES core.families,
  recorded_at TIMESTAMPTZ NOT NULL,
  eda_us      REAL,
  heart_rate_bpm      SMALLINT,
  hr_status   SMALLINT,          -- SDK HEART_RATE_STATUS: 1 ok, -2 motion, -3 off wrist, -8, -10 weak
  skin_temp_c REAL,
  movement_g  REAL,              -- mean |acceleration| - 1 g over this second, computed on the watch
  upload_id   UUID REFERENCES signals.uploads,
  PRIMARY KEY (family_id, recorded_at)
);

-- Every beat. A 1 Hz heart-rate reading can carry several inter-beat intervals.
--
-- Two times, deliberately. delivered_at is the stamp the sensor put on the
-- whole delivery, identical for every beat in it and never recomputed.
-- beat_at is where the forward reconstruction placed this beat inside that
-- window. The key is built on what the device reported, so the reconstruction
-- can be redone without touching it. It has been wrong once already.
CREATE TABLE signals.ibi (
  family_id    TEXT NOT NULL REFERENCES core.families,
  delivered_at TIMESTAMPTZ NOT NULL,
  seq          INTEGER NOT NULL,
  beat_at      TIMESTAMPTZ NOT NULL,
  ibi_ms       SMALLINT NOT NULL,
  ibi_status   SMALLINT,          -- SDK IBI_STATUS_LIST: 0 normal, -1 error
  PRIMARY KEY (family_id, delivered_at, seq)
);

-- Analysis orders by beat time; the key orders by delivery.
CREATE INDEX ibi_beat_at ON signals.ibi (family_id, beat_at);

-- Raw 25 Hz accelerometer, kept as compressed files. A pointer, not the data.
CREATE TABLE signals.accel_files (
  upload_id    UUID PRIMARY KEY REFERENCES signals.uploads,
  family_id    TEXT NOT NULL REFERENCES core.families,
  storage_path TEXT NOT NULL,
  byte_size    BIGINT NOT NULL,
  reading_count INTEGER
);

-- When the watch deliberately turned a tracker off (battery), so a planned gap is not read as non-wear.
CREATE TABLE signals.tracker_events (
  family_id TEXT NOT NULL REFERENCES core.families,
  at        TIMESTAMPTZ NOT NULL,
  tracker   TEXT NOT NULL,
  state     TEXT NOT NULL CHECK (state IN ('on','off')),
  reason    TEXT,
  PRIMARY KEY (family_id, at, tracker)
);

-- Derived level 1: one row per minute. Rebuilt for the minutes an upload touches.
CREATE TABLE signals.minute_summary (
  family_id      TEXT NOT NULL,
  minute_start   TIMESTAMPTZ NOT NULL,
  local_day      DATE NOT NULL,
  n_seconds      SMALLINT NOT NULL,
  n_worn         SMALLINT NOT NULL,
  n_eda_valid    SMALLINT NOT NULL,
  n_out_of_range SMALLINT NOT NULL,
  n_too_fast     SMALLINT NOT NULL,
  n_temp         SMALLINT NOT NULL,
  n_transition   SMALLINT NOT NULL,
  n_warmup       SMALLINT NOT NULL,
  n_hr_valid     SMALLINT NOT NULL,
  worn           BOOLEAN NOT NULL,   -- most seconds worn
  eda_valid      BOOLEAN NOT NULL,   -- most seconds valid (R21 minute rule)
  movement_g     REAL,
  PRIMARY KEY (family_id, minute_start)
);

-- Derived level 2: one row per family per local day. Rebuilt whenever new data arrives for that day.
CREATE TABLE signals.daily_rollup (
  family_id        TEXT NOT NULL,
  local_day        DATE NOT NULL,
  worn_minutes     INTEGER NOT NULL,
  eda_valid_minutes INTEGER NOT NULL,
  warmup_minutes   INTEGER NOT NULL,
  lost_out_of_range_s INTEGER NOT NULL,
  lost_too_fast_s  INTEGER NOT NULL,
  lost_temp_s      INTEGER NOT NULL,
  lost_transition_s INTEGER NOT NULL,
  hr_valid_minutes INTEGER NOT NULL,
  tolerated_day    BOOLEAN NOT NULL,  -- worn >= valid_day_hours
  last_upload_at   TIMESTAMPTZ,
  computed_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (family_id, local_day)
);

-- Admin picks 3-5 episodes per dyad for the week-9 interview (R21 Aim 2).
CREATE TABLE signals.interview_selections (
  family_id    TEXT NOT NULL REFERENCES core.families,
  episode_key  TEXT NOT NULL,          -- mark_id or review entry_id from episodes.episode_list
  kind         TEXT NOT NULL CHECK (kind IN ('with_departure','without_departure','false_alarm')),
  window_start TIMESTAMPTZ NOT NULL,
  window_end   TIMESTAMPTZ NOT NULL,
  selected_by  TEXT NOT NULL,
  selected_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (family_id, episode_key)
);