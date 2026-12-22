-- FitPulse — Supabase schema (Path A: real auth + Row Level Security).
--
-- This is the CANONICAL current schema. The change history lives in
-- supabase/migrations/ (the tracked chain); this file is the flattened result and
-- is what a fresh read should consult. Safe to re-run: guards are IF NOT EXISTS /
-- drop-before-create.
--
-- Design notes:
--   • `date` columns are TEXT, not timestamptz, on purpose. The app treats a
--     workout's date as an opaque ISO string. TEXT round-trips the exact string
--     the client generated; timestamptz would re-normalise it. A finish-time
--     weigh-in still shares its workout's date string, but the authoritative link
--     is now body_weight_log.workout_id (migration 0001), not that equality — so
--     moving `date` to timestamptz later no longer risks the correlation.
--   • `exercises` is JSONB — a workout is one document (nested sets[] with a
--     nullable weight = bodyweight). The app never queries inside it server-side.
--     Each logged exercise carries a stable `exerciseId` (a slug) inside the JSONB;
--     that, not the display name, is the app-side identity (see PRODUCT-ROADMAP.md
--     Phase 1). The DB shape is unchanged — the id rides inside the document.
--   • user_id defaults to auth.uid() so inserts don't need to send it; RLS still
--     enforces it via WITH CHECK.

-- ── workouts ─────────────────────────────────────────────────────────────────
create table if not exists public.workouts (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null default auth.uid() references auth.users on delete cascade,
  type        text not null,
  body_weight real,                       -- null = weigh-in skipped
  exercises   jsonb not null default '[]'::jsonb,
  date        text not null,              -- ISO string from the client
  notes       text default '',
  duration    integer,                    -- seconds; null when the session timer was off
  created_at  timestamptz not null default now()
);
create index if not exists workouts_user_date_idx on public.workouts (user_id, date);

-- ── body_weight_log ──────────────────────────────────────────────────────────
create table if not exists public.body_weight_log (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null default auth.uid() references auth.users on delete cascade,
  date       text not null,               -- ISO string; a finish-time weigh-in shares its workout's date
  weight     real not null,
  workout_id uuid                          -- null = standalone quick-log (migration 0001)
);

-- ORDER MATTERS HERE, and it is the reason this block sits below body_weight_log rather
-- than beside the workouts table it constrains. Postgres refuses to drop a unique
-- constraint that a foreign key still references, so dropping workouts_id_user_id_key
-- while body_weight_log_workout_id_fkey pointed at it errored out — on a re-run against
-- a database where 0003 was already applied, i.e. exactly the "safe to re-run" case this
-- file promises. The FK has to go first, and it can only be dropped once the table
-- holding it exists.
alter table public.body_weight_log drop constraint if exists body_weight_log_workout_id_fkey;

-- Target for body_weight_log's composite FK (migration 0003). `id` is already the
-- primary key, so this adds no new uniqueness — only an index a two-column FK can
-- reference, which is what lets the weigh-in link be ownership-checked by Postgres.
alter table public.workouts drop constraint if exists workouts_id_user_id_key;
alter table public.workouts add  constraint workouts_id_user_id_key unique (id, user_id);

-- The workout link is OWNERSHIP-CHECKED, not just existence-checked (migration 0003).
-- A single-column FK to workouts(id) proves the workout exists but not that it belongs
-- to the same user — RLS on this table only constrains user_id, and the client never
-- sends user_id at all (it relies on the default above), so nothing but client good
-- behaviour kept the two columns in agreement. That matters for deletion: a row
-- pointing at ANOTHER user's workout would be destroyed when that user deleted their
-- account, letting one person's erasure reach into someone else's data. The composite
-- FK below makes same-owner a database invariant. MATCH SIMPLE (the default) means a
-- NULL workout_id is exempt, so a standalone quick-log still links to nothing.
alter table public.body_weight_log drop constraint if exists body_weight_log_workout_id_fkey;
alter table public.body_weight_log
  add  constraint body_weight_log_workout_id_fkey
  foreign key (workout_id, user_id) references public.workouts (id, user_id)
  on delete cascade;
create index if not exists bw_user_date_idx on public.body_weight_log (user_id, date);
create index if not exists bw_workout_idx   on public.body_weight_log (workout_id);

