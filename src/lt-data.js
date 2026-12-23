// Data layer that connects the tracker screens to Supabase.
// It returns state in the same shape the prototype keeps in `S`, so the existing
// render functions can be reused: swap load()/save() and the action handlers for these calls.
//
//   import * as LT from './src/lt-data.js';
//   LT.init(SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY);
//   await LT.signIn(email);            // sends a magic link
//   const S = await LT.loadState();    // after the link brings them back
//
// Only the publishable (anon) key belongs in the page. Row-level security in the
// database decides what each person can read and change.

import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

let sb = null;
const COLORS = ['--p-gail', '--p-ace', '--p-laura', '--p-lesley'];

export function init(url, publishableKey) {
  sb = createClient(url, publishableKey, { auth: { persistSession: true, detectSessionInUrl: true } });
  return sb;
}
export const client = () => sb;

function must({ data, error }) {
  if (error) throw new Error(error.message);
  return data;
}

// ---------- sign-in ----------
export async function signIn(email, redirectTo = window.location.href.split('#')[0]) {
  must(await sb.auth.signInWithOtp({ email, options: { emailRedirectTo: redirectTo, shouldCreateUser: true } }));
}
export async function signOut() { must(await sb.auth.signOut()); }
export async function session() { return must(await sb.auth.getSession()).session; }

// Links the signed-in account to its team row. Returns the person id, or null if the
// email is not on Jamie's team list.
export async function claimProfile() { return must(await sb.rpc('lt_claim_profile')); }

// ---------- loading ----------
const toPerson = (p, i) => ({
  id: p.id, name: p.name, short: p.short_name, role: p.role, title: p.title || '', type: p.worker_type || '',
  mode: p.accrual_mode, perMonth: Number(p.per_month), bank: Number(p.bank_days), accrualStart: p.accrual_start,
  usableFrom: p.usable_from, hours: Number(p.hours_per_day), floating: Number(p.floating_days),
  cap: Number(p.carryover_cap), color: p.role === 'admin' ? '--p-jamie' : (p.color || COLORS[i % COLORS.length]),
  email: p.email,
});
const toRequest = (r) => ({
  id: r.id, person: r.person_id, start: r.start_date, end: r.end_date, type: r.leave_type, days: Number(r.days),
  part: r.part, status: r.status, invite: r.send_invite, note: r.note, by: r.created_by || '',
  reason: r.decision_reason, sample: false, brk: r.break_id || undefined,
});

export async function loadState(year = new Date().getFullYear() + (new Date().getMonth() === 11 ? 1 : 0)) {
  const personId = await claimProfile();
  if (!personId) return { notOnTeam: true };

  const me = must(await sb.from('lt_people').select('*').eq('id', personId).single());
  const admin = me.role === 'admin';
  const from = `${year - 1}-01-01`, to = `${year + 1}-12-31`;

  const [dir, fullPeople, ownReqs, cal, hol, brk, blk, adj, pol, cyc, goals, checkins] = await Promise.all([
    sb.rpc('lt_team_directory').then(must),
    admin ? sb.from('lt_people').select('*').order('name').then(must) : Promise.resolve([me]),
    sb.from('lt_requests').select('*').order('start_date').then(must),           // own, or all for Jamie
    sb.rpc('lt_team_calendar', { p_from: from, p_to: to }).then(must),            // everyone, masked
    sb.from('lt_holidays').select('*').order('day').then(must),
    sb.from('lt_extended_breaks').select('*').order('holiday_date').then(must),
    sb.from('lt_blackouts').select('*').then(must),
    sb.from('lt_adjustments').select('*').then(must),
    sb.from('lt_policies').select('*').order('created_at', { ascending: false }).then(must),
    sb.from('lt_goal_cycles').select('*').eq('year', year).maybeSingle().then(must),
    sb.from('lt_goals').select('*, lt_goal_updates(*), lt_goal_comments(*)').then(must),
    sb.from('lt_checkins').select('*').eq('cycle_year', year).then(must),
  ]);

  // People: full rows for Jamie, directory rows (no rates) for everyone else
  const full = Object.fromEntries(fullPeople.map((p) => [p.id, p]));
  const people = dir.map((d, i) => toPerson({ ...d, ...(full[d.id] || {}) }, i));

  // Requests: own (or all, for Jamie) in full, plus everyone else's masked entries
  const known = new Set(ownReqs.map((r) => r.id));
  const requests = ownReqs.map(toRequest).concat(cal.filter((c) => !known.has(c.id)).map((c) => ({
    id: c.id, person: c.person_id, start: c.start_date, end: c.end_date, type: c.leave_type === 'out' ? 'planned' : c.leave_type,
    days: c.days == null ? 0 : Number(c.days), part: c.part, status: c.status, invite: false, note: '', masked: true,
  })));

  return {
    viewer: personId,
    people,
    requests,
    holidays: hol.map((h) => ({ id: h.id, date: h.day, label: h.label })),
    breaks: brk.map((b) => ({ id: b.id, label: b.label, date: b.holiday_date })),
    blackouts: blk.map((b) => b.kind === 'month'
      ? { id: b.id, kind: 'month', month: b.month - 1, label: b.label }      // prototype months are 0-based
      : { id: b.id, kind: 'range', start: b.start_date, end: b.end_date, label: b.label }),
    adjust: adj.map((a) => ({ id: a.id, person: a.person_id, date: a.effective_date, days: Number(a.days), reason: a.reason, by: a.created_by })),
    policies: pol.map((p) => ({ id: p.id, title: p.title, eff: p.effective_on, rev: p.revised_on || '', file: p.storage_path, current: p.is_current })),
    cycle: cyc ? { year, deadline: cyc.goals_due, ciOpen: cyc.checkin_opens, ciClose: cyc.checkin_closes } : { year },
    goals: goals.map((g) => ({
      id: g.id, person: g.person_id, cycle: g.cycle_year, title: g.title, desc: g.description, measure: g.measure,
      target: g.target_date, status: g.status, sample: false,
      updates: (g.lt_goal_updates || []).sort((a, b) => b.created_at.localeCompare(a.created_at))
        .map((u) => ({ date: u.created_at.slice(0, 10), status: u.status, text: u.body })),
      comments: (g.lt_goal_comments || []).sort((a, b) => a.created_at.localeCompare(b.created_at))
        .map((c) => ({ by: c.created_by, date: c.created_at.slice(0, 10), text: c.body })),
    })),
    checkins: Object.fromEntries(checkins.map((c) => [c.person_id, { id: c.id, text: c.body, submitted: true, ack: c.acknowledged }])),
    files: [],
    activity: [],
  };
}

