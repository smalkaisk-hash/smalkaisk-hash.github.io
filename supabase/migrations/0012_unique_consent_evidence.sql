-- 0012 — one evidence row per consent grant (concurrency / retry safety).  NOT YET APPLIED.
--
-- public.consents is the Art. 7(1) evidence table (0004), append-only by construction.
-- The app files rows from a hydrate-time mirror that dedups in CODE: it compares each
-- metadata grant's granted_at against the newest row already stored for that kind and
-- inserts only the strictly-newer ones. That keeps a SINGLE client idempotent, but it is
-- NOT atomic across clients: two tabs — or the same tab's two mirror triggers (the
-- reHydrate nonce and the consent-version deps) — can both read "no row yet" and both
-- insert, because nothing in the database stops them. Prod already holds 2 such duplicate
-- groups (identical user_id + kind + granted_at, differing only in recorded_at), so this
-- is an OBSERVED gap, not a hypothetical one.
--
-- The fix is a uniqueness invariant the database enforces: one evidence row per
-- (user_id, kind, granted_at). This is compatible with the audit-trail design — a GENUINE
-- re-consent event carries a NEW granted_at (a fresh tick), so it still files a new row;
-- only an accidental duplicate of the SAME logical grant (same instant) is blocked.
--
-- The app side is ALREADY in place and decoupled: the consents mirror in
-- src/gym-tracker-app.tsx treats a 23505 (unique_violation) on insert as a benign no-op
-- (the ON CONFLICT DO NOTHING half of this fix). That handler is a no-op until this index
-- exists, so this migration can be applied standalone — no coupled app deploy, no error
-- logged when the race collapses to one row.
--
-- Run in the Supabase SQL editor as the migration owner (postgres / service_role): the
-- table has no client DELETE policy and the owner is not subject to its RLS, so Step 1's
-- cleanup runs. Do NOT add a DELETE policy — append-only by construction must stay.

begin;

-- Step 1 — collapse the duplicate COPIES already present, keeping the earliest-recorded
-- copy of each logical grant. This removes duplicate copies, never a grant: exactly one
-- row per (user_id, kind, granted_at) survives, with the smallest (recorded_at, id), so no
-- consent event is erased and the earliest evidence timestamp is the one retained.
delete from public.consents c
using public.consents keep
where c.user_id    = keep.user_id
  and c.kind       = keep.kind
  and c.granted_at = keep.granted_at
  and (keep.recorded_at, keep.id) < (c.recorded_at, c.id);

-- Step 2 — enforce it from here on. A unique index (not just a constraint) so PostgREST's
-- on_conflict=(user_id,kind,granted_at) upsert target resolves for the paired app change.
create unique index if not exists consents_one_row_per_grant
  on public.consents (user_id, kind, granted_at);

commit;
