-- Access rules and request flow, run on a local Postgres with tests/supabase_stub.sql.
-- Uses a made-up team; no real people.
\set ON_ERROR_STOP 1
set client_min_messages = warning;
\o /dev/null

-- ---------- fixtures (as system) ----------
insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-00000000000a', 'boss@example.test'),
  ('00000000-0000-0000-0000-00000000000b', 'bea@example.test'),
  ('00000000-0000-0000-0000-00000000000c', 'cara@example.test'),
  ('00000000-0000-0000-0000-00000000000d', 'outsider@example.test');

insert into public.lt_people (id, email, name, short_name, role, accrual_mode, per_month, bank_days,
  accrual_start, usable_from, hours_per_day, floating_days, carryover_cap, service_step_days, service_max_annual, user_id) values
  ('10000000-0000-0000-0000-00000000000a', 'boss@example.test', 'Boss Person', 'Boss', 'admin', 'bank', 0, 0, null, null, 8, 0, 0, 0, null,
   '00000000-0000-0000-0000-00000000000a'),
  ('10000000-0000-0000-0000-00000000000b', 'bea@example.test', 'Bea Example', 'Bea', 'employee', 'monthly', 0.83, 0,
   '2026-06-01', '2026-08-30', 8, 1, 5, 1, 15, null),
  ('10000000-0000-0000-0000-00000000000c', 'cara@example.test', 'Cara Example', 'Cara', 'employee', 'bank', 0, 10,
   null, '2026-01-01', 8, 0, 0, 0, null, '00000000-0000-0000-0000-00000000000c');

create or replace function pg_temp.act(p_email text) returns void language plpgsql as $$
declare v uuid;
begin
  select id into v from auth.users where email = p_email;
  perform set_config('request.jwt.claim.sub', v::text, false);
  perform set_config('request.jwt.claims', json_build_object('sub', v, 'email', p_email)::text, false);
end $$;
create or replace function pg_temp.expect_fail(p_sql text, p_label text) returns void language plpgsql as $$
begin
  begin
    execute p_sql;
  exception when others then
    raise notice 'ok (refused): % -> %', p_label, sqlerrm;
    return;
  end;
  raise exception 'FAIL: expected refusal for %', p_label;
end $$;
create or replace function pg_temp.check(cond boolean, p_label text) returns void language plpgsql as $$
begin
  if cond is not true then raise exception 'FAIL: %', p_label; end if;
  raise notice 'ok: %', p_label;
end $$;
set client_min_messages = notice;

-- 1. Business days skip weekends and holidays (Dec 24, 25, 31 are holidays)
select pg_temp.check(public.lt_business_days('2026-12-21', '2026-12-31') = 6, 'business days Dec 21-31 = 6');

-- 2. Bea signs in for the first time and claims her row by email
select pg_temp.act('bea@example.test');
set role authenticated;
select pg_temp.check(public.lt_claim_profile() = '10000000-0000-0000-0000-00000000000b', 'Bea claims her profile');
select pg_temp.check((select count(*) from public.lt_people) = 1, 'Bea sees only her own people row');
select pg_temp.check((select count(*) from public.lt_team_directory()) = 3, 'Bea sees the team directory');
update public.lt_people set per_month = 5 where short_name = 'Bea';
reset role;
select pg_temp.check((select per_month from public.lt_people where short_name = 'Bea') = 0.83, 'Bea cannot raise her own accrual');
select pg_temp.act('bea@example.test');
set role authenticated;

-- 3. An account that is not on the team (for example a CEOnyx user) gets nothing
reset role;
select pg_temp.act('outsider@example.test');
set role authenticated;
select pg_temp.check(public.lt_claim_profile() is null, 'outsider cannot claim a profile');
select pg_temp.check((select count(*) from public.lt_people) = 0, 'outsider sees no people');
select pg_temp.check((select count(*) from public.lt_holidays) = 0, 'outsider sees no holidays');
select pg_temp.expect_fail($$select * from public.lt_team_calendar('2026-01-01', '2027-12-31')$$, 'outsider reads team calendar');
select pg_temp.expect_fail($$insert into public.lt_requests (person_id, start_date, end_date, leave_type, days)
  values ('10000000-0000-0000-0000-00000000000b', '2027-03-01', '2027-03-01', 'planned', 1)$$, 'outsider files a request');

