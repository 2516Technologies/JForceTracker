-- J Force Leave and Goals Tracker: leave engine, guards, notifications, row-level security
-- The balance and flag rules mirror the prototype's engine in index.html (bal, carry, evalReq).
-- Not yet applied to any live project.

begin;

-- Internal helpers live in a schema the Supabase API does not expose.
create schema if not exists lt_private;
grant usage on schema lt_private to authenticated, service_role;

-- ---------- who is calling ----------
create or replace function lt_private.my_person_id()
returns uuid language sql stable security definer set search_path = '' as $$
  select p.id from public.lt_people p
  where p.user_id = (select auth.uid()) and p.active
$$;

create or replace function lt_private.is_admin()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.lt_people p
    where p.user_id = (select auth.uid()) and p.active and p.role = 'admin'
  )
$$;

create or replace function lt_private.is_member()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.lt_people p
    where p.user_id = (select auth.uid()) and p.active
  )
$$;

-- System context: service role or SQL editor (no signed-in user)
create or replace function lt_private.is_system()
returns boolean language sql stable set search_path = '' as $$
  select (select auth.uid()) is null
$$;

-- ---------- calendar math ----------
create or replace function lt_private.uses_pto(t public.lt_leave_type)
returns boolean language sql immutable set search_path = '' as $$
  select t not in ('unpaid', 'extended', 'ooo')
$$;

-- Weekdays in [a, b] that are not company holidays
create or replace function public.lt_business_days(a date, b date)
returns int language sql stable security definer set search_path = '' as $$
  select count(*)::int
  from generate_series(a, b, interval '1 day') g(d)
  where extract(isodow from g.d) < 6
    and not exists (select 1 from public.lt_holidays h where h.day = g.d::date)
$$;

-- ---------- balance engine ----------
-- Unchecked core. Mirrors bal() in the prototype:
--   balance = opening (carryover) + earned + floating + adjustments - used
-- used counts approved PTO-type entries starting on or before as_of in the same year,
-- pending counts pending ones starting on or before as_of, scheduled counts approved ones after it.
create or replace function lt_private.balance(p_person uuid, p_as_of date, p_exclude uuid default null)
returns table (
  opening numeric, earned numeric, floating numeric, adjustments numeric,
  used numeric, pending numeric, scheduled numeric, balance numeric
)
language plpgsql stable security definer set search_path = '' as $$
declare
  p public.lt_people%rowtype;
  y int := extract(year from p_as_of)::int;
  y_start date := make_date(y, 1, 1);
  v_from date;
  v_open numeric := 0;
  v_earned numeric := 0;
  v_float numeric := 0;
  v_adj numeric := 0;
  v_used numeric := 0;
  v_pend numeric := 0;
  v_sched numeric := 0;
  k int;
  anniv date;
begin
  select * into p from public.lt_people where id = p_person;
  if not found then
    raise exception 'Unknown person %', p_person;
  end if;

  if p.accrual_mode = 'monthly' then
    v_open := lt_private.carryover(p_person, y);
    v_from := greatest(y_start, p.accrual_start);
    v_earned := p.per_month * greatest(0, (p_as_of - v_from)::numeric / 30.4167);
    -- Service steps: each completed year adds service_step_days a year, accrued monthly
    -- from the anniversary, until the annual ceiling is reached.
    if p.service_step_days > 0 and p.service_max_annual is not null then
      k := 1;
      loop
        exit when p.per_month * 12 + k * p.service_step_days > p.service_max_annual + 0.001;
        anniv := (p.accrual_start + make_interval(years => k))::date;
        exit when anniv > p_as_of;
        v_earned := v_earned + (p.service_step_days / 12)
          * greatest(0, (p_as_of - greatest(y_start, anniv))::numeric / 30.4167);
        k := k + 1;
      end loop;
    end if;
    -- Floating holidays are only granted once accrual has started that year
    v_float := case when p.accrual_start <= make_date(y, 12, 31) then p.floating_days else 0 end;
  else
    v_earned := p.bank_days;
  end if;

  select
    coalesce(sum(r.days) filter (where r.status = 'approved' and r.start_date <= p_as_of), 0),
    coalesce(sum(r.days) filter (where r.status = 'pending'  and r.start_date <= p_as_of), 0),
    coalesce(sum(r.days) filter (where r.status = 'approved' and r.start_date >  p_as_of), 0)
  into v_used, v_pend, v_sched
  from public.lt_requests r
  where r.person_id = p_person
    and (p_exclude is null or r.id <> p_exclude)
    and lt_private.uses_pto(r.leave_type)
    and extract(year from r.start_date)::int = y;

  select coalesce(sum(a.days), 0) into v_adj
  from public.lt_adjustments a
  where a.person_id = p_person
    and extract(year from a.effective_date)::int = y
    and a.effective_date <= p_as_of;

  return query select v_open, v_earned, v_float, v_adj, v_used, v_pend, v_sched,
    v_open + v_earned + v_float + v_adj - v_used;
