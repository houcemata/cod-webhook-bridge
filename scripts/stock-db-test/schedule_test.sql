-- Behaviour tests for supabase-debt-schedule.sql. Run with scripts/stock-db-test/run.sh (local Postgres only).
\set ON_ERROR_STOP 1
\set QUIET 1
create schema test;
grant usage on schema test to anon, authenticated;
create function test.ok(cond boolean, name text) returns void language plpgsql as $$
begin
  if cond is distinct from true then raise exception 'FAIL - %', name; end if;
  raise notice 'ok - %', name;
end $$;
create function test.raises(stmt text, name text, want_state text default null) returns void language plpgsql as $$
begin
  execute stmt;
  raise exception 'FAIL - % (no error)', name;
exception when others then
  if sqlerrm like 'FAIL - %' then raise; end if;
  if want_state is not null and sqlstate <> want_state then raise exception 'FAIL - % (got % %)', name, sqlstate, sqlerrm; end if;
  raise notice 'ok - % (%)', name, sqlerrm;
end $$;
create function test.nd(s text, w int, a date, t date) returns date language sql as $$ select public.debt_next_due(s, w, a, t) $$;
create function test.row(n text, t date) returns record language sql as $$
  select (d.next_due_date, d.days_until, d.bucket) from public.debts_due(t) d where lower(d.name) = lower(n) $$;
grant execute on all functions in schema test to anon, authenticated;

-- 0 the migration touched no money
do $$ begin
  perform test.ok((select count(*) from public.debt_ledger) = 0, 'migration wrote no debt_ledger rows (no openings, no accruals)');
  perform test.ok((select string_agg(name || ':' || coalesce(pay_schedule, '-') || ':' || coalesce(pay_weekday::text, '-') || ':' || coalesce(pay_anchor::text, '-'), ',' order by id) from public.debt_creditors)
    = 'Wail:weekly:4:-,Jouda:weekly:4:-,Print:biweekly:-:2026-12-17,Autocollant:-:-:-,Confirmatrice:month_end:-:-,Investor:month_end:-:-,Page:month_end:-:-', 'schedules: Wail/Jouda Thursday, Print biweekly from 17 Dec, Confirmatrice/Investor/Page month end');
  perform test.ok(not (select proposal from public.money_categories where key = 'investor payment'), 'investor payment no longer proposed');
end $$;

-- 1 weekly on Thursday
do $$ begin
  perform test.ok(test.nd('weekly', 4, null, '2026-12-17') = '2026-12-17', 'weekly: on Thursday it is due today');
  perform test.ok(test.nd('weekly', 4, null, '2026-12-15') = '2026-12-17', 'weekly: Tuesday -> this Thursday');
  perform test.ok(test.nd('weekly', 4, null, '2026-12-18') = '2026-12-24', 'weekly: Friday -> next Thursday');
  perform test.ok(test.nd('weekly', 4, null, '2026-12-20') = '2026-12-24', 'weekly: Sunday (ISO 7) -> Thursday');
end $$;

-- 2 biweekly parity from 17 Dec
do $$ begin
  perform test.ok(test.nd('biweekly', null, '2026-12-17', '2026-12-17') = '2026-12-17', 'biweekly: anchor day is due today');
  perform test.ok(test.nd('biweekly', null, '2026-12-17', '2026-12-15') = '2026-12-17', 'biweekly: before the anchor -> the anchor');
  perform test.ok(test.nd('biweekly', null, '2026-12-17', '2026-12-18') = '2026-12-31', 'biweekly: day after -> 31 Dec');
  perform test.ok(test.nd('biweekly', null, '2026-12-17', '2026-12-24') = '2026-12-31', 'biweekly: off-parity Thursday 24 Dec is not a pay day');
  perform test.ok(test.nd('biweekly', null, '2026-12-17', '2026-12-31') = '2026-12-31', 'biweekly: 31 Dec is due today');
  perform test.ok(test.nd('biweekly', null, '2026-12-17', '2027-01-01') = '2027-01-14', 'biweekly: next one 14 Jan 2027');
  perform test.ok(test.nd('biweekly', null, '2026-12-17', '2026-12-03') = '2026-12-03', 'biweekly: parity holds before the anchor (3 Dec)');
end $$;

