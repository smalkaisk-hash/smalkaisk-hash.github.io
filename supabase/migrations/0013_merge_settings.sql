-- 0013 — field-level merge write for the settings row (concurrency safety).  NOT YET APPLIED.
--
-- public.settings holds the whole prefs blob in one row per user. The app wrote it with a
-- whole-blob upsert (settings.prefs = the entire local blob), which is last-writer-wins
-- across devices: two phones editing DIFFERENT prefs fields within the 600ms debounce each
-- send their full blob, and whichever lands second silently discards the other's change —
-- and on the loser's next hydrate it even reverts in front of the user. There was no
-- optimistic concurrency and `updated_at` was written but never used as a guard.
--
-- The fix is a SECURITY DEFINER RPC that merges a PATCH into the stored blob server-side:
-- `prefs = prefs || p_patch`. The client sends only the keys it actually changed, so a
-- concurrent device's untouched keys survive (jsonb `||` is a top-level merge). Two devices
-- editing different keys BOTH win; two devices editing the SAME key still last-write-wins,
-- which is unavoidable without CRDTs and is acceptable for a single scalar/array field.
-- weekly_goal is a scalar and stays last-write-wins too, but only when the caller marks it
-- dirty (p_weekly_goal non-null); otherwise coalesce preserves the stored value, so a device
-- that changed only a pref does not clobber another device's goal.
--
-- The INSERT branch (brand-new account's first write) seeds the row from p_full — the full
-- current blob — so a freshly-created row is COMPLETE exactly as the old upsert left it.
-- Thereafter only patches are merged.
--
-- SECURITY DEFINER + `set search_path = ''` + hard-coded auth.uid() — the same shape as
-- delete_account()/purge_auth_audit_log()/consents_stamp(). The function only ever touches
-- the caller's own row (user_id = auth.uid()), so bypassing RLS is safe. Execute is granted
-- to `authenticated` only (never anon/public).
--
-- The app side is ALREADY in place and decoupled: src/gym-tracker-app.tsx feature-detects
-- this function — if the RPC is missing (PGRST202 / 42883) it latches and falls back to the
-- legacy whole-blob upsert, i.e. the exact pre-0013 behaviour. So this migration applies
-- STANDALONE, no coupled deploy, and the next write after it lands flips the app onto the
-- merge with no code change (same idea as bwHasWorkoutId / the consents feature-detect).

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
