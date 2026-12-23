# J Force Leave and Goals Tracker

Clickable prototype for J Force LLC: PTO balances, leave requests and approvals, team calendar, annual goals, and the leave policy library.

- Single self-contained file: `index.html` (no build step).
- Sample data from the 2026 leave summaries. Edits save in the visitor's browser only (localStorage).
- Production plan: Bolt front end, Supabase (auth, Postgres with row-level security, storage), Google Calendar invites, Resend email.

## Backend

The Supabase backend (database, leave engine, access rules, email and calendar invites) is on the `supabase-backend` branch. See `docs/BACKEND.md`. It is tested locally and not yet applied to a live project.