-- 4. Boss logs Bea's 2026 history (approved), which goes straight in
reset role;
select pg_temp.act('boss@example.test');
set role authenticated;
insert into public.lt_requests (person_id, start_date, end_date, leave_type, days, status, note) values
  ('10000000-0000-0000-0000-00000000000b', '2026-08-28', '2026-08-28', 'planned', 1, 'approved', 'history'),
  ('10000000-0000-0000-0000-00000000000b', '2026-11-02', '2026-11-02', 'sick', 1, 'approved', 'history'),
  ('10000000-0000-0000-0000-00000000000b', '2026-10-12', '2026-10-14', 'unpaid', 3, 'approved', 'history');
select pg_temp.check(abs((select balance from public.lt_balance('10000000-0000-0000-0000-00000000000b', '2026-12-31'))
  - (0.83 * 213 / 30.4167 + 1 - 2)) < 0.001, 'Bea 2026 closing balance = earned + floating - PTO used (unpaid not deducted)');
select pg_temp.check(abs((select opening from public.lt_balance('10000000-0000-0000-0000-00000000000b', '2027-01-01'))
  - least(0.83 * 213 / 30.4167 + 1 - 2, 5)) < 0.001, 'Bea 2027 opening = 2026 balance capped at 5');

-- 5. Bea requests time off; the request starts pending and Boss is emailed
reset role;
select pg_temp.act('bea@example.test');
set role authenticated;
select pg_temp.expect_fail($$insert into public.lt_requests (person_id, start_date, end_date, leave_type, days, status)
  values ('10000000-0000-0000-0000-00000000000b', '2027-03-01', '2027-03-02', 'planned', 2, 'approved')$$, 'Bea self-approves');
select pg_temp.expect_fail($$insert into public.lt_requests (person_id, start_date, end_date, leave_type, days)
  values ('10000000-0000-0000-0000-00000000000c', '2027-03-01', '2027-03-02', 'planned', 2)$$, 'Bea files for Cara');
select pg_temp.expect_fail($$insert into public.lt_requests (person_id, start_date, end_date, leave_type, days)
  values ('10000000-0000-0000-0000-00000000000b', '2027-03-06', '2027-03-07', 'planned', 2)$$, 'Bea claims 2 days on a weekend');
insert into public.lt_requests (id, person_id, start_date, end_date, leave_type, days, note)
  values ('20000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-00000000000b', '2027-06-14', '2027-06-18', 'planned', 5, 'Trip');
select pg_temp.check((select status from public.lt_requests where id = '20000000-0000-0000-0000-000000000001') = 'pending', 'request starts pending');
select pg_temp.check((select count(*) from public.lt_requests) = 4, 'Bea sees only her own requests');
select pg_temp.expect_fail($$update public.lt_requests set status = 'approved' where id = '20000000-0000-0000-0000-000000000001'$$, 'Bea approves her own request');
select pg_temp.expect_fail($$update public.lt_requests set days = 0.5 where note = 'history' and leave_type = 'sick'$$, 'Bea edits her history');
-- June is a blackout month, so the preview flags it
select pg_temp.check((public.lt_preview_request('10000000-0000-0000-0000-00000000000b', '2027-06-14', '2027-06-18', 'planned', 5,
  '20000000-0000-0000-0000-000000000001') -> 'flags')::text like '%Blackout%', 'June request is flagged as a blackout');
select pg_temp.expect_fail($$select * from public.lt_balance('10000000-0000-0000-0000-00000000000c')$$, 'Bea reads Cara''s balance');

-- 6. Cara sees Bea is out, but not why
reset role;
select pg_temp.act('cara@example.test');
set role authenticated;
select pg_temp.check((select leave_type from public.lt_team_calendar('2027-06-01', '2027-06-30') where short_name = 'Bea') = 'out', 'Cara sees Bea as out only');
select pg_temp.check((select note from public.lt_team_calendar('2027-06-01', '2027-06-30') where short_name = 'Bea') = '', 'Cara does not see Bea''s note');
select pg_temp.check((select count(*) from public.lt_requests) = 0, 'Cara cannot read Bea''s requests table rows');