-- ── settings (one row per user) ──────────────────────────────────────────────
create table if not exists public.settings (
  user_id     uuid primary key default auth.uid() references auth.users on delete cascade,
  weekly_goal integer,
  prefs       jsonb,
  updated_at  timestamptz not null default now()
);

-- ── Row Level Security: each user sees and writes only their own rows ─────────
alter table public.workouts        enable row level security;
alter table public.body_weight_log enable row level security;
alter table public.settings        enable row level security;

-- auth.uid() is wrapped in a scalar sub-select so the planner evaluates it ONCE per
-- query (an initplan) instead of re-running the function for every row — see Supabase
-- linter 0003_auth_rls_initplan. The sub-select returns the same value, so the policy
-- is semantically identical; it is purely a performance form.
drop policy if exists "own workouts" on public.workouts;
create policy "own workouts" on public.workouts
  for all using ((select auth.uid()) = user_id) with check ((select auth.uid()) = user_id);

drop policy if exists "own body_weight_log" on public.body_weight_log;
create policy "own body_weight_log" on public.body_weight_log
  for all using ((select auth.uid()) = user_id) with check ((select auth.uid()) = user_id);

drop policy if exists "own settings" on public.settings;
create policy "own settings" on public.settings
  for all using ((select auth.uid()) = user_id) with check ((select auth.uid()) = user_id);

-- ── Shape & size constraints (migration 0009) ─────────────────────────────────
-- RLS scopes a row to its owner but does NOT constrain its SHAPE. A signed-in user can
-- POST straight to PostgREST (the app's own validation is client-side only) and store a
-- malformed row under their own id — e.g. `exercises: "x"` (valid JSONB; `not null` only
-- blocks SQL NULL, not a scalar), which then syncs to every device and crashes History's
-- `exercise.sets.map(...)`. These enforce the shapes the renderers assume and bound the
-- otherwise ~1 GB TEXT/JSONB columns against storage abuse. The app also guards workouts
-- on read (sanitizeWorkoutShape); this is the same invariant at the source. Guarded on
-- pg_constraint so this is safe to re-run. (In a FRESH environment the tables are empty,
-- so these are added fully valid; migration 0009 adds the same set NOT VALID on a live
-- table so existing rows are grandfathered — see supabase/migrations/0009.)
--
-- Element COUNT is capped as well as byte size: a huge array of tiny repeated sets
-- compresses far under the 256 KiB byte cap, yet ~125k+ elements spread into
-- Math.max(...sets.map(...)) RangeErrors the app past its ErrorBoundary. This helper backs
-- the sets-per-exercise cap (IMMUTABLE, reads only its argument, CASE-guarded so a
-- non-array can never make jsonb_array_elements error inside the CHECK).
create or replace function public.fitpulse_max_sets_per_exercise(ex jsonb)
returns integer language sql immutable parallel safe
set search_path = ''
as $$
  select coalesce(max(pg_catalog.jsonb_array_length(e -> 'sets')), 0)
  from pg_catalog.jsonb_array_elements(
         case when pg_catalog.jsonb_typeof(ex) = 'array' then ex else '[]'::jsonb end
       ) as e
  where pg_catalog.jsonb_typeof(e -> 'sets') = 'array'
$$;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'workouts_exercises_is_array') then
    alter table public.workouts add constraint workouts_exercises_is_array
      check (jsonb_typeof(exercises) = 'array');
  end if;
  if not exists (select 1 from pg_constraint where conname = 'workouts_exercises_size') then
    alter table public.workouts add constraint workouts_exercises_size
      check (pg_column_size(exercises) <= 262144);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'workouts_type_len') then
    alter table public.workouts add constraint workouts_type_len
      check (char_length(type) <= 64);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'workouts_date_len') then
    alter table public.workouts add constraint workouts_date_len
      check (char_length(date) <= 64);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'workouts_notes_len') then
    alter table public.workouts add constraint workouts_notes_len
      check (notes is null or char_length(notes) <= 20000);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'workouts_body_weight_range') then
    alter table public.workouts add constraint workouts_body_weight_range
      check (body_weight is null or (body_weight > 0 and body_weight <= 100000));
  end if;
  -- Element-count caps (above the app's read-clamp of 200/1000 so a legit write never
  -- trips) — the count defence the byte cap cannot give (a repetitive array compresses small).
  if not exists (select 1 from pg_constraint where conname = 'workouts_exercises_count') then
    alter table public.workouts add constraint workouts_exercises_count
      check (jsonb_typeof(exercises) <> 'array' or jsonb_array_length(exercises) <= 1000);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'workouts_sets_per_exercise') then
    alter table public.workouts add constraint workouts_sets_per_exercise
      check (public.fitpulse_max_sets_per_exercise(exercises) <= 5000);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'bw_weight_range') then
    alter table public.body_weight_log add constraint bw_weight_range
      check (weight > 0 and weight <= 100000);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'bw_date_len') then
    alter table public.body_weight_log add constraint bw_date_len
      check (char_length(date) <= 64);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'settings_prefs_is_object') then
    alter table public.settings add constraint settings_prefs_is_object
      check (prefs is null or jsonb_typeof(prefs) = 'object');
  end if;
  if not exists (select 1 from pg_constraint where conname = 'settings_prefs_size') then
    alter table public.settings add constraint settings_prefs_size
      check (prefs is null or pg_column_size(prefs) <= 131072);
  end if;
