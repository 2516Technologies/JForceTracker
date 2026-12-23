-- J Force Leave and Goals Tracker: tables
-- Every object is prefixed lt_ so it can live in the existing JForce Supabase
-- project next to CEOnyx without touching CEOnyx tables.
-- Not yet applied to any live project.

begin;

-- ---------- enums ----------
create type public.lt_role as enum ('admin', 'employee');
create type public.lt_accrual_mode as enum ('monthly', 'bank');
create type public.lt_leave_type as enum (
  'planned',    -- vacation or personal (PTO)
  'floating',   -- floating holiday (PTO bucket)
  'sick',       -- sick day (counts as PTO, no separate sick bucket)
  'unplanned',  -- same-day absence (PTO)
  'unpaid',     -- unpaid leave (not PTO, not billed)
  'extended',   -- the extra day next to a holiday weekend (not PTO)
  'ooo'         -- Jamie out of office (not PTO)
);
create type public.lt_request_status as enum (
  'pending', 'approved', 'denied', 'cancelled', 'nottaken'
);
create type public.lt_goal_status as enum (
  'draft', 'submitted', 'changes', 'approved'
);

-- ---------- people ----------
create table public.lt_people (
  id                 uuid primary key default gen_random_uuid(),
  user_id            uuid unique references auth.users (id) on delete set null,
  email              text not null unique,
  name               text not null,
  short_name         text not null,
  role               public.lt_role not null default 'employee',
  title              text,
  worker_type        text,                       -- "Direct hire, part time", "1099, annual bank"
  accrual_mode       public.lt_accrual_mode not null default 'monthly',
  per_month          numeric(6,3) not null default 0,   -- days earned per month (monthly mode)
  bank_days          numeric(6,2) not null default 0,   -- days granted each Jan 1 (bank mode)
  accrual_start      date,                        -- first day accrual counts
  usable_from        date,                        -- PTO usable from (90-day rule)
  hours_per_day      numeric(4,2) not null default 8,
  floating_days      numeric(4,2) not null default 0,   -- floating holidays per year
  carryover_cap      numeric(5,2) not null default 0,
  service_step_days  numeric(4,2) not null default 0,   -- extra days per completed year of service
  service_max_annual numeric(5,2),                -- annual ceiling including service steps
  color              text,
  active             boolean not null default true,
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  constraint lt_people_mode_ck check (
    (accrual_mode = 'monthly' and accrual_start is not null) or accrual_mode = 'bank'
  )
);

-- ---------- calendar rules ----------
create table public.lt_holidays (
  id         uuid primary key default gen_random_uuid(),
  day        date not null unique,
  label      text not null,
  created_at timestamptz not null default now()
);

-- Holiday weekends that grant one extra paid day, before or after (the person picks)
create table public.lt_extended_breaks (
  id           uuid primary key default gen_random_uuid(),
  label        text not null,
  holiday_date date not null,
  created_at   timestamptz not null default now()
);

create table public.lt_blackouts (
  id         uuid primary key default gen_random_uuid(),
  kind       text not null check (kind in ('month', 'range')),
  month      smallint check (month between 1 and 12),  -- 1 = January
  start_date date,
  end_date   date,
  label      text not null,
  created_at timestamptz not null default now(),
  constraint lt_blackouts_shape_ck check (
    (kind = 'month' and month is not null and start_date is null and end_date is null)
    or (kind = 'range' and month is null and start_date is not null and end_date >= start_date)
  )
);

