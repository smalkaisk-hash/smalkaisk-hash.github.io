// update-workout tests — the History-edit DB sequencing, now executable.
//
// Run: `node tests/update-workout.test.mjs`  (no framework — plain Node).
//
// updateWorkout had a real data-loss bug (QA-1): editing a workout that only existed on
// THIS device (its insert failed offline) matched ZERO rows on UPDATE and returned NO
// error, so its _sync mark was cleared as "synced" and the next hydrate deleted it. The
// DB sequencing is now a module-scope `runWorkoutUpdate(id, row, db, hooks)` — split out
// the same way importData was split into planImport/runImportPlan — so the zero-row
// INSERT fallback, the double-Save guard, and the adopt-or-orphan decision are driven
// here against an injected fake `db` and spy hooks, not just matched by a source regex.
// A failure here is a bug in src/.

import { loadApp } from './qa/load-app.mjs';

const A = await loadApp();
const { runWorkoutUpdate } = A;

let pass = 0, fail = 0;
const check = (name, cond) => { cond ? (pass++, console.log('  ok  ', name)) : (fail++, console.log('  FAIL', name)); };

// A recording fake Supabase client. Each chain resolves to {data,error}; every call is
// logged so we can assert what ran and in what order. `opts` forces outcomes per op.
const makeDb = (opts = {}) => {
  const calls = [];
  const from = (table) => {
    const q = { table, op: null, row: null, id: null };
    q.update = (row) => { q.op = 'update'; q.row = row; return q; };
    q.insert = (row) => { q.op = 'insert'; q.row = row; return q; };
    q.delete = () => { q.op = 'delete'; return q; };
    q.eq = (_c, v) => { q.id = v; return q; };
    q.select = () => q;
    const run = async () => {
      if (opts.delayMs) await new Promise((r) => setTimeout(r, opts.delayMs));
      calls.push({ op: q.op, table: q.table, id: q.id });
      if (q.op === 'update') {
        if (opts.updateError) return { data: null, error: { message: 'update failed' } };
        // matched rows: default 0 (the QA-1 case), or `updateMatched` rows when set.
        const n = opts.updateMatched ?? 0;
        return { data: Array.from({ length: n }, (_, i) => ({ id: `row-${i}` })), error: null };
      }
      return { data: null, error: null };   // delete
    };
    // insert().select().single() resolves to one row (or an error).
    q.single = async () => {
      if (opts.delayMs) await new Promise((r) => setTimeout(r, opts.delayMs));
      calls.push({ op: 'insert', table: q.table, id: q.id });
      if (opts.insertError) return { data: null, error: { message: 'insert failed' } };
      return { data: { id: opts.insertedId ?? 'server-uuid' }, error: null };
    };
    q.then = (res, rej) => run().then(res, rej);
    return q;
  };
  return { db: { from }, calls };
};

const spyHooks = (extra = {}) => {
  const log = { error: 0, synced: 0, insertError: 0, adoptCalls: 0 };
  return {
    log,
    hooks: {
      onError: () => { log.error++; },
      onSynced: () => { log.synced++; },
      onInsertError: () => { log.insertError++; },
      adoptIfPresent: () => { log.adoptCalls++; return extra.present ?? true; },
      inFlight: extra.inFlight ?? new Set(),
    },
  };
};
const ops = (calls) => calls.map((c) => `${c.op}:${c.table}`).join(' ');

// A — UPDATE matched rows: mark synced, reconcile, keep the id. No insert.
{
  const { db, calls } = makeDb({ updateMatched: 1 });
  const { log, hooks } = spyHooks();
  const out = await runWorkoutUpdate('w1', { x: 1 }, db, hooks);
  check('A: a matched UPDATE marks synced and reconciles', log.synced === 1 && out.reconcile === true && out.effectiveId === 'w1');
  check('A: …and never falls back to an insert', !calls.some((c) => c.op === 'insert'));
}

// B — UPDATE errors: mark error, still reconcile (the local edit is kept), id unchanged.
{
  const { db } = makeDb({ updateError: true });
  const { log, hooks } = spyHooks();
  const out = await runWorkoutUpdate('w1', { x: 1 }, db, hooks);
  check('B: an UPDATE error marks error and still reconciles', log.error === 1 && out.reconcile === true && out.effectiveId === 'w1');
}

// C — THE QA-1 case: zero rows matched, no error → INSERT (not a cleared mark), adopt
// the server id, reconcile against it.
{
  const { db, calls } = makeDb({ updateMatched: 0, insertedId: 'adopted-id' });
  const { log, hooks } = spyHooks({ present: true });
  const out = await runWorkoutUpdate('temp-local', { x: 1 }, db, hooks);
  check('C: a zero-row UPDATE inserts instead of clearing the mark (QA-1)',
    ops(calls) === 'update:workouts insert:workouts');
  check('C: …marks neither error nor synced — the insert is the sync', log.error === 0 && log.synced === 0);
  check('C: …adopts the server id and reconciles against it', out.effectiveId === 'adopted-id' && out.reconcile === true);
}

// D — zero rows, insert OK, but the local row vanished mid-flight (adoptIfPresent false):
// the server row we just created is DELETED (not orphaned) and we do NOT reconcile.
{
  const { db, calls } = makeDb({ updateMatched: 0, insertedId: 'orphan-id' });
  const { hooks } = spyHooks({ present: false });
  const out = await runWorkoutUpdate('temp-local', { x: 1 }, db, hooks);
  check('D: an orphaned insert is deleted, not left on the server',
    ops(calls) === 'update:workouts insert:workouts delete:workouts');
  check('D: …and the caller does not reconcile a weigh-in for a row that is gone', out.reconcile === false);
}

// E — zero rows, insert errors: mark error, reconcile (local edit kept), id unchanged.
{
  const { db } = makeDb({ updateMatched: 0, insertError: true });
  const { log, hooks } = spyHooks();
  const out = await runWorkoutUpdate('temp-local', { x: 1 }, db, hooks);
  check('E: an insert-fallback error marks error and reconciles', log.insertError === 1 && out.reconcile === true && out.effectiveId === 'temp-local');
}

// F — double-Save guard: an id already in flight short-circuits with no second insert
// and no reconcile (the in-flight call owns the row).
{
  const inFlight = new Set(['temp-local']);
  const { db, calls } = makeDb({ updateMatched: 0 });
  const { hooks } = spyHooks({ inFlight });
  const out = await runWorkoutUpdate('temp-local', { x: 1 }, db, hooks);
  check('F: an id already in flight does not insert again', !calls.some((c) => c.op === 'insert'));
  check('F: …and does not reconcile (the in-flight Save owns it)', out.reconcile === false);
}

// F2 — the real race: two concurrent Saves on the SAME device-only row must produce
// exactly ONE insert (the inFlight set is shared), or a duplicate session is left behind.
{
  const inFlight = new Set();
  const { db, calls } = makeDb({ updateMatched: 0, delayMs: 5 });
  const mk = () => spyHooks({ inFlight, present: true }).hooks;
  await Promise.all([
    runWorkoutUpdate('temp-local', { x: 1 }, db, mk()),
    runWorkoutUpdate('temp-local', { x: 1 }, db, mk()),
  ]);
  const inserts = calls.filter((c) => c.op === 'insert').length;
  check('F2: two concurrent Saves on one device-only row insert exactly once', inserts === 1);
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