// ---------- balances and checks (computed in the database) ----------
export async function balance(personId, asOf) {
  return must(await sb.rpc('lt_balance', { p_person: personId, p_as_of: asOf })).at(0);
}
export async function previewRequest({ person, start, end, type, days, excludeId = null }) {
  return must(await sb.rpc('lt_preview_request', {
    p_person: person, p_start: start, p_end: end, p_type: type, p_days: days, p_exclude: excludeId,
  }));
}
export async function reviewRequest(id) { return must(await sb.rpc('lt_request_review', { p_request: id })); }

// ---------- requests ----------
// Team member: status starts as pending. Jamie logging an absence: pass status 'approved'.
export async function submitRequest({ person, start, end, type, days, part = '', note = '', status, invite, breakId }) {
  const row = { person_id: person, start_date: start, end_date: end, leave_type: type, days, part, note };
  if (status) row.status = status;
  if (invite != null) row.send_invite = invite;
  if (breakId) row.break_id = breakId;
  return toRequest(must(await sb.from('lt_requests').insert(row).select().single()));
}
export async function jamieOutOfOffice({ start, end, days, part = '', note = '', alsoBlackout = false, jamieId }) {
  const r = await submitRequest({ person: jamieId, start, end, type: 'ooo', days, part, note, status: 'approved', invite: true });
  if (alsoBlackout) await addBlackout({ start, end, label: 'Jamie out of office' + (note ? ': ' + note : '') });
  return r;
}
const setReq = async (id, patch) => toRequest(must(await sb.from('lt_requests').update(patch).eq('id', id).select().single()));
export const approve = (id, reason = '') => setReq(id, { status: 'approved', decision_reason: reason });
export const deny = (id, reason = '') => setReq(id, { status: 'denied', decision_reason: reason });
export const cancel = (id) => setReq(id, { status: 'cancelled' });
export const markNotTaken = (id) => setReq(id, { status: 'nottaken' });
export const restore = (id) => setReq(id, { status: 'approved' });
export const editRequest = (id, { start, end, type, days, part, note }) =>
  setReq(id, { start_date: start, end_date: end, leave_type: type, days, part, note });
export async function deleteRequest(id) { must(await sb.from('lt_requests').delete().eq('id', id)); }

