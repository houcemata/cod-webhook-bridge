#!/usr/bin/env bash
# Applies base.sql + the migration to a throwaway local database and runs test.sql.
# Needs a LOCAL Postgres (PGHOST/PGPORT). Never point this at the live project.
set -euo pipefail
cd "$(dirname "$0")"
: "${PGHOST:=/tmp}" "${PGPORT:=54329}" "${PGUSER:=postgres}"; export PGHOST PGPORT PGUSER
DB=${TEST_DB:-arco_stock_test}
psql -qX -v ON_ERROR_STOP=1 -c "drop database if exists $DB" -c "create database $DB" 2>/dev/null
psql -qX -v ON_ERROR_STOP=1 -d "$DB" -f base.sql
psql -qX -v ON_ERROR_STOP=1 -d "$DB" -f ../../supabase-stock-finance.sql
out=$(psql -qX -o /dev/null -v ON_ERROR_STOP=1 -d "$DB" -f test.sql 2>&1) || { echo "$out" | grep -v '^NOTICE:  ok' ; echo "$out" | grep -c 'ok - ' | sed 's/^/passed before failure: /'; exit 1; }
echo "$out" | sed -n 's/.*NOTICE:  //p'
echo "passed: $(echo "$out" | grep -c 'ok - ')"
