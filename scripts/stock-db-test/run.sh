#!/usr/bin/env bash
# Applies base.sql + both migrations to throwaway local databases and runs the test files.
# Needs a LOCAL Postgres (PGHOST/PGPORT). Never point this at the live project.
set -euo pipefail
cd "$(dirname "$0")"
: "${PGHOST:=/tmp}" "${PGPORT:=54329}" "${PGUSER:=postgres}"; export PGHOST PGPORT PGUSER
total=0
for t in ${TESTS:-test.sql money_test.sql schedule_test.sql page_test.sql cash_test.sql}; do
  DB=arco_test_${t%.sql}
  psql -qX -v ON_ERROR_STOP=1 -c "drop database if exists $DB" -c "create database $DB" 2>/dev/null
  psql -qX -v ON_ERROR_STOP=1 -d "$DB" -f base.sql 2>/dev/null
  psql -qX -v ON_ERROR_STOP=1 -d "$DB" -f ../../supabase-stock-finance.sql
  psql -qX -v ON_ERROR_STOP=1 -d "$DB" -f ../../supabase-money.sql
  psql -qX -v ON_ERROR_STOP=1 -d "$DB" -f ../../supabase-debt-schedule.sql
  psql -qX -v ON_ERROR_STOP=1 -d "$DB" -f ../../supabase-noest-pipeline.sql
  psql -qX -v ON_ERROR_STOP=1 -d "$DB" -f ../../supabase-page-pay.sql
  psql -qX -v ON_ERROR_STOP=1 -d "$DB" -f ../../supabase-profit-delivered.sql
  psql -qX -v ON_ERROR_STOP=1 -d "$DB" -f ../../supabase-cash-in-hand.sql
  out=$(psql -qX -o /dev/null -v ON_ERROR_STOP=1 -d "$DB" -f "$t" 2>&1) || { echo "$out" | grep -v '^NOTICE:  ok' ; echo "$out" | grep -c 'ok - ' | sed "s/^/$t passed before failure: /"; exit 1; }
  echo "$out" | sed -n 's/.*NOTICE:  //p'
  c=$(echo "$out" | grep -c 'ok - '); total=$((total + c)); echo "$t passed: $c"
done
# the page-pay guard: a page payment already counted in profit must block supabase-page-pay.sql
DB=arco_test_page_guard
psql -qX -v ON_ERROR_STOP=1 -c "drop database if exists $DB" -c "create database $DB" 2>/dev/null
psql -qX -v ON_ERROR_STOP=1 -d "$DB" -f base.sql 2>/dev/null
for m in stock-finance money debt-schedule noest-pipeline; do psql -qX -v ON_ERROR_STOP=1 -d "$DB" -f ../../supabase-$m.sql; done
psql -qX -v ON_ERROR_STOP=1 -d "$DB" -c "insert into public.business_transactions (date, category, kind, amount, bucket, person, booked_at) values ('2026-12-10', 'employees payment', 'expense', 5000, 'other', 'page', now())"
if out=$(psql -qX -v ON_ERROR_STOP=1 -d "$DB" -f ../../supabase-page-pay.sql 2>&1); then echo "FAIL - page-pay guard did not stop the migration"; exit 1; fi
echo "$out" | grep -q 'void and re-log them first' && psql -qX -At -d "$DB" -c "select count(*) from information_schema.columns where table_name = 'ws_settings' and column_name = 'page_monthly_pay'" | grep -qx 0   || { echo "FAIL - page-pay guard: $out"; exit 1; }
echo "ok - page-pay guard: an old profit-counted page payment stops the migration and nothing changes"; total=$((total + 1))
echo "passed: $total"