-- 3 month end
do $$ begin
  perform test.ok(test.nd('month_end', null, null, '2026-12-15') = '2026-12-31', 'month end: mid-December -> 31 Dec');
  perform test.ok(test.nd('month_end', null, null, '2026-12-31') = '2026-12-31', 'month end: 31 Dec is due today');
  perform test.ok(test.nd('month_end', null, null, '2027-01-01') = '2027-01-31', 'month end: 1 Jan -> 31 Jan');
  perform test.ok(test.nd('month_end', null, null, '2027-02-10') = '2027-02-28', 'month end: February 2027 -> 28 Feb');
  perform test.ok(test.nd('month_end', null, null, '2028-02-10') = '2028-02-29', 'month end: leap February 2028 -> 29 Feb');
  perform test.ok(test.nd(null, null, null, '2026-12-15') is null, 'no schedule -> no date');
end $$;

reset role;
update public.ws_settings set confirmatrice_accrue_after = '2100-01-01';  -- no CRM rows here; keep balances fixed
set role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000a001","role":"authenticated"}', false);
select public.set_opening_balance('Wail', 37410, '2026-12-15');
select public.set_opening_balance('Print', 184000, '2026-12-15');
select public.set_opening_balance('Confirmatrice', 99600, '2026-12-15');

-- 4 debts_due rows + buckets
do $$ declare r record; begin
  perform test.ok((select string_agg(name || ':' || bucket || ':' || days_until, ',' order by name) from public.debts_due('2026-12-15'))
    = 'Confirmatrice:later:16,Investor:later:16,Jouda:due:2,Page:later:16,Print:due:2,Wail:due:2', 'on 15 Dec: Wail, Jouda, Print due Thursday; month-end creditors later');
  perform test.ok((select balance from public.debts_due('2026-12-15') where name = 'Print') = 184000 and (select balance from public.debts_due('2026-12-15') where name = 'Wail') = 37410, 'balances come straight from debt_balances');
  perform test.ok(not exists (select 1 from public.debts_due('2026-12-15') where name = 'Autocollant'), 'Autocollant hidden at 0');
  perform test.ok((select string_agg(name, ',' order by name) from public.debts_due('2026-12-17') where days_until = 0) = 'Jouda,Print,Wail', 'on 17 Dec three creditors are due today');
  r := test.row('Print', '2026-12-24');   perform test.ok(r = row('2026-12-31'::date, 7, 'due'::text), 'boundary: 7 days away is due (Print on 24 Dec)');
  r := test.row('Print', '2026-12-23');   perform test.ok(r = row('2026-12-31'::date, 8, 'later'::text), 'boundary: 8 days away is later (Print on 23 Dec)');
  r := test.row('Confirmatrice', '2026-12-24'); perform test.ok(r = row('2026-12-31'::date, 7, 'due'::text), 'month end 7 days away is due');
  r := test.row('Investor', '2026-12-23'); perform test.ok(r = row('2026-12-31'::date, 8, 'later'::text), 'month end 8 days away is later');
  r := test.row('Investor', '2027-02-21'); perform test.ok(r = row('2027-02-28'::date, 7, 'due'::text), 'February month end 7 days away is due');
  perform test.ok((select (array_agg(bucket))[1:4] from public.debts_due('2026-12-15')) = '{due,due,due,later}', 'due rows come first');
  perform test.ok((select count(*) from public.debts_due()) = 6, 'default date is today in Algiers');
end $$;
select public.set_opening_balance('Autocollant', 21000, '2026-12-15');
do $$ begin
  perform test.ok((select bucket = 'later' and next_due_date is null and balance = 21000 from public.debts_due('2026-12-15') where name = 'Autocollant'), 'Autocollant shows under later (no set day) once it is owed');
end $$;

-- 5 safety
select test.raises($$update public.debt_creditors set pay_schedule = 'weekly' where name = 'Page'$$, 'weekly needs a weekday', '23514');
select test.raises($$update public.debt_creditors set pay_schedule = 'biweekly', pay_weekday = 4 where name = 'Page'$$, 'biweekly takes an anchor, not a weekday', '23514');
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000b002","role":"authenticated"}', false);
select test.raises($$select * from public.debts_due()$$, 'operator cannot read the split', '42501');
reset role;
set role anon;
select test.raises($$select * from public.debts_due()$$, 'anon cannot call debts_due', '42501');
reset role;
