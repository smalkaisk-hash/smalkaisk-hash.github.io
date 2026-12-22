// RLS cross-tenant integration test — the authorization model, actually exercised.
//
// Run:  npm run test:rls
//
// The anon key ships in the browser and is safe ONLY because every table is
// RLS-scoped to auth.uid() (CLAUDE.md, README). Migrations are applied BY HAND in the
// Supabase SQL editor, the dev MCP is read-only, and nothing in the five Node suites
// touches a database — so a hand-applied migration that forgets a policy would leak
// every user's health data and NO existing check would notice. This is that check.
//
// It creates two throwaway users, signs each in with the ANON key (the same key and
// path the app uses), and proves that user B cannot read, update or delete user A's
// rows; that an unauthenticated client sees nothing; that `consents` is append-only
// (no UPDATE/DELETE); and that delete_account() erases exactly the caller's data and
// cascades the paired weigh-in. It cleans up both users in a finally block.
//
// ── Requirements ─────────────────────────────────────────────────────────────
//   SUPABASE_URL                your project URL (no /rest/v1 suffix)
//   SUPABASE_SERVICE_ROLE_KEY   service_role key — creates/deletes the test users
//   SUPABASE_ANON_KEY           the anon/publishable key the app ships with
//
// Point it at a DISPOSABLE target — `supabase start` locally, or a scratch project —
// NOT production: it creates and deletes auth users. As a guard it refuses any non-local
// URL unless RLS_TEST_ALLOW_REMOTE=1 is set, so you have to opt in to a remote scratch
// project on purpose. Against `supabase start` the three vars come from `supabase status`.

import { createClient } from '@supabase/supabase-js';

const URL  = process.env.SUPABASE_URL;
const SVC  = process.env.SUPABASE_SERVICE_ROLE_KEY;
const ANON = process.env.SUPABASE_ANON_KEY;

if (!URL || !SVC || !ANON) {
  console.error('RLS test needs SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY and SUPABASE_ANON_KEY.');
  console.error('Against a local stack: `supabase start` then read them from `supabase status`.');
  process.exit(1);
}
const isLocal = /^https?:\/\/(localhost|127\.0\.0\.1|\[::1\])(:|\/|$)/.test(URL);
if (!isLocal && process.env.RLS_TEST_ALLOW_REMOTE !== '1') {
  console.error(`Refusing to run against a non-local URL (${URL}) — it creates and deletes users.`);
  console.error('Set RLS_TEST_ALLOW_REMOTE=1 only if this is a disposable scratch project, never prod.');
  process.exit(1);
}

const noPersist = { auth: { autoRefreshToken: false, persistSession: false } };
const admin = createClient(URL, SVC, noPersist);

let pass = 0, fail = 0;
const assert = (name, cond) => { cond ? (pass++, console.log('  ok  ', name)) : (fail++, console.log('  FAIL', name)); };

const stamp = Date.now();
const emailA = `rls-a-${stamp}@example.com`;
const emailB = `rls-b-${stamp}@example.com`;
const PW = 'correct horse battery staple 42';

// Sign a user in through the ANON key — exactly what the app does.
const signInAs = async (email) => {
  const c = createClient(URL, ANON, noPersist);
  const { error } = await c.auth.signInWithPassword({ email, password: PW });
  if (error) throw new Error(`sign-in ${email}: ${error.message}`);
  return c;
};

