-- 0011 — Wrap auth.uid() in a scalar sub-select in every RLS policy (initplan form).
--
-- WHY. A policy written `auth.uid() = user_id` re-evaluates auth.uid() once PER ROW
-- scanned; `(select auth.uid()) = user_id` is an InitPlan the planner evaluates ONCE per
-- query. Same result, strictly faster at scale. Supabase's linter flags the per-row form
-- as `0003_auth_rls_initplan`.
--
-- Two things this reconciles:
--
--   1. DRIFT. On prod, the three base-table policies (workouts / body_weight_log /
--      settings) were ALREADY converted to the sub-select form at some point — but that
--      change was made outside the tracked migration history, so `schema.sql` and every
--      migration still showed the bare `auth.uid()` form. For those three tables the
--      ALTERs below are a no-op on prod; their purpose is to put the live state into the
--      tracked history and make `schema.sql` canonical again.
--
--   2. THE LINTER WARNS. `consents` (0004) and `dormancy_notices` (0006) were added later
--      with the bare per-row form and never converted, so the advisor still flags them.
--      These two ALTERs are the real behavioural change.
--
-- `alter policy` only rewrites the USING / WITH CHECK expression. It adds NO new policy
-- (so `consents`/`dormancy_notices` stay append-only / read-only by construction — the
-- absence of UPDATE/DELETE policies is untouched) and changes who may do what not at all.
-- It is idempotent: re-running sets the identical expression.

alter policy "own workouts" on public.workouts
  using ((select auth.uid()) = user_id) with check ((select auth.uid()) = user_id);

alter policy "own body_weight_log" on public.body_weight_log
  using ((select auth.uid()) = user_id) with check ((select auth.uid()) = user_id);

alter policy "own settings" on public.settings
  using ((select auth.uid()) = user_id) with check ((select auth.uid()) = user_id);

alter policy "insert own consents" on public.consents
  with check ((select auth.uid()) = user_id);

alter policy "read own consents" on public.consents
  using ((select auth.uid()) = user_id);

alter policy "read own dormancy notices" on public.dormancy_notices
  using ((select auth.uid()) = user_id);

-- Verify afterwards — every qual/with_check should read `( SELECT auth.uid() ...)`, and
-- re-running get_advisors(performance) should drop `auth_rls_initplan`:
--   select tablename, policyname, qual, with_check from pg_policies
--   where schemaname = 'public' order by tablename, policyname;
