# Leave tracker backend (Supabase)

Status: built and tested on a local Postgres copy. **Not applied to any live Supabase project yet.**

## What's here

| Path | What it does |
| --- | --- |
| `supabase/migrations/…_lt_schema.sql` | Tables: people and accrual rules, holidays, holiday-weekend extra days, blackouts, requests, balance adjustments, policy library, invoices, goals (updates, comments, files, check-ins), notification outbox, settings |
| `supabase/migrations/…_lt_logic.sql` | Leave engine (business days, balances, carryover, service-year steps, request flags), invoice check, team calendar, sign-in linking, guards on who can change what, email and invite queueing, row-level security, grants |
| `supabase/migrations/…_lt_storage.sql` | Private buckets for policies, invoices and goal files, with access rules |
| `supabase/seed/reference_data.sql` | Holidays, extra-day breaks, June and September blackouts, 2027 goal cycle |
| `supabase/functions/leave-notify/` | Edge function that sends queued emails and calendar invites through Resend (invites are .ics attachments, so no Google admin setup) |
| `src/lt-data.js` | Browser data layer that returns state in the prototype's `S` shape, plus one call per screen action |
| `tests/` | Local test harness: access rules and request flow, parity with the prototype's engine, invite format |

Everything is prefixed `lt_` so it can share the JForce Supabase project with CEOnyx without touching CEOnyx tables. An account that exists for CEOnyx but is not on the team list sees nothing (tested).

## How the rules map to Jamie's asks

1. **Own login and balance:** magic-link sign-in; `lt_claim_profile()` links the account to the team row with the same email. Each person reads only their own balance, requests, adjustments, invoices and goals. Jamie (role `admin`) reads and changes everything.
2. **Invoices checked against time worked:** Jamie uploads an invoice per person per month; `lt_invoice_check()` compares billed days (or hours ÷ hours per day) with workdays less approved unpaid leave.
3. **Policies on the backend:** accrual rates, usable-from dates, carryover caps, floating holidays, holidays, extra days and blackouts are rows Jamie edits; balances recalculate from them. Policy PDFs live in a private bucket.
4. **Request → approval → calendar invite:** team members can only file pending requests for themselves and cancel their own pending or upcoming ones. Approval queues an out-of-office invite to the whole team; cancel, not-taken and delete queue a withdrawal. A flagged request can't be approved without a reason.
5. **Blackouts:** month-wide (June, September) and date ranges; any request touching one is flagged.

Also: everyone can see when everyone is off (`lt_team_calendar`), but others' entries show only as "out", with no type or note.

## Tests (local only)

```
# with a local Postgres you own (never Supabase):
PGHOST=… PGPORT=… PGUSER=… ./tests/run.sh
```

Last run: all access and flow checks pass, 174 of 174 balance and flag checks match the prototype engine, invite tests pass.

## Going live (Mark's steps)

1. Pick the Supabase project (the JForce project is the natural home; the free plan's two project slots are in use).
2. Apply the three migrations, then `reference_data.sql`, then the private team-and-history file kept outside this repo.
3. Auth: turn on email magic links; set Site URL and redirect URLs to where the tracker is hosted.
4. Resend: verify the sending domain, then set function secrets `RESEND_API_KEY`, `LT_EMAIL_FROM`, `LT_CRON_SECRET` (try `LT_DRY_RUN=true` first).
5. Deploy `leave-notify` and schedule it (Supabase Cron every 5 minutes, sending the `x-lt-secret` header).
6. Wire `src/lt-data.js` into `index.html` (replace `load()`/`save()` and the action handlers), remove the sample data and the "Viewing as" switcher, and host the page.
7. Send Jamie and the team their sign-in invitations.

## Open questions

- Gail's part-time accrual: does she get the +1 day per year of service, prorated? (Set to none for now.)
- Ace's 2026 overdraft carries into 2027 as a negative opening balance. Gail's 2026 history also ends below zero. Confirm that's how Jamie wants it shown.
- Dates of YPO chapter events, trainings and Jamie's travel to load as blackouts.
- Who gets out-of-office invites: the whole team (current setting) or only Jamie?
- Sending address for the emails (needs a domain verified in Resend).
- Day boundaries use the server date (UTC); the team is in the Philippines and Jamie in the US.
