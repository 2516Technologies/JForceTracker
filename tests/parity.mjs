// Checks that the database's leave engine gives the same balances and flags as the
// prototype's engine in index.html, using the prototype's own sample data.
// Usage: node tests/parity.mjs <local test database>   (PGHOST/PGPORT/PGUSER set)
import { readFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';

const db = process.argv[2] || 'lt_test';
const html = readFileSync(new URL('../index.html', import.meta.url), 'utf8');
const start = html.indexOf("var KEY=");
const end = html.indexOf('/* ---------- ui helpers');
if (start < 0 || end < 0) throw new Error('Could not find the engine in index.html');
const engine = new Function(html.slice(start, end) +
  '\nS=seed(); return {S:S, bal:bal, evalReq:evalReq, person:person, dn:dn, TODAY:TODAY};')();
const { S, bal, evalReq, person, dn, TODAY } = engine;

const psql = (sql) => execFileSync('psql', ['-qAtX', '-v', 'ON_ERROR_STOP=1', '-d', db, '-c', sql], { encoding: 'utf8' }).trim();
const q = (v) => v == null ? 'null' : `'${String(v).replace(/'/g, "''")}'`;

// Fresh copy of the prototype's data in its own tables (system context, no signed-in user)
psql(`truncate public.lt_outbox, public.lt_requests, public.lt_adjustments, public.lt_holidays,
  public.lt_blackouts, public.lt_goals, public.lt_invoices cascade; delete from public.lt_people;`);
const ids = {};
for (const p of S.people) {
  ids[p.id] = randomUUID();
  const monthly = p.mode === 'monthly';
  psql(`insert into public.lt_people (id, email, name, short_name, role, accrual_mode, per_month, bank_days,
    accrual_start, usable_from, hours_per_day, floating_days, carryover_cap)
    values (${q(ids[p.id])}, ${q(p.id + '@parity.test')}, ${q(p.name)}, ${q(p.short)}, ${q(p.role)},
    ${q(p.role === 'admin' ? 'bank' : p.mode)}, ${monthly ? p.perMonth : 0}, ${p.mode === 'bank' ? p.bank : 0},
    ${q(monthly ? p.accrualStart : null)}, ${q(p.usableFrom || null)}, ${p.hours || 8}, ${p.floating || 0}, ${p.cap || 0})`);
}
for (const h of S.holidays) psql(`insert into public.lt_holidays (day, label) values (${q(h.date)}, ${q(h.label)})`);
for (const b of S.blackouts) psql(`insert into public.lt_blackouts (kind, month, label) values ('month', ${b.month + 1}, ${q(b.label)})`);
const rid = {};
for (const r of S.requests) {
  rid[r.id] = randomUUID();
  psql(`insert into public.lt_requests (id, person_id, start_date, end_date, leave_type, days, status, note, created_at)
    values (${q(rid[r.id])}, ${q(ids[r.person])}, ${q(r.start)}, ${q(r.end)}, ${q(r.type)}, ${r.days}, ${q(r.status)},
    ${q(r.note)}, ${q(TODAY)}::timestamptz)`);
}

let failures = 0, checks = 0;
const close = (a, b) => Math.abs(a - b) < 0.0005;
const dates = ['2026-08-01', '2026-12-15', '2026-12-31', '2027-01-01', '2027-06-30', '2027-12-31'];
for (const p of S.people.filter((x) => x.role !== 'admin')) {
  for (const d of dates) {
    const js = bal(p, dn(d));
    const [opening, earned, floating, adj, used, pend, sched, balance] =
      psql(`select concat_ws('|', opening, earned, floating, adjustments, used, pending, scheduled, balance)
            from lt_private.balance(${q(ids[p.id])}, ${q(d)})`).split('|').map(Number);
    const pairs = { opening: [js.opening, opening], earned: [js.earned, earned], floating: [js.floating, floating],
      used: [js.used, used], pend: [js.pend, pend], sched: [js.sched, sched], balance: [js.balance, balance] };
    for (const [k, [a, b]] of Object.entries(pairs)) {
      checks++;
      if (!close(a, b)) { failures++; console.log(`MISMATCH ${p.short} ${d} ${k}: prototype ${a}, database ${b}`); }
    }
  }
}
for (const r of S.requests.filter((x) => x.status === 'pending')) {
  const js = evalReq(r);
  const db = JSON.parse(psql(`select lt_private.evaluate(${q(ids[r.person])}, ${q(r.start)}, ${q(r.end)}, ${q(r.type)},
    ${r.days}, ${q(rid[r.id])}, ${q(TODAY)})`));
  checks += 2;
  if (!close(js.after, Number(db.after))) { failures++; console.log(`MISMATCH ${r.person} ${r.start} after: ${js.after} vs ${db.after}`); }
  const jsFlags = js.flags.map((f) => f.sev).sort().join(','), dbFlags = db.flags.map((f) => f.sev).sort().join(',');
  if (jsFlags !== dbFlags) { failures++; console.log(`MISMATCH ${r.person} ${r.start} flags: ${jsFlags} vs ${dbFlags}`); }
}
console.log(`${checks - failures}/${checks} parity checks match the prototype`);
process.exit(failures ? 1 : 0);