-- ---------- requests (every absence: requested, logged or Jamie's OOO) ----------
create table public.lt_requests (
  id                uuid primary key default gen_random_uuid(),
  person_id         uuid not null references public.lt_people (id) on delete cascade,
  start_date        date not null,
  end_date          date not null,
  leave_type        public.lt_leave_type not null,
  days              numeric(5,2) not null check (days >= 0),
  part              text not null default '',     -- 'AM', 'PM', '4 hrs', 'first day PM only'...
  status            public.lt_request_status not null default 'pending',
  send_invite       boolean not null default false,
  note              text not null default '',
  break_id          uuid references public.lt_extended_breaks (id) on delete set null,
  decision_reason   text not null default '',
  decided_by        uuid references public.lt_people (id),
  decided_at        timestamptz,
  created_by        uuid references public.lt_people (id),
  calendar_uid      text,                         -- iCalendar UID of the invite sent
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now(),
  constraint lt_requests_dates_ck check (end_date >= start_date)
);
create index lt_requests_person_idx on public.lt_requests (person_id, start_date);
create index lt_requests_dates_idx on public.lt_requests (start_date, end_date);

-- Manual balance corrections ("ledger lines")
create table public.lt_adjustments (
  id             uuid primary key default gen_random_uuid(),
  person_id      uuid not null references public.lt_people (id) on delete cascade,
  days           numeric(5,2) not null check (days <> 0),
  effective_date date not null,
  reason         text not null check (length(trim(reason)) > 0),
  created_by     uuid references public.lt_people (id),
  created_at     timestamptz not null default now()
);
create index lt_adjustments_person_idx on public.lt_adjustments (person_id, effective_date);

-- ---------- policy library and invoices ----------
create table public.lt_policies (
  id            uuid primary key default gen_random_uuid(),
  title         text not null,
  effective_on  date,
  revised_on    date,
  storage_path  text,                              -- object in bucket lt-policies
  is_current    boolean not null default false,
  created_at    timestamptz not null default now()
);
create unique index lt_policies_one_current on public.lt_policies (is_current) where is_current;

-- Monthly invoices, used to check that leave matches time worked
create table public.lt_invoices (
  id            uuid primary key default gen_random_uuid(),
  person_id     uuid not null references public.lt_people (id) on delete cascade,
  period_month  date not null check (extract(day from period_month) = 1),
  amount        numeric(10,2),
  hours_billed  numeric(6,2),
  days_billed   numeric(5,2),
  storage_path  text,                              -- object in bucket lt-invoices
  note          text not null default '',
  uploaded_by   uuid references public.lt_people (id),
  created_at    timestamptz not null default now(),
  unique (person_id, period_month)
);

-- ---------- goals ----------
create table public.lt_goal_cycles (
  year           int primary key,
  goals_due      date not null,
  checkin_opens  date not null,
  checkin_closes date not null
);

create table public.lt_goals (
  id           uuid primary key default gen_random_uuid(),
  person_id    uuid not null references public.lt_people (id) on delete cascade,
  cycle_year   int not null references public.lt_goal_cycles (year),
  title        text not null check (length(trim(title)) > 0),
  description  text not null default '',
  measure      text not null default '',
  target_date  date,
  status       public.lt_goal_status not null default 'draft',
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);
create index lt_goals_person_idx on public.lt_goals (person_id, cycle_year);

create table public.lt_goal_updates (
  id         uuid primary key default gen_random_uuid(),
  goal_id    uuid not null references public.lt_goals (id) on delete cascade,
  status     text not null default 'On track',
  body       text not null check (length(trim(body)) > 0),
  created_by uuid references public.lt_people (id),
  created_at timestamptz not null default now()
);

create table public.lt_goal_comments (
  id         uuid primary key default gen_random_uuid(),
  goal_id    uuid not null references public.lt_goals (id) on delete cascade,
  body       text not null check (length(trim(body)) > 0),
  created_by uuid references public.lt_people (id),
  created_at timestamptz not null default now()
);

create table public.lt_goal_files (
  id           uuid primary key default gen_random_uuid(),
  person_id    uuid not null references public.lt_people (id) on delete cascade,
  file_name    text not null,
  storage_path text not null,                     -- object in bucket lt-goal-files
  created_at   timestamptz not null default now()
);

create table public.lt_checkins (
  id           uuid primary key default gen_random_uuid(),
  person_id    uuid not null references public.lt_people (id) on delete cascade,
  cycle_year   int not null references public.lt_goal_cycles (year),
  body         text not null check (length(trim(body)) > 0),
  acknowledged boolean not null default false,
  created_at   timestamptz not null default now(),
  unique (person_id, cycle_year)
);

-- ---------- notifications outbox (emails and calendar invites) ----------
-- Rows are written by triggers and sent by the leave-notify edge function.
create table public.lt_outbox (
  id           bigint generated always as identity primary key,
  kind         text not null check (kind in ('email', 'invite', 'invite_cancel')),
  request_id   uuid references public.lt_requests (id) on delete set null,
  payload      jsonb not null,
  status       text not null default 'queued' check (status in ('queued', 'sent', 'failed')),
  attempts     int not null default 0,
  last_error   text,
  created_at   timestamptz not null default now(),
  sent_at      timestamptz
);
create index lt_outbox_queued_idx on public.lt_outbox (created_at) where status = 'queued';

-- One-row settings table
create table public.lt_settings (
  id            boolean primary key default true check (id),
  company_name  text not null default 'J Force',
  app_url       text,                             -- where the tracker is hosted
  email_from    text,                             -- verified Resend sender
  time_zone     text not null default 'America/New_York',
  default_theme text not null default 'white:jforce'
);
insert into public.lt_settings (id) values (true);

commit;