end $$;

-- ── Field-level settings merge (migration 0013) ──────────────────────────────
-- The settings row holds the whole prefs blob. A whole-blob upsert from two devices is
-- last-writer-wins on the ENTIRE blob: two phones editing different prefs keys within the
-- app's 600ms debounce each send their full blob and the second silently drops the other's
-- change. This RPC merges a PATCH into the stored blob server-side (prefs = prefs || patch),
-- so the client can send only the keys it changed and a concurrent device's untouched keys
-- survive. Same-field edits still last-write-wins (unavoidable without CRDTs). The INSERT
-- branch seeds a brand-new row from p_full (the full blob) so a freshly-created row is
-- complete; thereafter only patches merge. weekly_goal is written only when the caller marks
-- it dirty (p_weekly_goal non-null) — else coalesce preserves the stored value.
-- SECURITY DEFINER + search_path='' + hard-coded auth.uid(), the shape delete_account() and
-- the other functions keep: it only ever touches the caller's own row. The app
-- feature-detects it (falls back to the legacy upsert when absent), so it is additive.
create or replace function public.merge_settings(
  p_patch       jsonb,
  p_full        jsonb,
  p_weekly_goal integer
)
returns public.settings
language plpgsql
security definer
set search_path = ''
as $$
declare
  result public.settings;
begin
  insert into public.settings as s (user_id, prefs, weekly_goal, updated_at)
  values (auth.uid(), coalesce(p_full, '{}'::jsonb), p_weekly_goal, now())
  on conflict (user_id) do update
    set prefs       = coalesce(s.prefs, '{}'::jsonb) || coalesce(p_patch, '{}'::jsonb),
        weekly_goal = coalesce(p_weekly_goal, s.weekly_goal),
        updated_at  = now()
  returning s.* into result;
  return result;
end;
$$;

revoke all     on function public.merge_settings(jsonb, jsonb, integer) from anon, public;
grant  execute on function public.merge_settings(jsonb, jsonb, integer) to authenticated;

-- ── consents (append-only evidence of consent) ───────────────────────────────
-- GDPR Art. 7(1) puts the burden of DEMONSTRATING consent on the controller. The
-- copy in auth.users.raw_user_meta_data is written first (it survives an abandoned
-- onboarding) but is user-writable, so it is a record rather than evidence. This
-- table is the evidence half, and it is append-only BY CONSTRUCTION: RLS is on with
-- an INSERT and a SELECT policy and deliberately no UPDATE and no DELETE policy —
-- under RLS an operation with no policy is denied — plus the matching revokes.
-- Do not add an update or delete policy. (Migration 0004.)
create table if not exists public.consents (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null default auth.uid() references auth.users on delete cascade,
  kind        text not null check (kind in ('health_data', 'terms', 'age')),
  version     text not null default '',   -- POLICY_VERSION / TERMS_VERSION at the time; '' for age
  granted_at  timestamptz not null,       -- when the user ticked the box (client clock)
  recorded_at timestamptz not null default now(),  -- when the server stored it
  document    text not null default '',   -- URL of the exact text shown, e.g. /privacy.html
  created_at  timestamptz not null default now()
);
create index if not exists consents_user_idx on public.consents (user_id, kind, recorded_at desc);

