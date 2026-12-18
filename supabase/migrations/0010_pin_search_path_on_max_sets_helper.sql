-- 0010 — Pin search_path on the fitpulse_max_sets_per_exercise helper.
--
-- WHY. `0009` added `public.fitpulse_max_sets_per_exercise(jsonb)` without a fixed
-- search_path, so it inherits the caller's. Supabase's database linter flags this
-- (`0011_function_search_path_mutable`), and it is the one function in the schema that
-- does NOT follow the convention the other three already keep: `delete_account`,
-- `purge_auth_audit_log` and `consents_stamp` all declare `set search_path = ''`.
--
-- The function only calls built-ins that live in `pg_catalog` (which is always resolved
-- first and cannot be shadowed), so it was never actually exploitable — but a mutable
-- search_path on a function reachable from a CHECK constraint is exactly the hygiene the
-- linter exists to close, and a lone exception is the kind of thing a later edit copies.
-- Setting an empty search_path removes the warning and matches the house style; the
-- `pg_catalog.`-qualified calls make the body correct under the empty path explicitly.
--
-- `create or replace` keeps the same function signature, so the existing CHECK constraint
-- `workouts_sets_per_exercise` that calls it is undisturbed. Additive, re-runnable, and
-- needs no app deploy.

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

-- Verify afterwards — should return one row with proconfig = {search_path=""}:
--   select proname, proconfig from pg_proc
--   where proname = 'fitpulse_max_sets_per_exercise';