let userA, userB;
try {
  ({ data: { user: userA } } = await admin.auth.admin.createUser({ email: emailA, password: PW, email_confirm: true }));
  ({ data: { user: userB } } = await admin.auth.admin.createUser({ email: emailB, password: PW, email_confirm: true }));
  assert('both test users were created', userA?.id && userB?.id);

  const A = await signInAs(emailA);
  const B = await signInAs(emailB);

  // ── A writes a workout + a linked weigh-in (user_id defaults to auth.uid()) ──
  const date = `2026-01-01T00:00:00.000Z`;
  const { data: wIns, error: wErr } = await A.from('workouts')
    .insert({ type: 'push', date, exercises: [], notes: '' }).select();
  assert('A can insert its own workout', !wErr && wIns?.length === 1);
  const aWorkoutId = wIns?.[0]?.id;
  const { error: bwErr } = await A.from('body_weight_log')
    .insert({ date, weight: 80, workout_id: aWorkoutId }).select();
  assert('A can insert its own linked weigh-in', !bwErr);

  // ── A sees its own rows ──────────────────────────────────────────────────────
  const { data: aSees } = await A.from('workouts').select('*');
  assert('A sees its own workout', aSees?.length === 1);

  // ── B must NOT see, update or delete A's rows ────────────────────────────────
  const { data: bSees } = await B.from('workouts').select('*');
  assert('B sees NONE of A\'s workouts (RLS select)', Array.isArray(bSees) && bSees.length === 0);

  const { data: bById } = await B.from('workouts').select('*').eq('id', aWorkoutId);
  assert('B cannot fetch A\'s workout even by id', Array.isArray(bById) && bById.length === 0);

  await B.from('workouts').update({ type: 'legs', notes: 'hijacked' }).eq('id', aWorkoutId);
  const { data: afterUpd } = await A.from('workouts').select('type, notes').eq('id', aWorkoutId);
  assert('B\'s UPDATE of A\'s workout changed nothing', afterUpd?.[0]?.type === 'push' && afterUpd?.[0]?.notes === '');

  await B.from('workouts').delete().eq('id', aWorkoutId);
  const { data: afterDel } = await A.from('workouts').select('id').eq('id', aWorkoutId);
  assert('B\'s DELETE of A\'s workout removed nothing', afterDel?.length === 1);

  // ── An unauthenticated client sees nothing ───────────────────────────────────
  const anon = createClient(URL, ANON, noPersist);
  const { data: anonSees } = await anon.from('workouts').select('*');
  assert('an unauthenticated client sees no workouts', !anonSees || anonSees.length === 0);

  // ── consents is append-only: INSERT + SELECT, deliberately no UPDATE/DELETE ──
  const { data: cIns, error: cErr } = await A.from('consents')
    .insert({ kind: 'terms', version: '1.0', granted_at: date, document: '/terms.html' }).select();
  assert('A can insert a consent row', !cErr && cIns?.length === 1);
  const consentId = cIns?.[0]?.id;

  await A.from('consents').update({ version: '9.9' }).eq('id', consentId);
  const { data: cAfterUpd } = await A.from('consents').select('version').eq('id', consentId);
  assert('consents UPDATE is denied (append-only) — version unchanged', cAfterUpd?.[0]?.version === '1.0');

  await A.from('consents').delete().eq('id', consentId);
  const { data: cAfterDel } = await A.from('consents').select('id').eq('id', consentId);
  assert('consents DELETE is denied (append-only) — row still present', cAfterDel?.length === 1);

  // ── consents uniqueness (migration 0012): one evidence row per logical grant ──
  // A second row for the SAME (user_id, kind, granted_at) is a unique violation (23505),
  // which the app's mirror treats as a benign collapse-to-one. A genuine re-consent event
  // carries a NEW granted_at, so it is NOT blocked — only an accidental duplicate of the
  // same instant is. (Requires 0012; a success here instead of 23505 means it is unapplied
  // on this target — apply supabase/migrations/0012_unique_consent_evidence.sql.)
  const { error: dupErr } = await A.from('consents')
    .insert({ kind: 'terms', version: '2.0', granted_at: date, document: '/terms.html' }).select();
  assert('a duplicate consent grant is rejected by the unique index (0012)', dupErr?.code === '23505');
  const { data: termsRows } = await A.from('consents').select('id').eq('kind', 'terms');
  assert('…and exactly one evidence row survives for that grant', (termsRows ?? []).length === 1);
  // A re-consent at a DIFFERENT instant is a new, legitimate grant and must be accepted.
  const laterDate = `2026-02-01T00:00:00.000Z`;
  const { error: reErr } = await A.from('consents')
    .insert({ kind: 'terms', version: '2.0', granted_at: laterDate, document: '/terms.html' }).select();
  assert('a genuine re-consent (new granted_at) is still accepted', !reErr);

  // ── settings field-level merge (migration 0013): two devices, different fields ──
  // The settings row holds the whole prefs blob; a whole-blob upsert from two devices
  // last-writer-wins and silently drops the other's change. merge_settings does
  // `prefs = prefs || patch`, so concurrent edits to DIFFERENT keys both survive (same-key
  // stays last-write-wins). Two sessions for the SAME user stand in for two devices.
  // (Requires 0013; a PGRST202 "could not find function" here means it is unapplied on this
  // target — apply supabase/migrations/0013_merge_settings.sql.)
  const A2 = await signInAs(emailA);
  const full = { accent: 'blue', units: 'kg', hidden: [] };
  const { error: s0 } = await A.rpc('merge_settings', { p_patch: full, p_full: full, p_weekly_goal: 3 });
  assert('A can seed its settings via merge_settings', !s0);
  // Device 1 changes accent; device 2 changes units. Neither sends the other's field.
  const { error: s1 } = await A.rpc('merge_settings',  { p_patch: { accent: 'red' }, p_full: { ...full, accent: 'red' }, p_weekly_goal: null });
  const { error: s2 } = await A2.rpc('merge_settings', { p_patch: { units: 'lb' },   p_full: { ...full, units: 'lb' },   p_weekly_goal: null });
  assert('both concurrent merge writes succeed', !s1 && !s2);
  const { data: merged } = await A.from('settings').select('prefs, weekly_goal').eq('user_id', userA.id).single();
  assert("device 1's accent change survived the concurrent write", merged?.prefs?.accent === 'red');
  assert("device 2's units change survived the concurrent write", merged?.prefs?.units === 'lb');
  assert('an untouched field is preserved by the merge', Array.isArray(merged?.prefs?.hidden) && merged.prefs.hidden.length === 0);
  assert('weekly_goal is preserved when a write passes null for it', merged?.weekly_goal === 3);
  // A dirty goal (non-null) is written; the prefs blob is left untouched by an empty patch.
  await A.rpc('merge_settings', { p_patch: {}, p_full: merged?.prefs ?? {}, p_weekly_goal: 5 });
  const { data: goalRow } = await A.from('settings').select('weekly_goal').eq('user_id', userA.id).single();
  assert('a non-null weekly_goal updates it', goalRow?.weekly_goal === 5);

  // Seed a dormancy-warning row (only service_role may write one) so the cascade below
  // has something to erase — TERMS § 12.7 lists exactly five survivors of a deletion and
  // closes "and nothing else", so this row must NOT outlive the account (0006 cascades).
  const { error: dnErr } = await admin.from('dormancy_notices')
    .insert({ user_id: userA.id, channel: 'email', deletion_due: laterDate, note: 'rls-test' });
  assert('service_role can record a dormancy notice', !dnErr);

  // ── delete_account() erases exactly the caller and cascades every owned table ─
  const { error: delErr } = await A.rpc('delete_account');
  assert('A can call delete_account()', !delErr);
  // A fresh service-role read confirms A's rows are gone and every FK cascaded.
  const { data: leftW } = await admin.from('workouts').select('id').eq('user_id', userA.id);
  const { data: leftBW } = await admin.from('body_weight_log').select('id').eq('user_id', userA.id);
  const { data: leftC } = await admin.from('consents').select('id').eq('user_id', userA.id);
  const { data: leftDN } = await admin.from('dormancy_notices').select('id').eq('user_id', userA.id);
  const { data: leftS } = await admin.from('settings').select('user_id').eq('user_id', userA.id);
  assert('delete_account removed A\'s workouts', (leftW ?? []).length === 0);
  assert('delete_account cascaded A\'s weigh-in', (leftBW ?? []).length === 0);
  assert('delete_account cascaded A\'s consent evidence (0004/0012)', (leftC ?? []).length === 0);
  assert('delete_account cascaded A\'s dormancy notice (0006, "and nothing else")', (leftDN ?? []).length === 0);
  assert('delete_account cascaded A\'s settings row', (leftS ?? []).length === 0);
  userA = null;   // already deleted by the RPC — don't try again in finally
} finally {
  // Best-effort cleanup — a failed assertion must still not leave test users behind.
  for (const u of [userA, userB]) {
    if (u?.id) { try { await admin.auth.admin.deleteUser(u.id); } catch (e) { console.error('cleanup:', u.id, e.message); } }
  }
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