alter table public.consents enable row level security;

drop policy if exists "insert own consents" on public.consents;
create policy "insert own consents" on public.consents
  for insert to authenticated with check ((select auth.uid()) = user_id);

drop policy if exists "read own consents" on public.consents;
create policy "read own consents" on public.consents
  for select to authenticated using ((select auth.uid()) = user_id);

revoke update, delete, truncate on public.consents from authenticated, anon;

-- The timestamps are the server's, not the client's (migration 0007). A column DEFAULT
-- applies only when the client omits the column, and PostgREST lets any session send
-- `recorded_at` with any value — so the column that was meant to rebut a fabricated
-- consent was itself forgeable. Append-only stops a row being rewritten; this stops a
-- false one being written. granted_at stays the user's own clock (it is when THEY ticked
-- the box) but is bounded to a plausible window.
create or replace function public.consents_stamp()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  floored timestamptz;
begin
  new.recorded_at := now();
  new.created_at  := now();
  if new.granted_at is null then
    new.granted_at := now();
  end if;
  if new.granted_at > now() + interval '1 hour' then
    raise exception 'consents.granted_at is in the future (%)', new.granted_at;
  end if;
  select greatest(new.granted_at, u.created_at) into floored
  from auth.users u where u.id = new.user_id;
  if floored is not null then
    new.granted_at := floored;
  end if;
  return new;
end;
$$;

drop trigger if exists consents_stamp_trg on public.consents;
create trigger consents_stamp_trg
  before insert on public.consents
  for each row execute function public.consents_stamp();

revoke all on function public.consents_stamp() from anon, authenticated, public;

-- ── dormancy_notices (evidence the § 7 warning was sent) ─────────────────────
-- legal/PRIVACY.md § 7 and legal/TERMS.md § 12.9 promise a warning at 24 months of
-- inactivity before deletion at 36. Rendering that message into notices/ is not evidence
-- anyone received it, and this is the only promise in the document set whose breach
-- DESTROYS the user's data — so scripts/dormant.mjs refuses to delete an account with no
-- qualifying row here. With nothing recorded the dormancy rule is inert and deletes
-- nobody, which is the safe direction to fail in. (Migration 0006.)
--
-- ON DELETE CASCADE is deliberate: a row outliving the account would be a sixth thing
-- surviving a deletion, and legal/TERMS.md § 12.7 lists exactly five and closes "and
-- nothing else". The row's job is to gate a deletion; once that has happened it is done.
create table if not exists public.dormancy_notices (
  id           uuid primary key default gen_random_uuid(),
  user_id      uuid not null references auth.users on delete cascade,
  sent_at      timestamptz not null default now(),  -- when the warning actually went out
  channel      text not null check (channel in ('email', 'in_app', 'other')),
  deletion_due timestamptz not null,                -- the date the warning told them
  note         text not null default '',            -- free text, e.g. the message id
  created_at   timestamptz not null default now()
);

create index if not exists dormancy_notices_user_idx
  on public.dormancy_notices (user_id, sent_at desc);

alter table public.dormancy_notices enable row level security;

-- Read-only from a session, and only your own. A user who could DELETE one could make
-- themselves undeletable; a controller who could quietly INSERT one from the browser
-- could manufacture the evidence that a deletion was warned. Only the service_role key,
-- which bypasses RLS, records a notice.
drop policy if exists "read own dormancy notices" on public.dormancy_notices;
create policy "read own dormancy notices" on public.dormancy_notices
  for select to authenticated using ((select auth.uid()) = user_id);

revoke insert, update, delete, truncate on public.dormancy_notices from authenticated, anon;