// ---------- Jamie's setup ----------
export async function addAdjustment({ person, days, date, reason }) {
  return must(await sb.from('lt_adjustments').insert({ person_id: person, days, effective_date: date, reason }).select().single());
}
export async function deleteAdjustment(id) { must(await sb.from('lt_adjustments').delete().eq('id', id)); }
export async function updateRule(personId, key, value) {
  const col = { perMonth: 'per_month', bank: 'bank_days', hours: 'hours_per_day', usableFrom: 'usable_from', cap: 'carryover_cap' }[key];
  if (!col) throw new Error('Unknown rule ' + key);
  must(await sb.from('lt_people').update({ [col]: value }).eq('id', personId));
}
export async function addBlackout({ start, end, label }) {
  return must(await sb.from('lt_blackouts').insert({ kind: 'range', start_date: start, end_date: end, label }).select().single());
}
export async function deleteBlackout(id) { must(await sb.from('lt_blackouts').delete().eq('id', id)); }
export async function addHoliday({ date, label }) { return must(await sb.from('lt_holidays').insert({ day: date, label }).select().single()); }
export async function deleteHoliday(id) { must(await sb.from('lt_holidays').delete().eq('id', id)); }
export async function addBreak({ date, label }) { return must(await sb.from('lt_extended_breaks').insert({ holiday_date: date, label }).select().single()); }
export async function deleteBreak(id) { must(await sb.from('lt_extended_breaks').delete().eq('id', id)); }
export async function updateCycle(year, key, value) {
  const col = { deadline: 'goals_due', ciOpen: 'checkin_opens', ciClose: 'checkin_closes' }[key];
  must(await sb.from('lt_goal_cycles').update({ [col]: value }).eq('year', year));
}

// ---------- goals ----------
export async function saveGoal({ person, cycle, title, desc, measure, target }) {
  return must(await sb.from('lt_goals').insert({ person_id: person, cycle_year: cycle, title, description: desc, measure, target_date: target || null }).select().single());
}
const setGoal = async (id, patch) => must(await sb.from('lt_goals').update(patch).eq('id', id).select().single());
export const submitGoal = (id) => setGoal(id, { status: 'submitted' });
export const approveGoal = (id) => setGoal(id, { status: 'approved' });
export async function requestGoalChanges(id, comment) {
  await addComment(id, comment);
  return setGoal(id, { status: 'changes' });
}
export async function deleteGoal(id) { must(await sb.from('lt_goals').delete().eq('id', id)); }
export async function addComment(goalId, text) { must(await sb.from('lt_goal_comments').insert({ goal_id: goalId, body: text })); }
export async function addUpdate(goalId, status, text) { must(await sb.from('lt_goal_updates').insert({ goal_id: goalId, status, body: text })); }
export async function submitCheckin(person, year, text) {
  must(await sb.from('lt_checkins').insert({ person_id: person, cycle_year: year, body: text }));
}
export async function acknowledgeCheckin(id) { must(await sb.from('lt_checkins').update({ acknowledged: true }).eq('id', id)); }

// ---------- files ----------
export async function uploadPolicy(file, { title, effective }) {
  const path = `${Date.now()}-${file.name}`;
  must(await sb.storage.from('lt-policies').upload(path, file));
  must(await sb.from('lt_policies').update({ is_current: false }).eq('is_current', true));
  return must(await sb.from('lt_policies').insert({ title, effective_on: effective, storage_path: path, is_current: true }).select().single());
}
export async function policyUrl(path) {
  return must(await sb.storage.from('lt-policies').createSignedUrl(path, 600)).signedUrl;
}
// Jamie uploads an invoice and gets the check against workdays and leave back
export async function uploadInvoice(file, { person, month, amount, hoursBilled, daysBilled, note = '' }) {
  const path = `${person}/${month}-${file.name}`;
  must(await sb.storage.from('lt-invoices').upload(path, file, { upsert: true }));
  const inv = must(await sb.from('lt_invoices').upsert({
    person_id: person, period_month: `${month}-01`, amount, hours_billed: hoursBilled ?? null,
    days_billed: daysBilled ?? null, storage_path: path, note,
  }, { onConflict: 'person_id,period_month' }).select().single());
  return { invoice: inv, check: must(await sb.rpc('lt_invoice_check', { p_invoice: inv.id })) };
}
export async function uploadGoalFile(file, person) {
  const path = `${person}/${Date.now()}-${file.name}`;
  must(await sb.storage.from('lt-goal-files').upload(path, file));
  must(await sb.from('lt_goal_files').insert({ person_id: person, file_name: file.name, storage_path: path }));
}

// ---------- sent log (Jamie only) ----------
export async function sentLog(limit = 40) {
  return must(await sb.from('lt_outbox').select('id, kind, payload, status, created_at, sent_at').order('created_at', { ascending: false }).limit(limit));
}