end
$$;

-- Mirrors carry(): last year's closing balance, capped; a negative balance carries in full.
create or replace function lt_private.carryover(p_person uuid, p_year int)
returns numeric language plpgsql stable security definer set search_path = '' as $$
declare
  p public.lt_people%rowtype;
  b numeric;
begin
  select * into p from public.lt_people where id = p_person;
  if p.accrual_mode = 'bank' or p.accrual_start is null
     or p_year <= extract(year from p.accrual_start)::int then
    return 0;
  end if;
  select x.balance into b from lt_private.balance(p_person, make_date(p_year - 1, 12, 31)) x;
  if b < 0 then
    return b;
  end if;
  return least(b, p.carryover_cap);
end
$$;

-- Public, checked: you can see your own balance; Jamie can see anyone's.
create or replace function public.lt_balance(p_person uuid, p_as_of date default current_date)
returns table (
  opening numeric, earned numeric, floating numeric, adjustments numeric,
  used numeric, pending numeric, scheduled numeric, balance numeric
)
language plpgsql stable security definer set search_path = '' as $$
begin
  if not (lt_private.is_admin() or lt_private.is_system()
          or p_person = lt_private.my_person_id()) then
    raise exception 'Not allowed to read this balance' using errcode = '42501';
  end if;
  return query select * from lt_private.balance(p_person, p_as_of);
end
$$;

-- ---------- request checks (mirrors evalReq) ----------
create or replace function lt_private.evaluate(
  p_person uuid, p_start date, p_end date, p_type public.lt_leave_type,
  p_days numeric, p_exclude uuid default null, p_as_of date default current_date
) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  p public.lt_people%rowtype;
  b record;
  v_after numeric;
  v_need int := 0;
  v_notice int := p_start - p_as_of;
  flags jsonb := '[]'::jsonb;
  bl record;
  o record;
begin
  select * into p from public.lt_people where id = p_person;
  select * into b from lt_private.balance(p_person, p_start, p_exclude);
  v_after := b.balance - b.pending - case when lt_private.uses_pto(p_type) then p_days else 0 end;

  if p_type = 'floating' then
    v_need := 14;
  elsif p_type in ('planned', 'unpaid') then
    v_need := case when p_days > 10 then 42 when p_days >= 6 then 28 else 14 end;
  end if;

  if p_type not in ('sick', 'unplanned') and v_need > 0 and v_notice < v_need then
    flags := flags || jsonb_build_object('sev', 'warn', 'text',
      format('Short notice: %s days needed, %s given.', v_need, greatest(v_notice, 0)));
  end if;

  if p.accrual_mode = 'monthly' and lt_private.uses_pto(p_type) and p_type <> 'sick'
     and p.usable_from is not null and p_start < p.usable_from then
    flags := flags || jsonb_build_object('sev', 'warn', 'text',
      format('PTO is usable from %s.', to_char(p.usable_from, 'Mon FMDD, YYYY')));
  end if;

  if lt_private.uses_pto(p_type) and v_after < 0 then
    flags := flags || jsonb_build_object('sev', 'bad', 'text',
      format('Overdraws the balance by %s day(s).', round(-v_after, 1)));
  end if;

  if p_type <> 'extended' then
    for bl in
      select distinct x.id, x.label
      from public.lt_blackouts x
      join generate_series(p_start, p_end, interval '1 day') g(d) on
        (x.kind = 'month' and extract(month from g.d)::int = x.month)
        or (x.kind = 'range' and g.d::date between x.start_date and x.end_date)
    loop
      flags := flags || jsonb_build_object('sev', 'bad', 'text',
        format('Blackout: %s.', bl.label), 'blackout_id', bl.id);
    end loop;
  end if;

  if p_days >= 5 then
    for o in
      select q.short_name
      from public.lt_requests r join public.lt_people q on q.id = r.person_id
      where (p_exclude is null or r.id <> p_exclude)
        and r.person_id <> p_person and q.role <> 'admin'
        and r.days >= 5 and r.status in ('approved', 'pending')
        and r.start_date <= p_end and r.end_date >= p_start
    loop
      flags := flags || jsonb_build_object('sev', 'warn', 'text',
        format('Overlaps %s''s leave of 5+ days. Policy asks for staggered coverage.', o.short_name));
    end loop;
  end if;

  return jsonb_build_object(
    'balance', to_jsonb(b),
    'after', v_after,
    'notice_days', v_notice,
    'flags', flags
  );
end
$$;

-- Preview a request before submitting it (the balance check on the request form)
create or replace function public.lt_preview_request(
  p_person uuid, p_start date, p_end date, p_type public.lt_leave_type,
  p_days numeric, p_exclude uuid default null
) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not (lt_private.is_admin() or lt_private.is_system()
          or p_person = lt_private.my_person_id()) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  return lt_private.evaluate(p_person, p_start, p_end, p_type, p_days, p_exclude, current_date)
    || jsonb_build_object('business_days', public.lt_business_days(p_start, p_end));
