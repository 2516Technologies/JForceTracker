-- Reference data for the leave tracker: company holidays, holiday-weekend extra days,
-- blackouts and the 2027 goal cycle. Copied from the prototype (index.html seed()).
-- Team members and their 2026 leave history are loaded separately and are not kept in this repo.

begin;

insert into public.lt_holidays (day, label) values
  ('2026-11-26', 'Thanksgiving'),
  ('2026-12-24', 'Christmas Eve'),
  ('2026-12-25', 'Christmas Day'),
  ('2026-12-26', 'Day after Christmas'),
  ('2026-12-31', 'New Year''s Eve'),
  ('2027-01-01', 'New Year''s Day'),
  ('2027-05-31', 'Memorial Day'),
  ('2027-07-02', 'Independence Day weekend (Fri)'),
  ('2027-07-04', 'Independence Day (Sunday)'),
  ('2027-07-05', 'Independence Day observed (Mon)'),
  ('2027-09-06', 'Labor Day'),
  ('2027-11-25', 'Thanksgiving'),
  ('2027-12-24', 'Christmas Eve'),
  ('2027-12-25', 'Christmas Day'),
  ('2027-12-26', 'Day after Christmas'),
  ('2027-12-31', 'New Year''s Eve')
on conflict (day) do nothing;

insert into public.lt_extended_breaks (label, holiday_date) values
  ('Memorial Day weekend', '2027-05-31'),
  ('Labor Day weekend', '2027-09-06'),
  ('Thanksgiving weekend', '2027-11-25');

insert into public.lt_blackouts (kind, month, label) values
  ('month', 6, 'June: YPO annual renewals and year-end chapter activities'),
  ('month', 9, 'September: YPO chapter kick-off and Q1 board meetings');

insert into public.lt_goal_cycles (year, goals_due, checkin_opens, checkin_closes)
values (2027, '2027-01-31', '2027-07-01', '2027-07-31')
on conflict (year) do nothing;

insert into public.lt_policies (title, effective_on, revised_on, storage_path, is_current)
values ('Leave Policy for Philippines-Based Team Members', '2026-02-10', '2026-04-13',
        'J_Force_LLC_Leave_Policy_2026_APR_13.pdf', true);

commit;
