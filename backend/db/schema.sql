-- ============================================================
-- Excapism Passenger Manifest — Schema (PostgreSQL 14+)
-- ============================================================
-- Design notes:
-- - trip_seq is a real Postgres SEQUENCE, not a value tracked in app code.
--   That gives atomic, ever-increasing trip numbers for free — two people
--   creating a trip at the same instant can never get the same number, and
--   deleting a trip never frees its number back up for reuse. The frontend
--   previously approximated this with an in-memory counter; a sequence is
--   the real version of that guarantee.
-- - trips.history is append-only JSONB (status + timestamp per change) —
--   simple, and matches exactly what the frontend already renders as the
--   trip's status log. No separate audit table needed for this app's scale.
-- - app_settings is a single-row table (id is CHECK'd to always be 1) that
--   holds the trip-numbering format (prefix / includeYear / padding) — the
--   same pattern the accounting app uses for its own settings.
-- - Every statement below is safe to re-run: types use a DO block with
--   exception handling (Postgres has no native "CREATE TYPE IF NOT
--   EXISTS"), and everything else uses IF NOT EXISTS / ON CONFLICT. Paste
--   the whole file and run it any number of times without worrying about
--   what already landed from a previous partial run.
-- ============================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;  -- gen_random_uuid()
CREATE EXTENSION IF NOT EXISTS citext;    -- case-insensitive email

DO $$ BEGIN
  CREATE TYPE user_role AS ENUM ('user', 'approver', 'admin');
EXCEPTION WHEN duplicate_object THEN null; END $$;

DO $$ BEGIN
  CREATE TYPE trip_type AS ENUM ('open', 'private');
EXCEPTION WHEN duplicate_object THEN null; END $$;

DO $$ BEGIN
  CREATE TYPE trip_status AS ENUM ('Draft', 'Pending', 'Approved', 'Declined', 'Cancelled', 'Completed');
EXCEPTION WHEN duplicate_object THEN null; END $$;

DO $$ BEGIN
  CREATE TYPE payment_status AS ENUM ('Pending', 'Deposit', 'Paid', 'Cancelled');
EXCEPTION WHEN duplicate_object THEN null; END $$;

DO $$ BEGIN
  CREATE TYPE ticket_purchaser AS ENUM ('Self Purchase', 'Excapism');
EXCEPTION WHEN duplicate_object THEN null; END $$;

DO $$ BEGIN
  CREATE TYPE ticket_status AS ENUM ('Pending', 'Purchased');
EXCEPTION WHEN duplicate_object THEN null; END $$;

-- ---------------------------------------------------------------
-- Users & auth
-- ---------------------------------------------------------------
CREATE TABLE IF NOT EXISTS users (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name          TEXT NOT NULL,
  email         CITEXT UNIQUE NOT NULL,
  password_hash TEXT NOT NULL,
  role          user_role NOT NULL DEFAULT 'user',
  is_temp       BOOLEAN NOT NULL DEFAULT false,  -- created via the "temporary account" quick-start
  is_active     BOOLEAN NOT NULL DEFAULT true,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------
-- Trip numbering
-- ---------------------------------------------------------------
CREATE SEQUENCE IF NOT EXISTS trip_seq START 1;

-- ---------------------------------------------------------------
-- Trips
-- ---------------------------------------------------------------
CREATE TABLE IF NOT EXISTS trips (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  seq          INT NOT NULL UNIQUE DEFAULT nextval('trip_seq'),
  name         TEXT NOT NULL,
  type         trip_type NOT NULL DEFAULT 'open',
  destination  TEXT,
  start_date   DATE,
  end_date     DATE,
  status       trip_status NOT NULL DEFAULT 'Draft',
  history      JSONB NOT NULL DEFAULT '[]',  -- [{ "status": "Draft", "date": "2026-08-22T..." }, ...]
  created_by   UUID REFERENCES users(id) ON DELETE SET NULL,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  last_edited_by UUID REFERENCES users(id) ON DELETE SET NULL,
  last_edited_at TIMESTAMPTZ,
  -- A separate, unguessable token for the public self-registration link —
  -- deliberately NOT the trip's real id, so it can be shared publicly
  -- without exposing (or letting anyone guess) internal identifiers, and
  -- so it could be regenerated/revoked later without renumbering the trip.
  public_token TEXT UNIQUE DEFAULT encode(gen_random_bytes(16), 'hex')
);

CREATE INDEX IF NOT EXISTS idx_trips_status ON trips(status);
CREATE INDEX IF NOT EXISTS idx_trips_type_destination ON trips(type, destination);  -- for bulk-import grouping lookups

-- Migration path for databases that already had trips before "last
-- edited by" existed — safe to re-run.
ALTER TABLE trips ADD COLUMN IF NOT EXISTS last_edited_by UUID REFERENCES users(id) ON DELETE SET NULL;
ALTER TABLE trips ADD COLUMN IF NOT EXISTS last_edited_at TIMESTAMPTZ;
-- No separate index for public_token: its UNIQUE constraint below already
-- creates one automatically (visible as trips_public_token_key).

-- Migration path for databases that already had the trips table before
-- self-registration links existed — safe to re-run. Because
-- gen_random_bytes() is volatile, Postgres evaluates it fresh per
-- existing row during this ALTER, so every pre-existing trip gets its
-- own distinct token too, not one shared value.
ALTER TABLE trips ADD COLUMN IF NOT EXISTS public_token TEXT UNIQUE DEFAULT encode(gen_random_bytes(16), 'hex');

-- Two further trip-level statuses, tracked alongside the approval status:
--   pay_status — Draft / Pending Payment / Paid / Cancelled
--   ops_status — Pending Ops / Ongoing / Onhold / Ready / Rejected / Completed
-- Safe to re-run.
ALTER TABLE trips ADD COLUMN IF NOT EXISTS pay_status TEXT NOT NULL DEFAULT 'Draft'
  CHECK (pay_status IN ('Draft','Pending Payment','Paid','Cancelled'));
ALTER TABLE trips ADD COLUMN IF NOT EXISTS ops_status TEXT NOT NULL DEFAULT 'Pending Ops'
  CHECK (ops_status IN ('Pending Ops','Ongoing','Onhold','Ready','Rejected','Completed'));

-- Operations checklist: one JSON document per trip (accommodation, flights
-- to/return, add-ons, and the per-passenger assignments + tick boxes).
-- Safe to re-run.
ALTER TABLE trips ADD COLUMN IF NOT EXISTS ops_checklist JSONB NOT NULL DEFAULT '{}'::jsonb;

-- ---------------------------------------------------------------
-- Passengers
-- ---------------------------------------------------------------
CREATE TABLE IF NOT EXISTS passengers (
  id                 UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  trip_id            UUID NOT NULL REFERENCES trips(id) ON DELETE CASCADE,
  name               TEXT NOT NULL,
  dob                DATE,
  phone              TEXT,
  id_number          TEXT,
  medical_condition  TEXT,
  amount             NUMERIC(12,2) NOT NULL DEFAULT 0,
  deposit_amount     NUMERIC(12,2) NOT NULL DEFAULT 0,
  -- How much of the remaining balance (amount - deposit_amount) has been
  -- paid so far. Tracked separately from deposit_amount so a deposit and
  -- a later partial/full balance payment can both be recorded.
  balance_paid       NUMERIC(12,2) NOT NULL DEFAULT 0,
  payment_status     payment_status NOT NULL DEFAULT 'Pending',
  ticket_purchaser   ticket_purchaser,             -- who's buying the flight ticket — set once the trip is Approved
  ticket_status      ticket_status NOT NULL DEFAULT 'Pending',
  airline            TEXT,
  booking_reference  TEXT,
  passport_number    TEXT,
  passport_expiry    DATE,
  -- Person in charge: the staff member who added this passenger, or
  -- who shared the registration link they used to add themselves.
  -- Never reassigned after the fact — this records who's responsible
  -- for having brought this passenger on, not who last touched the row.
  pic_id             UUID REFERENCES users(id) ON DELETE SET NULL,
  notes              TEXT,
  submitted_at       TIMESTAMPTZ,  -- from the source form/sheet, if provided
  added_at           TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_passengers_trip_id ON passengers(trip_id);

-- Migration path for databases that already had the passengers table
-- before flight-ticket tracking was added — safe to re-run.
ALTER TABLE passengers ADD COLUMN IF NOT EXISTS ticket_purchaser ticket_purchaser;
ALTER TABLE passengers ADD COLUMN IF NOT EXISTS ticket_status ticket_status NOT NULL DEFAULT 'Pending';
ALTER TABLE passengers ADD COLUMN IF NOT EXISTS airline TEXT;
ALTER TABLE passengers ADD COLUMN IF NOT EXISTS booking_reference TEXT;
-- Replaces the old passport_note (a link/filename field) with real
-- passport data instead. The old column is left in place, unused —
-- nothing reads or writes it anymore, but dropping a column is
-- irreversible, so it stays as harmless dead weight rather than risking
-- any data loss for anyone who'd already filled it in.
ALTER TABLE passengers ADD COLUMN IF NOT EXISTS passport_number TEXT;
ALTER TABLE passengers ADD COLUMN IF NOT EXISTS passport_expiry DATE;
ALTER TABLE passengers ADD COLUMN IF NOT EXISTS pic_id UUID REFERENCES users(id) ON DELETE SET NULL;
ALTER TABLE passengers ADD COLUMN IF NOT EXISTS balance_paid NUMERIC(12,2) NOT NULL DEFAULT 0;

-- ---------------------------------------------------------------
-- App settings (trip-numbering format)
-- ---------------------------------------------------------------
CREATE TABLE IF NOT EXISTS app_settings (
  id         INT PRIMARY KEY DEFAULT 1 CHECK (id = 1),  -- enforces exactly one row
  data       JSONB NOT NULL DEFAULT '{"prefix":"EXC","includeYear":true,"padding":3}',
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
INSERT INTO app_settings (id, data)
  VALUES (1, '{"prefix":"EXC","includeYear":true,"padding":3}')
  ON CONFLICT (id) DO NOTHING;

-- ---------------------------------------------------------------
-- Activity log
-- Every create/edit/delete/status-change/role-change is recorded here —
-- who did it, what it was, and a short detail of what changed. actor_name
-- and actor_email are snapshotted at write time (not joined live) so the
-- log stays readable even after an account is later deleted.
-- ---------------------------------------------------------------
CREATE TABLE IF NOT EXISTS activity_log (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  actor_id     UUID REFERENCES users(id) ON DELETE SET NULL,
  actor_name   TEXT NOT NULL,
  actor_email  TEXT NOT NULL,
  action       TEXT NOT NULL,   -- e.g. 'trip.created', 'trip.status_changed', 'user.role_changed'
  entity_type  TEXT NOT NULL,   -- 'trip' | 'passenger' | 'user' | 'settings' | 'bulk_import'
  entity_id    TEXT,            -- nullable — settings/bulk_import aren't tied to one row
  entity_label TEXT,            -- human-readable snapshot, e.g. the trip name or passenger name
  details      JSONB NOT NULL DEFAULT '{}',
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_activity_log_created_at ON activity_log(created_at DESC);

-- Payment history per passenger (instalments): [{id, date, amount, note}].
-- balance_paid ("Payment") is kept equal to the sum of these entries by the
-- PUT /passengers/:id/payments route. Existing passengers keep their current
-- Payment figure; the app shows it as an "Earlier payment" line. Safe to re-run.
ALTER TABLE passengers ADD COLUMN IF NOT EXISTS payments JSONB NOT NULL DEFAULT '[]'::jsonb;

-- Operations On-hold / Rejected now carry a reason (who + when). Safe to re-run.
ALTER TABLE trips ADD COLUMN IF NOT EXISTS ops_reason TEXT;
ALTER TABLE trips ADD COLUMN IF NOT EXISTS ops_reason_by TEXT;
ALTER TABLE trips ADD COLUMN IF NOT EXISTS ops_reason_at TIMESTAMPTZ;

-- Predefined lists (Operations lists): routes per country, hotels per country (+ city) and airlines.
-- They are only suggestions — trips and checklists keep plain text. Safe to re-run.
ALTER TABLE trips ADD COLUMN IF NOT EXISTS route TEXT;
CREATE TABLE IF NOT EXISTS list_items (
  id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  kind       TEXT NOT NULL CHECK (kind IN ('route', 'hotel', 'airline')),
  country    TEXT NOT NULL DEFAULT '',
  name       TEXT NOT NULL,
  city       TEXT NOT NULL DEFAULT '',
  created_by UUID REFERENCES users(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS uq_list_items ON list_items (kind, lower(country), lower(name));

-- Standard trip names: private trips carry a Reference (guest / group name) that is added to the end of the name. Safe to re-run.
ALTER TABLE trips ADD COLUMN IF NOT EXISTS reference TEXT;
-- Routes can carry a short name that is used in the standard trip name (e.g. 'Bromo' for 'Surabaya – Bromo – Malang'). Safe to re-run.
ALTER TABLE list_items ADD COLUMN IF NOT EXISTS short_name TEXT NOT NULL DEFAULT '';

-- Package add-ons (extras / discounts), kept like the payment history.
-- addons_total = add-ons minus discounts; package total = amount + addons_total.
ALTER TABLE passengers ADD COLUMN IF NOT EXISTS addons JSONB NOT NULL DEFAULT '[]'::jsonb;
ALTER TABLE passengers ADD COLUMN IF NOT EXISTS addons_total NUMERIC(12,2) NOT NULL DEFAULT 0;

-- Round 4: usernames + initials + forced password change, and calendar holds. Safe to re-run.
ALTER TABLE users ADD COLUMN IF NOT EXISTS username TEXT;
ALTER TABLE users ADD COLUMN IF NOT EXISTS initials TEXT;
ALTER TABLE users ADD COLUMN IF NOT EXISTS must_change_password BOOLEAN NOT NULL DEFAULT false;
-- Fill username from the email (before the @), made unique; initials from the name.
WITH base AS (
  SELECT id, lower(regexp_replace(split_part(email::text, '@', 1), '[^a-zA-Z0-9._-]', '', 'g')) AS u, created_at FROM users WHERE username IS NULL
), ranked AS (
  SELECT id, CASE WHEN u = '' THEN 'user' ELSE u END AS u,
         ROW_NUMBER() OVER (PARTITION BY CASE WHEN u = '' THEN 'user' ELSE u END ORDER BY created_at) AS rn FROM base
)
UPDATE users SET username = CASE WHEN ranked.rn = 1 AND NOT EXISTS (SELECT 1 FROM users x WHERE lower(x.username) = ranked.u) THEN ranked.u ELSE ranked.u || ranked.rn END
FROM ranked WHERE users.id = ranked.id;
UPDATE users SET initials = upper(COALESCE(substring(name from '^\s*([A-Za-z])'), '') || COALESCE(substring(name from '^\s*\S+\s+([A-Za-z])'), ''))
WHERE initials IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS uq_users_username ON users (lower(username));

CREATE TABLE IF NOT EXISTS calendar_holds (
  id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  title      TEXT NOT NULL,
  start_date DATE NOT NULL,
  end_date   DATE NOT NULL,
  note       TEXT NOT NULL DEFAULT '',
  created_by UUID REFERENCES users(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ============================================================
-- Round 5 — Library (Trip References) + Quotations. Safe to re-run.
-- ============================================================
CREATE TABLE IF NOT EXISTS library_packs (
  id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  country    TEXT NOT NULL,
  place      TEXT NOT NULL DEFAULT '',
  title      TEXT NOT NULL,
  trip_type  TEXT NOT NULL DEFAULT '',
  price      NUMERIC(12,2),
  tags       TEXT NOT NULL DEFAULT '',
  messages   JSONB NOT NULL DEFAULT '[]'::jsonb,
  archived   BOOLEAN NOT NULL DEFAULT false,
  created_by UUID REFERENCES users(id) ON DELETE SET NULL,
  updated_by UUID REFERENCES users(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS library_files (
  id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  pack_id    UUID NOT NULL REFERENCES library_packs(id) ON DELETE CASCADE,
  name       TEXT NOT NULL,
  mime       TEXT NOT NULL,
  size       INTEGER NOT NULL DEFAULT 0,
  thumb      TEXT NOT NULL DEFAULT '',
  data       TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_library_files_pack ON library_files (pack_id);

CREATE TABLE IF NOT EXISTS quote_settings (
  id      INTEGER PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  data    JSONB NOT NULL DEFAULT '{}'::jsonb,
  next_no INTEGER NOT NULL DEFAULT 10001
);
INSERT INTO quote_settings (id) VALUES (1) ON CONFLICT (id) DO NOTHING;

CREATE TABLE IF NOT EXISTS quote_drafts (
  id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  number     TEXT NOT NULL,
  customer   TEXT NOT NULL DEFAULT '',
  package    TEXT NOT NULL DEFAULT '',
  total      NUMERIC(14,2) NOT NULL DEFAULT 0,
  data       JSONB NOT NULL DEFAULT '{}'::jsonb,
  created_by UUID REFERENCES users(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Round 8: last sign-in time (Manage users) and passenger family / friends groups.
ALTER TABLE users ADD COLUMN IF NOT EXISTS last_login_at TIMESTAMPTZ;
ALTER TABLE passengers ADD COLUMN IF NOT EXISTS group_name TEXT;
ALTER TABLE passengers ADD COLUMN IF NOT EXISTS group_type TEXT;