end
$$;

-- Checks for a stored request, judged from the day it was submitted (for Jamie's approval card)
create or replace function public.lt_request_review(p_request uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare r public.lt_requests%rowtype;
begin
  select * into r from public.lt_requests where id = p_request;
  if not found then raise exception 'Unknown request'; end if;
  if not (lt_private.is_admin() or lt_private.is_system()
          or r.person_id = lt_private.my_person_id()) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  return lt_private.evaluate(r.person_id, r.start_date, r.end_date, r.leave_type, r.days,
                             r.id, r.created_at::date);
end
$$;

-- ---------- shared views for the whole team ----------
-- Everyone can see who is off so they can coordinate (Jamie's Dec 15 ask).
-- Other people's entries show only as "out": no type, note or days.
create or replace function public.lt_team_calendar(p_from date, p_to date)
returns table (
  id uuid, person_id uuid, short_name text, color text,
  start_date date, end_date date, part text, status public.lt_request_status,
  leave_type text, days numeric, note text
)
language plpgsql stable security definer set search_path = '' as $$
declare me uuid := lt_private.my_person_id(); adm boolean := lt_private.is_admin();
begin
  if not (adm or me is not null or lt_private.is_system()) then
    raise exception 'Not a member of this tracker' using errcode = '42501';
  end if;
  return query
  select r.id, r.person_id, p.short_name, p.color, r.start_date, r.end_date, r.part, r.status,
    case when adm or r.person_id = me or r.leave_type = 'ooo' then r.leave_type::text else 'out' end,
    case when adm or r.person_id = me then r.days end,
    case when adm or r.person_id = me then r.note else '' end
  from public.lt_requests r join public.lt_people p on p.id = r.person_id
  where r.status in ('approved', 'pending')
    and r.end_date >= p_from and r.start_date <= p_to
  order by r.start_date;
end
$$;

create or replace function public.lt_team_directory()
returns table (id uuid, name text, short_name text, role public.lt_role, title text, color text)
language plpgsql stable security definer set search_path = '' as $$
begin
  if not (lt_private.is_member() or lt_private.is_system()) then
    raise exception 'Not a member of this tracker' using errcode = '42501';
  end if;
  return query select p.id, p.name, p.short_name, p.role, p.title, p.color
    from public.lt_people p where p.active order by p.role, p.name;
end
$$;

-- First sign-in: link the signed-in account to the person with the same email.
create or replace function public.lt_claim_profile()
returns uuid language plpgsql volatile security definer set search_path = '' as $$
declare
  v_email text := lower((select auth.jwt()) ->> 'email');
  v_id uuid;
begin
  if (select auth.uid()) is null or v_email is null then
    raise exception 'Sign in first' using errcode = '42501';
  end if;
  select id into v_id from public.lt_people where user_id = (select auth.uid());
  if v_id is not null then return v_id; end if;
  update public.lt_people set user_id = (select auth.uid()), updated_at = now()
    where lower(email) = v_email and user_id is null and active
    returning id into v_id;
  return v_id;  -- null means this email is not on the team list
end
$$;

-- ---------- invoice check ----------
-- Compares what was billed for a month with the workdays that month, less unpaid leave.
create or replace function public.lt_invoice_check(p_invoice uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  i public.lt_invoices%rowtype;
  p public.lt_people%rowtype;
  m_start date; m_end date;
  v_workdays int; v_unpaid numeric; v_pto numeric; v_billed numeric; v_expected numeric;
begin
  select * into i from public.lt_invoices where id = p_invoice;
  if not found then raise exception 'Unknown invoice'; end if;
  if not (lt_private.is_admin() or lt_private.is_system()) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  select * into p from public.lt_people where id = i.person_id;
  m_start := i.period_month;
  m_end := (i.period_month + interval '1 month - 1 day')::date;
  v_workdays := public.lt_business_days(m_start, m_end);

  -- Leave days falling inside the month (entries spanning months are prorated by business days)
  select
    coalesce(sum(case when r.leave_type = 'unpaid' then r.days *
      public.lt_business_days(greatest(r.start_date, m_start), least(r.end_date, m_end))::numeric
      / nullif(public.lt_business_days(r.start_date, r.end_date), 0) end), 0),
    coalesce(sum(case when lt_private.uses_pto(r.leave_type) then r.days *
      public.lt_business_days(greatest(r.start_date, m_start), least(r.end_date, m_end))::numeric
      / nullif(public.lt_business_days(r.start_date, r.end_date), 0) end), 0)
  into v_unpaid, v_pto
  from public.lt_requests r
  where r.person_id = i.person_id and r.status = 'approved'
    and r.start_date <= m_end and r.end_date >= m_start;

  v_billed := coalesce(i.days_billed, i.hours_billed / nullif(p.hours_per_day, 0));
  v_expected := v_workdays - v_unpaid;

  return jsonb_build_object(
    'person', p.short_name,
    'month', to_char(m_start, 'FMMonth YYYY'),
    'workdays', v_workdays,
    'unpaid_days', round(v_unpaid, 2),
    'pto_days', round(v_pto, 2),
    'expected_paid_days', round(v_expected, 2),
    'billed_days', round(v_billed, 2),
    'difference', round(v_billed - v_expected, 2),
    'matches', v_billed is not null and abs(v_billed - v_expected) < 0.25
  );
end
$$;

-- ---------- notification helpers ----------
create or replace function lt_private.admin_emails()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(email), '[]'::jsonb) from public.lt_people
  where role = 'admin' and active
$$;

create or replace function lt_private.team_emails()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(email), '[]'::jsonb) from public.lt_people where active
$$;

create or replace function lt_private.queue_email(p_to jsonb, p_subject text, p_body text, p_request uuid default null)
returns void language sql security definer set search_path = '' as $$
  insert into public.lt_outbox (kind, request_id, payload)
  values ('email', p_request, jsonb_build_object('to', p_to, 'subject', p_subject, 'text', p_body))
$$;

create or replace function lt_private.date_range_text(a date, b date)
returns text language sql immutable set search_path = '' as $$
  select case when a = b then to_char(a, 'Mon FMDD')
              else to_char(a, 'Mon FMDD') || ' to ' || to_char(b, 'Mon FMDD') end
$$;

-- ---------- request guard (before insert or update) ----------
create or replace function lt_private.requests_guard()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  me uuid := lt_private.my_person_id();
  adm boolean := lt_private.is_admin() or lt_private.is_system();
  v_eval jsonb;
begin
  new.updated_at := now();

  -- Days can't exceed the business days in the range
  if new.days > public.lt_business_days(new.start_date, new.end_date) then
    raise exception 'Days (%) exceed the business days in % to %', new.days, new.start_date, new.end_date;
  end if;

  if not adm then
    if me is null then
      raise exception 'Not a member of this tracker' using errcode = '42501';
    end if;
    if tg_op = 'INSERT' then
      if new.person_id <> me then
        raise exception 'You can only request your own time off' using errcode = '42501';
      end if;
      if new.status <> 'pending' or new.leave_type = 'ooo' then
        raise exception 'New requests start as pending' using errcode = '42501';
      end if;
      new.send_invite := false;
      new.decided_by := null; new.decided_at := null; new.decision_reason := '';
      new.calendar_uid := null;
      new.created_by := me;
      if new.leave_type = 'extended' and exists (
        select 1 from public.lt_requests r
        where r.person_id = me and r.break_id = new.break_id
          and r.status in ('approved', 'pending')) then
        raise exception 'You already chose a day for this break';
      end if;
    else
      -- The only change a team member can make: cancel their own pending or future request
      if old.person_id <> me
         or new.status <> 'cancelled'
         or old.status not in ('pending', 'approved')
         or (old.status = 'approved' and old.start_date <= current_date)
         or (new.start_date, new.end_date, new.leave_type, new.days, new.part, new.person_id)
            is distinct from (old.start_date, old.end_date, old.leave_type, old.days, old.part, old.person_id) then
        raise exception 'You can only cancel your own pending or upcoming request' using errcode = '42501';
      end if;
      new.send_invite := old.send_invite;
      new.decided_by := old.decided_by; new.decided_at := old.decided_at;
      new.decision_reason := old.decision_reason;
      new.calendar_uid := old.calendar_uid;
    end if;
    return new;
  end if;

  -- Jamie (or the system)
  if tg_op = 'INSERT' then
    new.created_by := coalesce(new.created_by, me);
    if new.status in ('approved', 'denied') then
      new.decided_by := coalesce(new.decided_by, me);
      new.decided_at := coalesce(new.decided_at, now());
    end if;
  elsif new.status is distinct from old.status and new.status in ('approved', 'denied') then
    new.decided_by := coalesce(me, new.decided_by);
    new.decided_at := now();
    -- A flagged request needs a reason to approve (as in the prototype)
    if new.status = 'approved' and old.status = 'pending' then
      v_eval := lt_private.evaluate(new.person_id, new.start_date, new.end_date, new.leave_type,
                                    new.days, new.id, old.created_at::date);
      if jsonb_array_length(v_eval -> 'flags') > 0 and length(trim(new.decision_reason)) = 0 then
        raise exception 'This request has flags. Add a reason to approve it.';
      end if;
      new.send_invite := true;
    end if;
  end if;

  if new.status = 'approved' and new.send_invite and new.calendar_uid is null then
    new.calendar_uid := 'lt-' || new.id::text || '@jforce';
  end if;
  return new;
end
$$;

create trigger lt_requests_guard
  before insert or update on public.lt_requests
  for each row execute function lt_private.requests_guard();

-- ---------- request notifications (after) ----------
create or replace function lt_private.requests_notify()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  p public.lt_people%rowtype;
  r public.lt_requests%rowtype := case when tg_op = 'DELETE' then old else new end;
  v_range text;
  v_bal numeric;
begin
  select * into p from public.lt_people where id = r.person_id;
  v_range := lt_private.date_range_text(r.start_date, r.end_date)
             || case when r.part <> '' then ' (' || r.part || ')' else '' end;

  if tg_op = 'INSERT' then
    if r.status = 'pending' then
      perform lt_private.queue_email(lt_private.admin_emails(),
        p.short_name || ' requested time off: ' || v_range,
        p.name || ' requested ' || v_range || ', ' || r.days || ' day(s).'
          || case when r.note <> '' then E'\nNote: ' || r.note else '' end
          || E'\nOpen the tracker to review the balance check and approve.', r.id);
    elsif r.status = 'approved' then
      if r.leave_type <> 'ooo' then
        perform lt_private.queue_email(jsonb_build_array(p.email),
          'Absence logged: ' || v_range, 'Jamie logged an absence for ' || v_range || '.', r.id);
      end if;
      if r.send_invite then
        insert into public.lt_outbox (kind, request_id, payload) values ('invite', r.id,
          jsonb_build_object('to', lt_private.team_emails(), 'uid', r.calendar_uid,
            'summary', p.short_name || ' out of office', 'start', r.start_date, 'end', r.end_date,
            'part', r.part, 'sequence', 0));
      end if;
    end if;
    return null;
  end if;

  if tg_op = 'DELETE' then
    if old.status = 'approved' and old.calendar_uid is not null then
      insert into public.lt_outbox (kind, request_id, payload) values ('invite_cancel', null,
        jsonb_build_object('to', lt_private.team_emails(), 'uid', old.calendar_uid,
          'summary', p.short_name || ' out of office', 'start', old.start_date, 'end', old.end_date,
          'sequence', extract(epoch from now())::bigint));
    end if;
    return null;
  end if;

  -- UPDATE
  if new.status is distinct from old.status then
    if new.status = 'approved' then
      select x.balance - x.pending into v_bal from lt_private.balance(new.person_id, new.start_date) x;
      perform lt_private.queue_email(jsonb_build_array(p.email), 'Approved: ' || v_range,
        'Jamie approved your time off for ' || v_range || '.'
          || case when lt_private.uses_pto(new.leave_type)
                  then E'\nBalance after this request: ' || round(v_bal, 1) || ' days.' else '' end, new.id);
      if new.send_invite then
        insert into public.lt_outbox (kind, request_id, payload) values ('invite', new.id,
          jsonb_build_object('to', lt_private.team_emails(), 'uid', new.calendar_uid,
            'summary', p.short_name || ' out of office', 'start', new.start_date, 'end', new.end_date,
            'part', new.part, 'sequence', extract(epoch from now())::bigint));
      end if;
    elsif new.status = 'denied' then
      perform lt_private.queue_email(jsonb_build_array(p.email), 'Not approved: ' || v_range,
        'Jamie did not approve your request for ' || v_range || '.'
          || case when new.decision_reason <> '' then E'\n' || new.decision_reason else '' end, new.id);
    elsif new.status in ('cancelled', 'nottaken') and old.status = 'approved' then
      if old.calendar_uid is not null then
        insert into public.lt_outbox (kind, request_id, payload) values ('invite_cancel', new.id,
          jsonb_build_object('to', lt_private.team_emails(), 'uid', old.calendar_uid,
            'summary', p.short_name || ' out of office', 'start', old.start_date, 'end', old.end_date,
            'sequence', extract(epoch from now())::bigint));
      end if;
      if new.status = 'nottaken' then
        perform lt_private.queue_email(jsonb_build_array(p.email), 'Marked not taken: ' || v_range,
          'Jamie marked ' || v_range || ' as not taken. Your balance is restored.', new.id);
      end if;
    elsif new.status = 'cancelled' and old.status = 'pending' then
      perform lt_private.queue_email(lt_private.admin_emails(),
        p.short_name || ' cancelled a request: ' || v_range, p.name || ' cancelled ' || v_range || '.', new.id);
    end if;
  elsif new.status = 'approved'
        and (new.start_date, new.end_date, new.part) is distinct from (old.start_date, old.end_date, old.part) then
    perform lt_private.queue_email(jsonb_build_array(p.email), 'Your entry was updated: ' || v_range,
      'Jamie updated your entry to ' || v_range || '.', new.id);
    if new.calendar_uid is not null then
      insert into public.lt_outbox (kind, request_id, payload) values ('invite', new.id,
        jsonb_build_object('to', lt_private.team_emails(), 'uid', new.calendar_uid,
          'summary', p.short_name || ' out of office', 'start', new.start_date, 'end', new.end_date,
          'part', new.part, 'sequence', extract(epoch from now())::bigint));
    end if;
  end if;
  return null;
end
$$;

create trigger lt_requests_notify
  after insert or update or delete on public.lt_requests
  for each row execute function lt_private.requests_notify();

-- ---------- goals guard and notifications ----------
create or replace function lt_private.goals_guard()
returns trigger language plpgsql security definer set search_path = '' as $$
declare me uuid := lt_private.my_person_id(); adm boolean := lt_private.is_admin() or lt_private.is_system();
begin
  new.updated_at := now();
  if adm then return new; end if;
  if me is null or new.person_id <> me then
    raise exception 'You can only edit your own goals' using errcode = '42501';
  end if;
  if tg_op = 'INSERT' then
    if new.status <> 'draft' then raise exception 'New goals start as drafts'; end if;
  else
    if old.person_id <> me or old.status not in ('draft', 'changes')
       or new.status not in ('draft', 'submitted') then
      raise exception 'This goal is with Jamie or already approved' using errcode = '42501';
    end if;
  end if;
  return new;
end
$$;

create trigger lt_goals_guard
  before insert or update on public.lt_goals
  for each row execute function lt_private.goals_guard();

create or replace function lt_private.goals_notify()
returns trigger language plpgsql security definer set search_path = '' as $$
declare p public.lt_people%rowtype;
begin
  if new.status is not distinct from old.status then return null; end if;
  select * into p from public.lt_people where id = new.person_id;
  if new.status = 'submitted' then
    perform lt_private.queue_email(lt_private.admin_emails(), p.short_name || ' submitted a goal',
      p.name || ' submitted a goal for your approval: ' || new.title);
  elsif new.status = 'approved' then
    perform lt_private.queue_email(jsonb_build_array(p.email), 'Goal approved', 'Jamie approved your goal: ' || new.title);
  elsif new.status = 'changes' then
    perform lt_private.queue_email(jsonb_build_array(p.email), 'Changes requested on a goal',
      'Jamie asked for changes on: ' || new.title || E'\nOpen the tracker to see the comment.');
  end if;
  return null;
end
$$;

create trigger lt_goals_notify
  after update on public.lt_goals
  for each row execute function lt_private.goals_notify();

-- Author stamping for comments, updates, adjustments, invoices, files
create or replace function lt_private.stamp_author()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if tg_table_name = 'lt_invoices' then
    new.uploaded_by := coalesce(lt_private.my_person_id(), new.uploaded_by);
  else
    new.created_by := coalesce(lt_private.my_person_id(), new.created_by);
  end if;
  return new;
end
$$;

create trigger lt_goal_updates_author before insert on public.lt_goal_updates
  for each row execute function lt_private.stamp_author();
create trigger lt_goal_comments_author before insert on public.lt_goal_comments
  for each row execute function lt_private.stamp_author();
create trigger lt_adjustments_author before insert on public.lt_adjustments
  for each row execute function lt_private.stamp_author();
create trigger lt_invoices_author before insert on public.lt_invoices
  for each row execute function lt_private.stamp_author();

create or replace function lt_private.adjustments_notify()
returns trigger language plpgsql security definer set search_path = '' as $$
declare p public.lt_people%rowtype;
begin
  select * into p from public.lt_people where id = new.person_id;
  perform lt_private.queue_email(jsonb_build_array(p.email), 'Your leave balance was adjusted',
    'Jamie adjusted your balance by ' || case when new.days > 0 then '+' else '' end || new.days
      || ' day(s), effective ' || to_char(new.effective_date, 'Mon FMDD, YYYY') || E'.\nReason: ' || new.reason);
  return null;
end
$$;

create trigger lt_adjustments_notify after insert on public.lt_adjustments
  for each row execute function lt_private.adjustments_notify();

create or replace function lt_private.comments_notify()
returns trigger language plpgsql security definer set search_path = '' as $$
declare g public.lt_goals%rowtype; p public.lt_people%rowtype;
begin
  select * into g from public.lt_goals where id = new.goal_id;
  select * into p from public.lt_people where id = g.person_id;
  if new.created_by = g.person_id then
    perform lt_private.queue_email(lt_private.admin_emails(), 'New comment from ' || p.short_name,
      p.short_name || ' commented on: ' || g.title);
  else
    perform lt_private.queue_email(jsonb_build_array(p.email), 'New comment from Jamie', 'Jamie commented on: ' || g.title);
  end if;
  return null;
end
$$;

create trigger lt_goal_comments_notify after insert on public.lt_goal_comments
  for each row execute function lt_private.comments_notify();

-- Keep updated_at fresh on people
create or replace function lt_private.touch()
returns trigger language plpgsql set search_path = '' as $$
begin new.updated_at := now(); return new; end
$$;
create trigger lt_people_touch before update on public.lt_people
  for each row execute function lt_private.touch();

-- Team members can't change their own role, rates or email
create or replace function lt_private.people_guard()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if lt_private.is_admin() or lt_private.is_system() then return coalesce(new, old); end if;
  -- First sign-in (lt_claim_profile): linking your own account to your row by email is the only change allowed
  if tg_op = 'UPDATE' and old.user_id is null and new.user_id = (select auth.uid())
     and lower(new.email) = lower((select auth.jwt()) ->> 'email')
     and (to_jsonb(new) - 'user_id' - 'updated_at') = (to_jsonb(old) - 'user_id' - 'updated_at') then
    return new;
  end if;
  raise exception 'Only Jamie can change the team list' using errcode = '42501';
end
$$;
create trigger lt_people_guard before insert or update or delete on public.lt_people
  for each row execute function lt_private.people_guard();

-- ---------- row-level security ----------
alter table public.lt_people          enable row level security;
alter table public.lt_holidays        enable row level security;
alter table public.lt_extended_breaks enable row level security;
alter table public.lt_blackouts       enable row level security;
alter table public.lt_requests        enable row level security;
alter table public.lt_adjustments     enable row level security;
alter table public.lt_policies        enable row level security;
alter table public.lt_invoices        enable row level security;
alter table public.lt_goal_cycles     enable row level security;
alter table public.lt_goals           enable row level security;
alter table public.lt_goal_updates    enable row level security;
alter table public.lt_goal_comments   enable row level security;
alter table public.lt_goal_files      enable row level security;
alter table public.lt_checkins        enable row level security;
alter table public.lt_outbox          enable row level security;
alter table public.lt_settings        enable row level security;

-- People: your own row in full, Jamie sees and edits everyone. The team list for the
-- calendar comes from lt_team_directory(), which leaves out rates and emails.
create policy lt_people_select on public.lt_people for select to authenticated
  using (user_id = (select auth.uid()) or (select lt_private.is_admin()));
create policy lt_people_admin on public.lt_people for all to authenticated
  using ((select lt_private.is_admin())) with check ((select lt_private.is_admin()));

-- Rules everyone reads, only Jamie writes
create policy lt_holidays_read on public.lt_holidays for select to authenticated using ((select lt_private.is_member()));
create policy lt_holidays_admin on public.lt_holidays for all to authenticated
  using ((select lt_private.is_admin())) with check ((select lt_private.is_admin()));
create policy lt_breaks_read on public.lt_extended_breaks for select to authenticated using ((select lt_private.is_member()));
create policy lt_breaks_admin on public.lt_extended_breaks for all to authenticated
  using ((select lt_private.is_admin())) with check ((select lt_private.is_admin()));
create policy lt_blackouts_read on public.lt_blackouts for select to authenticated using ((select lt_private.is_member()));
create policy lt_blackouts_admin on public.lt_blackouts for all to authenticated
  using ((select lt_private.is_admin())) with check ((select lt_private.is_admin()));
create policy lt_policies_read on public.lt_policies for select to authenticated using ((select lt_private.is_member()));
create policy lt_policies_admin on public.lt_policies for all to authenticated
  using ((select lt_private.is_admin())) with check ((select lt_private.is_admin()));
create policy lt_cycles_read on public.lt_goal_cycles for select to authenticated using ((select lt_private.is_member()));
create policy lt_cycles_admin on public.lt_goal_cycles for all to authenticated
  using ((select lt_private.is_admin())) with check ((select lt_private.is_admin()));
create policy lt_settings_read on public.lt_settings for select to authenticated using ((select lt_private.is_member()));
create policy lt_settings_admin on public.lt_settings for update to authenticated
  using ((select lt_private.is_admin())) with check ((select lt_private.is_admin()));

-- Requests: your own in full (others' dates come from lt_team_calendar), Jamie everything.
-- The guard trigger decides which changes a team member may make.
create policy lt_requests_select on public.lt_requests for select to authenticated
  using (person_id = (select lt_private.my_person_id()) or (select lt_private.is_admin()));
create policy lt_requests_insert on public.lt_requests for insert to authenticated
  with check (person_id = (select lt_private.my_person_id()) or (select lt_private.is_admin()));
create policy lt_requests_update on public.lt_requests for update to authenticated
  using (person_id = (select lt_private.my_person_id()) or (select lt_private.is_admin()))
  with check (person_id = (select lt_private.my_person_id()) or (select lt_private.is_admin()));
create policy lt_requests_delete on public.lt_requests for delete to authenticated
  using ((select lt_private.is_admin()));

-- Adjustments and invoices: you can read your own, only Jamie writes
create policy lt_adjustments_select on public.lt_adjustments for select to authenticated
  using (person_id = (select lt_private.my_person_id()) or (select lt_private.is_admin()));
create policy lt_adjustments_admin on public.lt_adjustments for all to authenticated
  using ((select lt_private.is_admin())) with check ((select lt_private.is_admin()));
create policy lt_invoices_select on public.lt_invoices for select to authenticated
  using (person_id = (select lt_private.my_person_id()) or (select lt_private.is_admin()));
create policy lt_invoices_admin on public.lt_invoices for all to authenticated
  using ((select lt_private.is_admin())) with check ((select lt_private.is_admin()));

-- Goals: visible only to the employee and Jamie
create policy lt_goals_select on public.lt_goals for select to authenticated
  using (person_id = (select lt_private.my_person_id()) or (select lt_private.is_admin()));
create policy lt_goals_insert on public.lt_goals for insert to authenticated
  with check (person_id = (select lt_private.my_person_id()) or (select lt_private.is_admin()));
create policy lt_goals_update on public.lt_goals for update to authenticated
  using (person_id = (select lt_private.my_person_id()) or (select lt_private.is_admin()))
  with check (person_id = (select lt_private.my_person_id()) or (select lt_private.is_admin()));
create policy lt_goals_delete on public.lt_goals for delete to authenticated
  using ((select lt_private.is_admin())
         or (person_id = (select lt_private.my_person_id()) and status = 'draft'));

create policy lt_goal_updates_rw on public.lt_goal_updates for all to authenticated
  using (exists (select 1 from public.lt_goals g where g.id = goal_id
          and (g.person_id = (select lt_private.my_person_id()) or (select lt_private.is_admin()))))
  with check (exists (select 1 from public.lt_goals g where g.id = goal_id
          and (g.person_id = (select lt_private.my_person_id()) or (select lt_private.is_admin()))));
create policy lt_goal_comments_rw on public.lt_goal_comments for all to authenticated
  using (exists (select 1 from public.lt_goals g where g.id = goal_id
          and (g.person_id = (select lt_private.my_person_id()) or (select lt_private.is_admin()))))
  with check (exists (select 1 from public.lt_goals g where g.id = goal_id
          and (g.person_id = (select lt_private.my_person_id()) or (select lt_private.is_admin()))));
create policy lt_goal_files_rw on public.lt_goal_files for all to authenticated
  using (person_id = (select lt_private.my_person_id()) or (select lt_private.is_admin()))
  with check (person_id = (select lt_private.my_person_id()) or (select lt_private.is_admin()));

-- Check-ins: you write yours, Jamie reads and acknowledges
create policy lt_checkins_select on public.lt_checkins for select to authenticated
  using (person_id = (select lt_private.my_person_id()) or (select lt_private.is_admin()));
create policy lt_checkins_insert on public.lt_checkins for insert to authenticated
  with check (person_id = (select lt_private.my_person_id()) and not acknowledged);
create policy lt_checkins_admin on public.lt_checkins for update to authenticated
  using ((select lt_private.is_admin())) with check ((select lt_private.is_admin()));

-- Outbox: Jamie can see what was sent; only the service role writes or sends
create policy lt_outbox_admin_read on public.lt_outbox for select to authenticated
  using ((select lt_private.is_admin()));

-- ---------- grants ----------
revoke all on public.lt_people, public.lt_holidays, public.lt_extended_breaks, public.lt_blackouts,
  public.lt_requests, public.lt_adjustments, public.lt_policies, public.lt_invoices,
  public.lt_goal_cycles, public.lt_goals, public.lt_goal_updates, public.lt_goal_comments,
  public.lt_goal_files, public.lt_checkins, public.lt_outbox, public.lt_settings
  from anon, authenticated;
grant select, insert, update, delete on public.lt_people, public.lt_holidays, public.lt_extended_breaks,
  public.lt_blackouts, public.lt_requests, public.lt_adjustments, public.lt_policies, public.lt_invoices,
  public.lt_goal_cycles, public.lt_goals, public.lt_goal_updates, public.lt_goal_comments,
  public.lt_goal_files, public.lt_checkins
  to authenticated;
grant select, update on public.lt_settings to authenticated;
grant select on public.lt_outbox to authenticated;
grant all on public.lt_people, public.lt_holidays, public.lt_extended_breaks, public.lt_blackouts,
  public.lt_requests, public.lt_adjustments, public.lt_policies, public.lt_invoices,
  public.lt_goal_cycles, public.lt_goals, public.lt_goal_updates, public.lt_goal_comments,
  public.lt_goal_files, public.lt_checkins, public.lt_outbox, public.lt_settings
  to service_role;
grant usage, select on sequence public.lt_outbox_id_seq to service_role;

revoke execute on all functions in schema lt_private from public, anon;
grant execute on all functions in schema lt_private to authenticated, service_role;

revoke execute on function
  public.lt_business_days(date, date),
  public.lt_balance(uuid, date),
  public.lt_preview_request(uuid, date, date, public.lt_leave_type, numeric, uuid),
  public.lt_request_review(uuid),
  public.lt_team_calendar(date, date),
  public.lt_team_directory(),
  public.lt_claim_profile(),
  public.lt_invoice_check(uuid)
  from public, anon;
grant execute on function
  public.lt_business_days(date, date),
  public.lt_balance(uuid, date),
  public.lt_preview_request(uuid, date, date, public.lt_leave_type, numeric, uuid),
  public.lt_request_review(uuid),
  public.lt_team_calendar(date, date),
  public.lt_team_directory(),
  public.lt_claim_profile(),
  public.lt_invoice_check(uuid)
  to authenticated, service_role;

commit;
