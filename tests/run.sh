#!/usr/bin/env bash
# Runs the migrations and tests on a throwaway local Postgres database.
# Needs PGHOST/PGPORT/PGUSER pointing at a local server you own. Never point it at Supabase.
set -euo pipefail
cd "$(dirname "$0")/.."
DB=${LT_TEST_DB:-lt_test}
dropdb --if-exists "$DB" >/dev/null 2>&1 || true
createdb "$DB"
for f in tests/supabase_stub.sql supabase/migrations/*.sql supabase/seed/reference_data.sql; do
  psql -q -v ON_ERROR_STOP=1 -d "$DB" -f "$f"
done
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f tests/access_and_flow.sql
node tests/parity.mjs "$DB"
node tests/ics.test.mjs