-- ── Self-service account deletion ─────────────────────────────────────────────
-- The browser client holds only the anon key, which can't touch auth.users. This
-- SECURITY DEFINER function runs as its owner and deletes the *calling* user
-- (auth.uid() — never an arbitrary id), and the on-delete-cascade FKs above then
-- wipe that user's workouts, weigh-ins and settings. Executable only by a signed-
-- in (authenticated) user, on their own account.
--
-- This is a HARD delete, deliberately. The Supabase dashboard's "Remove user" can do a
-- SOFT delete instead (setting auth.users.deleted_at and leaving the row), which fires
-- none of the cascades below — so the account would look gone while every workout,
-- weigh-in and settings row survived. Deleting the row is what makes the erasure real.
-- The FKs also close the stale-JWT window: an access token issued before deletion stays
-- cryptographically valid until it expires, but an INSERT carrying it now violates
-- workouts_user_id_fkey, so it cannot resurrect data under the deleted user's id.
create or replace function public.delete_account()
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  delete from auth.users where id = auth.uid();
end;
$$;

revoke all     on function public.delete_account() from anon, public;
grant  execute on function public.delete_account() to authenticated;

-- ── Retention for the auth provider's sign-in security log ───────────────────
-- `auth.audit_log_entries` records every sign-in, sign-up and password reset with the
-- time, the IP address and the email used. It has NO foreign key to auth.users, so
-- `delete from auth.users` does not touch it — it survives account deletion, which is
-- why legal/TERMS.md § 12.7 has to name it — and GoTrue never expires it, so left alone
-- it grows for ever on a table holding IP + email. legal/PRIVACY.md § 7 states 90 days;
-- this function is what makes that sentence true. (Migration 0005.)
--
-- SECURITY DEFINER because `auth` is not exposed through PostgREST. Execute is granted
-- to service_role ONLY — run from scripts/purge-auth-log.mjs, never from the browser. A
-- user must never be able to erase the log that would evidence an attack on their own
-- account. `dry_run => true` counts without deleting and is what the script always calls
-- first; the DEFAULT is false, so a bare `purge_auth_audit_log(90)` deletes. That is
-- deliberate — a retention function that no-ops when the flag is omitted would leave
-- § 7's 90-day claim true on paper and false in the table — so every caller passes it
-- explicitly.
create or replace function public.purge_auth_audit_log(
  retain_days int     default 90,
  dry_run     boolean default false
)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  cutoff    timestamptz;
  affected  bigint;
begin
  if retain_days is null or retain_days < 1 then
    raise exception 'retain_days must be >= 1 (got %)', retain_days;
  end if;

  cutoff := now() - (retain_days * interval '1 day');

  if dry_run then
    select count(*) into affected
    from auth.audit_log_entries
    where created_at < cutoff;
    return affected;
  end if;

  delete from auth.audit_log_entries
  where created_at < cutoff;

  get diagnostics affected = row_count;
  return affected;
end;
$$;

revoke all     on function public.purge_auth_audit_log(int, boolean) from anon, authenticated, public;
grant  execute on function public.purge_auth_audit_log(int, boolean) to service_role;

-- ── Schedule the sign-in-log purge (migration 0008) ─────────────────────────
-- purge_auth_audit_log() above only CAN delete; legal/PRIVACY.md § 7's 90-day
-- sentence is true only while something runs it on a schedule. pg_cron moves that
-- recurrence inside the database, where cron.job_run_details records every run.
-- WITH SCHEMA pg_catalog: pg_cron is non-relocatable and names no schema, so a bare
-- CREATE EXTENSION here would bind it to `public` (the SQL editor's search_path) with
-- no way to move it afterwards. 90 must match § 7 and RETAIN_DAYS in
-- scripts/purge-auth-log.mjs. See supabase/migrations/0008 for the full rationale.
create extension if not exists pg_cron with schema pg_catalog;

do $$
begin
  grant usage on schema cron to postgres;
  grant all privileges on all tables in schema cron to postgres;
exception when insufficient_privilege or undefined_object then
  raise notice 'could not grant on schema cron (%) — continuing to cron.schedule', sqlerrm;
end $$;

select cron.unschedule('purge-auth-audit-log')
where exists (select 1 from cron.job where jobname = 'purge-auth-audit-log');

select cron.schedule(
  'purge-auth-audit-log',
  '17 3 * * *',
  $$select public.purge_auth_audit_log(90, false)$$
);