-- 7. Boss reviews: flagged, so approving needs a reason; approval queues an invite
reset role;
select pg_temp.act('boss@example.test');
set role authenticated;
select pg_temp.check(jsonb_array_length(public.lt_request_review('20000000-0000-0000-0000-000000000001') -> 'flags') >= 1, 'Boss sees flags on review');
select pg_temp.expect_fail($$update public.lt_requests set status = 'approved' where id = '20000000-0000-0000-0000-000000000001'$$, 'approve flagged request with no reason');
update public.lt_requests set status = 'approved', decision_reason = 'Covered by Cara; YPO renewals done early'
  where id = '20000000-0000-0000-0000-000000000001';
select pg_temp.check((select calendar_uid from public.lt_requests where id = '20000000-0000-0000-0000-000000000001') is not null, 'approved request gets an invite id');
select pg_temp.check((select count(*) from public.lt_outbox where kind = 'invite' and request_id = '20000000-0000-0000-0000-000000000001') = 1, 'approval queues one calendar invite');
select pg_temp.check((select count(*) from public.lt_outbox where kind = 'email' and payload->>'subject' like 'Approved:%') = 1, 'approval queues an email to Bea');

-- 8. Bea cancels the upcoming approved request: invite withdrawal is queued
reset role;
select pg_temp.act('bea@example.test');
set role authenticated;
select pg_temp.check((select count(*) from public.lt_outbox) = 0, 'Bea cannot read the outbox');
update public.lt_requests set status = 'cancelled' where id = '20000000-0000-0000-0000-000000000001';
reset role;
select pg_temp.check((select count(*) from public.lt_outbox where kind = 'invite_cancel') = 1, 'cancel queues an invite withdrawal');

-- 9. Goals: Bea drafts and submits; cannot approve; Boss approves
select pg_temp.act('bea@example.test');
set role authenticated;
insert into public.lt_goals (id, person_id, cycle_year, title) values
  ('30000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-00000000000b', 2027, 'Document weekly processes');
update public.lt_goals set status = 'submitted' where id = '30000000-0000-0000-0000-000000000001';
select pg_temp.expect_fail($$update public.lt_goals set status = 'approved' where id = '30000000-0000-0000-0000-000000000001'$$, 'Bea approves her own goal');
reset role;
select pg_temp.act('cara@example.test');
set role authenticated;
select pg_temp.check((select count(*) from public.lt_goals) = 0, 'Cara cannot see Bea''s goals');
reset role;
select pg_temp.act('boss@example.test');
set role authenticated;
update public.lt_goals set status = 'approved' where id = '30000000-0000-0000-0000-000000000001';
select pg_temp.check((select status from public.lt_goals where id = '30000000-0000-0000-0000-000000000001') = 'approved', 'Boss approves the goal');

-- 10. Invoice check: Bea's October 2026 invoice billed 19 days; Oct has 22 workdays, 3 unpaid
insert into public.lt_invoices (id, person_id, period_month, amount, days_billed)
  values ('40000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-00000000000b', '2026-10-01', 1500, 19);
select pg_temp.check((public.lt_invoice_check('40000000-0000-0000-0000-000000000001') ->> 'matches')::boolean, 'October invoice matches workdays less unpaid leave');
update public.lt_invoices set days_billed = 22 where id = '40000000-0000-0000-0000-000000000001';
select pg_temp.check(not (public.lt_invoice_check('40000000-0000-0000-0000-000000000001') ->> 'matches')::boolean, 'invoice that bills unpaid days is flagged');

-- 11. Service steps: after one completed year Bea earns an extra day a year
select pg_temp.check(abs((select earned from public.lt_balance('10000000-0000-0000-0000-00000000000b', '2027-12-31'))
  - (0.83 * 364 / 30.4167 + (1.0/12) * (date '2027-12-31' - date '2027-06-01') / 30.4167)) < 0.001, 'service step adds accrual from the anniversary');

reset role;
\o
select 'all tests passed' as result;
