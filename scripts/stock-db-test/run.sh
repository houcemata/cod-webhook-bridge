#!/usr/bin/env bash
# Applies base.sql + both migrations to throwaway local databases and runs the test files.
# Needs a LOCAL Postgres (PGHOST/PGPORT). Never point this at the live project.
set -euo pipefail
cd "$(dirname "$0")"
: "${PGHOST:=/tmp}" "${PGPORT:=54329}" "${PGUSER:=postgres}"; export PGHOST PGPORT PGUSER
total=0
for t in ${TESTS:-test.sql money_test.sql schedule_test.sql}; do
  DB=arco_test_${t%.sql}
  psql -qX -v ON_ERROR_STOP=1 -c "drop database if exists $DB" -c "create database $DB" 2>/dev/null
  psql -qX -v ON_ERROR_STOP=1 -d "$DB" -f base.sql 2>/dev/null
  psql -qX -v ON_ERROR_STOP=1 -d "$DB" -f ../../supabase-stock-finance.sql
  psql -qX -v ON_ERROR_STOP=1 -d "$DB" -f ../../supabase-money.sql
  psql -qX -v ON_ERROR_STOP=1 -d "$DB" -f ../../supabase-debt-schedule.sql
  psql -qX -v ON_ERROR_STOP=1 -d "$DB" -f ../../supabase-noest-pipeline.sql
  out=$(psql -qX -o /dev/null -v ON_ERROR_STOP=1 -d "$DB" -f "$t" 2>&1) || { echo "$out" | grep -v '^NOTICE:  ok' ; echo "$out" | grep -c 'ok - ' | sed "s/^/$t passed before failure: /"; exit 1; }
  echo "$out" | sed -n 's/.*NOTICE:  //p'
  c=$(echo "$out" | grep -c 'ok - '); total=$((total + c)); echo "$t passed: $c"
done
echo "passed: $total"
