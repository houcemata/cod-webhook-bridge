-- Behaviour tests for supabase-page-pay.sql. Run with scripts/stock-db-test/run.sh (local Postgres only).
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
create function test.acc(t date) returns text language sql as $$
  select coalesce(string_agg(day || '=' || amount::int, ',' order by day), '') from public.page_accruals(t) $$;
create function test.bal(n text) returns numeric language sql as $$ select balance from public.debt_balances where lower(name) = lower(n) $$;
grant execute on all functions in schema test to anon, authenticated;

-- 0 the migration wrote nothing
do $$ begin
  perform test.ok((select count(*) from public.debt_ledger) = 0 and (select count(*) from public.business_transactions) = 0, 'migration wrote no ledger or money rows');
  perform test.ok((select page_monthly_pay = 20000 and page_pay_from = '2026-12-01' from public.ws_settings where id), 'defaults: 20,000 DA a month from December 2026');
end $$;

set role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000a001","role":"authenticated"}', false);

-- 1 when the accrual lands
do $$ begin
  perform test.ok(test.acc('2026-12-30') = '', 'nothing owed before the month ends (30 Dec)');
  perform test.ok(test.acc('2026-12-31') = '2026-12-31=20000', 'full 20,000 lands on 31 Dec, the pay day');
  perform test.ok(test.acc('2027-02-27') = '2026-12-31=20000,2027-01-31=20000', 'one per month: Dec + Jan by 27 Feb');
  perform test.ok(test.acc('2027-02-28') = '2026-12-31=20000,2027-01-31=20000,2027-02-28=20000', 'February lands on the 28th (2027)');
  perform test.ok((select max(day) from public.page_accruals('2028-02-29')) = '2028-02-29', 'leap February lands on the 29th (2028)');
  perform test.ok(test.acc('2026-11-30') = '', 'nothing before page_pay_from');
end $$;

-- 2 profit counts the same amount on the same day
do $$ declare a record; b record; begin
  select * into a from public.profit_by_day('2026-12-30', '2026-12-30');
  perform test.ok(a.page = 0, 'profit: no page cost before month end');
  -- profit_by_day never counts a day that has not arrived, so check a past month-end
  reset role; update public.ws_settings set page_pay_from = date_trunc('month', public.money_today() - interval '1 month')::date where id; set role authenticated;
  select * into b from public.profit_by_day((date_trunc('month', public.money_today()) - interval '1 day')::date, (date_trunc('month', public.money_today()) - interval '1 day')::date);
  perform test.ok(b.page = 20000 and b.money_out = b.expenses + b.production + b.confirmatrice + 20000, 'profit: page cost on the month''s last day, inside money_out');
  perform test.ok((select sum(page) from public.profit_by_day((date_trunc('month', public.money_today()) - interval '1 month')::date, public.money_today())) = 20000, 'profit: counted once per month, not spread');
  perform test.ok(test.bal('Page') = 20000 + case when public.money_today() = (date_trunc('month', public.money_today()) + interval '1 month' - interval '1 day')::date then 20000 else 0 end, 'debt: Page owed the arrived months (debt and profit agree)');
  perform test.ok((select page from public.profit_by_day(public.money_today() + 40, public.money_today() + 40)) = 0, 'profit: a future month end is not counted yet');
end $$;

-- 3 paying Page pays down her debt and leaves profit
do $$ declare r jsonb; d date := public.money_today(); b0 numeric := test.bal('Page'); begin
  r := public.log_transaction(d, 'employees payment', 15000, 'december', 'page');
  perform test.ok(r->'transaction'->>'bucket' is null and (r->'debt'->>'balance')::numeric = b0 - 15000, 'page pay: debt payment, not in profit');
  perform test.ok(coalesce((select amount from public.daily_expenses where date = d and category = 'other'), 0) = 0, 'page pay: no "other" profit cost (no double count)');
  perform test.ok((select count(*) from public.debt_ledger l join public.debt_creditors c on c.id = l.creditor_id where c.name = 'Page' and l.entry_type = 'payment') = 1, 'page pay: one ledger payment');
  perform public.void_transaction((r->'transaction'->>'id')::bigint, 'test');
  perform test.ok(test.bal('Page') = b0, 'void removes the page payment');
  r := public.log_transaction(d, 'employees payment', 1000, null, 'zizou');
  perform test.ok(r->'transaction'->>'bucket' = 'other' and r->'debt' = 'null'::jsonb, 'zizou pay: still profit other, no debt');
end $$;

-- 4 set_page_pay
do $$ declare r jsonb; begin
  r := public.set_page_pay(25000, '2027-01-17');
  perform test.ok((r->>'page_monthly_pay')::numeric = 25000 and r->>'page_pay_from' = '2027-01-01', 'set_page_pay: amount + start month (any day -> 1st)');
  perform test.ok(test.acc('2027-02-28') = '2027-01-31=25000,2027-02-28=25000', 'new amount and start apply');
  r := public.set_page_pay(30000);
  perform test.ok((r->>'page_pay_from') = '2027-01-01' and test.acc('2027-01-31') = '2027-01-31=30000', 'set_page_pay without a date keeps the start (re-prices every month)');
  r := public.set_page_pay(null);
  perform test.ok(r->>'page_monthly_pay' is null and test.acc('2027-12-31') = '', 'NULL stops the accrual');
  perform public.set_page_pay(0);
  perform test.ok(test.acc('2027-12-31') = '', '0 adds nothing');
end $$;
select test.raises($$select public.set_page_pay(-1)$$, 'negative pay rejected');
select test.raises($$update public.ws_settings set page_pay_from = '2027-01-15' where id$$, 'page_pay_from must be a 1st', '23514');
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000b002","role":"authenticated"}', false);
select test.raises($$select public.set_page_pay(20000)$$, 'operator cannot set page pay', '42501');
reset role;
set role anon;
select test.raises($$select public.set_page_pay(20000)$$, 'anon cannot set page pay', '42501');
select test.raises($$select * from public.page_accruals()$$, 'anon cannot read page accruals', '42501');
reset role;

