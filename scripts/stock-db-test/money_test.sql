-- Behaviour tests for supabase-money.sql. Run with scripts/stock-db-test/run.sh (local Postgres only).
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
create function test.bal(n text) returns numeric language sql as $$ select balance from public.debt_balances where lower(name) = lower(n) $$;
create function test.cash() returns numeric language sql as $$ select balance from public.money_cash $$;
create function test.exp(d date, b text) returns numeric language sql as $$ select coalesce((select amount from public.daily_expenses where date = d and category = b), 0) $$;
grant execute on all functions in schema test to anon, authenticated;

-- CRM delivered transitions around the confirmatrice boundary (2026-12-15 20:02:16 Algiers = 19:02:16 UTC)
insert into public.orders (order_id, prix_total, status) values
  ('o1', 4000, 'delivered'), ('o2', 4500, 'delivered'), ('o3', 5000, 'delivered'), ('o4', 3900, 'delivered'), ('o5', 4200, 'returned'), ('o6', 3500, 'delivered');
insert into public.order_history (order_id, old_status, new_status, changed_at) values
  ('o1', 'shipped', 'delivered', '2026-12-15 18:30'),   -- before boundary: inside the opening
  ('o2', 'shipped', 'delivered', '2026-12-15 19:30'),   -- after: accrues on 15 Dec
  ('o3', 'shipped', 'delivered', '2026-12-15 19:00'),   -- before, then re-delivered after: must not accrue again
  ('o3', 'delivered', 'returned', '2026-12-16 08:00'),
  ('o3', 'returned', 'delivered', '2026-12-16 10:00'),
  ('o4', 'shipped', 'delivered', '2026-12-16 09:00'),   -- after: accrues on 16 Dec
  ('o5', 'shipped', 'delivered', '2026-12-16 10:00'),   -- later returned: never counts
  ('o5', 'delivered', 'returned', '2026-12-16 15:00'),
  ('o6', 'shipped', 'delivered', '2026-12-15 19:02:15.667');  -- last delivery inside the live opening

set role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000a001","role":"authenticated"}', false);
select public.set_opening_balance('Confirmatrice', 99600, '2026-12-15', '664 deliveries Dec 1-15');
select public.set_opening_balance('Investor', 29688, '2026-12-15', 'share Dec 1-15');
select public.set_opening_balance('Print', 150000, '2026-11-01');
select public.set_opening_balance('Wail', 42000, '2026-11-01');
select public.set_opening_balance('Jouda', 38500, '2026-11-01');
select public.set_opening_balance('Autocollant', 21000, '2026-11-01');

-- 1 categories
do $$ begin
  perform test.ok((select string_agg(key, ',' order by sort) from public.money_categories)
    = 'usdt,mdf,carton,misc,autocollant,print payment,employees payment,investor payment,income,personal', '10 categories: the owner''s 8 + investor payment (proposal) + personal');
  perform test.ok((select count(*) from public.debt_creditors where lower(name) in ('confirmatrice','investor')) = 2, 'confirmatrice + investor creditors exist once');
  perform test.ok((select cash_anchor_amount = 6764719 and cash_anchor_at = '2026-12-15 21:11:00+01' and confirmatrice_accrue_after = '2026-12-15 20:02:16+01' and investor_from = '2026-12-16' from public.ws_settings), 'settings: cash anchor 15 Dec 21:11, confirmatrice after 20:02:16, investor from 16 Dec');
end $$;

-- 2 confirmatrice accrual: only deliveries after the start timestamp, no double count with the opening
do $$ begin
  perform test.ok((select string_agg(day || ':' || delivered_orders || ':' || amount::int, ',' order by day) from public.confirmatrice_accruals)
    = '2026-12-15:1:150,2026-12-16:1:150', 'accrual: o2 (15 Dec) + o4 (16 Dec); o1/o3/o6 in opening, o5 returned');
  perform test.ok(test.bal('Confirmatrice') = 99600 + 300, 'confirmatrice balance = opening 99,600 + 2 x 150');
  perform test.ok((select accrued from public.debt_balances where name = 'Confirmatrice') = 300, 'debt_balances shows the computed accrual');
end $$;
reset role;
update public.ws_settings set confirmatrice_rate = 200;
set role authenticated;
do $$ begin perform test.ok(test.bal('Confirmatrice') = 99600 + 400, 'rate comes from ws_settings (200 -> 400)'); end $$;
reset role;
update public.ws_settings set confirmatrice_rate = 150;
set role authenticated;
do $$ declare a record; b record; begin
  -- profit counts every delivery from confirmatrice_profit_from (1 Dec), the opening only affects the debt
  select * into a from public.profit_by_day('2026-12-15', '2026-12-15');
  select * into b from public.profit_by_day('2026-12-16', '2026-12-16');
  perform test.ok(a.delivered_orders = 3 and a.confirmatrice = 450, 'profit 15 Dec: o1 + o2 + o6 delivered, 450 confirmatrice cost (opening is debt-only)');
  perform test.ok(b.delivered_orders = 2 and b.confirmatrice = 300 and b.money_out = 300, 'profit 16 Dec: o3 + o4, cost in money_out');
end $$;

-- 3 categories log into the right place
do $$ declare r jsonb; c0 numeric := test.cash(); d date := public.money_today(); begin
  r := public.log_transaction(d, 'usdt', 5000, 'meta');
  perform test.ok(r->'transaction'->>'bucket' = 'ads' and test.exp(d, 'ads') = 5000, 'usdt -> ads in daily_expenses');
  perform public.log_transaction(d, 'mdf', 2000);
  perform public.log_transaction(d, 'carton', 800);
  perform public.log_transaction(d, 'misc', 300, 'mazot');
  perform test.ok(test.exp(d, 'materials') = 2000 and test.exp(d, 'packaging') = 800 and test.exp(d, 'other') = 300, 'mdf -> materials, carton -> packaging, misc -> other');
  r := public.log_transaction(d, 'autocollant', 3000);
  perform test.ok(test.exp(d, 'materials') = 5000 and test.bal('Autocollant') = 18000 and (r->'debt'->>'balance')::numeric = 18000, 'autocollant: materials in profit AND pays Autocollant debt');
  r := public.log_transaction(d, 'print payment', 10000);
  perform test.ok(r->'transaction'->>'bucket' is null and test.bal('Print') = 140000 and test.exp(d, 'materials') = 5000, 'print payment: pays Print debt, not in profit');
  perform public.log_transaction(d, 'employees payment', 2000, null, 'Wail');
  perform public.log_transaction(d, 'employees payment', 2500, null, 'jouda');
  perform public.log_transaction(d, 'employees payment', 5000, null, 'confirmatrice');
  perform test.ok(test.bal('Wail') = 40000 and test.bal('Jouda') = 36000 and test.bal('Confirmatrice') = 99600 + 300 - 5000, 'wail/jouda/confirmatrice pay: debt payments');
  perform test.ok(test.exp(d, 'other') = 300, 'wail/jouda/confirmatrice pay: not in profit');
  perform public.log_transaction(d, 'employees payment', 1500, null, 'page');
  perform public.log_transaction(d, 'employees payment', 1000, 'weekly', 'zizou');
  perform test.ok(test.exp(d, 'other') = 1300 and (select count(*) from public.business_transactions where person = 'zizou' and bucket = 'other') = 1
    and test.bal('Page') = (select coalesce(sum(amount), 0) from public.page_accruals()) - 1500, 'page pays her debt (supabase-page-pay.sql); zizou: profit other, person stored');
  r := public.log_transaction(d, 'investor payment', 1000);
  perform test.ok(test.bal('Investor') = 28688 and r->'transaction'->>'bucket' is null, 'investor payment: pays Investor debt, not in profit');
  perform public.log_transaction(d, 'income', 50000, 'cash from noest');
  perform test.ok((select count(*) from public.daily_expenses where date = d) = 4 and test.exp(d, 'other') = 1300, 'income: not in profit');
  perform test.ok(test.cash() = c0 + 50000 - (5000+2000+800+300+3000+10000+2000+2500+5000+1500+1000+1000), 'cash balance moves by every entry booked after the anchor');
end $$;

-- 4 validation + atomicity
select test.raises($$select public.log_transaction(public.money_today(), 'employees payment', 100)$$, 'employees payment needs a person');
select test.raises($$select public.log_transaction(public.money_today(), 'employees payment', 100, null, 'boss')$$, 'unknown person rejected');
select test.raises($$select public.log_transaction(public.money_today(), 'usdt', 100, null, 'wail')$$, 'person only with employees payment');
select test.raises($$select public.log_transaction(public.money_today(), 'food', 100)$$, 'unknown category rejected', 'P0002');
select test.raises($$select public.log_transaction(public.money_today(), 'usdt', 0)$$, 'amount must be > 0');
reset role;
update public.debt_creditors set name = 'Print shop' where name = 'Print';
set role authenticated;
do $$ declare n bigint := (select count(*) from public.business_transactions); begin
  perform test.raises($q$select public.log_transaction(public.money_today(), 'print payment', 777)$q$, 'print payment without a Print creditor fails', 'P0002');
  perform test.ok((select count(*) from public.business_transactions) = n, 'failed debt link leaves no cash entry (atomic)');
end $$;
reset role;
update public.debt_creditors set name = 'Print' where name = 'Print shop';
set role authenticated;

-- 5 void
do $$ declare id bigint; c0 numeric; b0 numeric; r jsonb; begin
  c0 := test.cash(); b0 := test.bal('Print');
  id := (public.log_transaction(public.money_today(), 'print payment', 4000, 'oops')->'transaction'->>'id')::bigint;
  perform test.ok(test.bal('Print') = b0 - 4000 and test.cash() = c0 - 4000, 'before void: debt and cash moved');
  r := public.void_transaction(id, 'typed twice');
  perform test.ok(test.bal('Print') = b0 and test.cash() = c0 and (r->>'debt_payment_removed')::boolean, 'void restores debt and cash');
  perform test.ok((select voided_at is not null and void_reason = 'typed twice' from public.business_transactions where business_transactions.id = void_transaction.id), 'voided row kept with its reason') from (select id) void_transaction;
  perform test.raises(format('select public.void_transaction(%s, %L)', id, 'again'), 'cannot void twice');
  perform test.raises(format('select public.void_transaction(%s, %L)', id, ' '), 'void needs a reason');
  id := (public.log_transaction(public.money_today(), 'usdt', 999)->'transaction'->>'id')::bigint;
  perform public.void_transaction(id, 'test');
  perform test.ok(test.exp(public.money_today(), 'ads') = 5000, 'voided usdt leaves profit');
end $$;

-- 6 privileges
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000b002","role":"authenticated"}', false);
select test.raises($$select public.log_transaction(public.money_today(), 'usdt', 100)$$, 'operator cannot log', '42501');
select test.raises($$select public.close_investor_month('2026-09-01')$$, 'operator cannot close investor month', '42501');
do $$ begin perform test.ok((select count(*) from public.business_transactions) = 0 and (select count(*) from public.money_cash) = 0
  and (select count(*) from public.daily_expenses) = 0, 'operator sees no ledger, cash or expenses'); end $$;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000a001","role":"authenticated"}', false);
select test.raises($$delete from public.business_transactions$$, 'no hard delete, even for admin', '42501');
reset role;
set role anon;
select test.raises($$select * from public.business_transactions$$, 'anon has no access', '42501');
select test.raises($$select public.log_transaction(current_date, 'usdt', 1)$$, 'anon cannot call functions', '42501');
reset role;
set role authenticated;

-- 7 record_daily_expenses shortcut + profit parity
do $$ declare r jsonb; begin
  perform public.record_daily_expenses('2026-12-10', p_ads => 5000);
  r := public.record_daily_expenses('2026-12-10', p_ads => 6000, p_packaging => 1000, p_shipping => 700);
  perform test.ok(jsonb_array_length(r) = 3 and test.exp('2026-12-10', 'ads') = 6000 and test.exp('2026-12-10', 'shipping') = 700, 'shortcut upserts per date+bucket');
  perform test.ok((select count(*) from public.business_transactions where source = 'daily' and date = '2026-12-10') = 3
    and (select category from public.business_transactions where source_key = 'daily:2026-12-10:shipping') = 'misc', 'shortcut writes ledger rows (shipping -> misc, bucket kept)');
  perform public.log_transaction('2026-12-10', 'usdt', 400);
  perform test.ok(test.exp('2026-12-10', 'ads') = 6400, 'manual entries add on top of the shortcut row');
  perform public.record_daily_expenses('2026-12-11', 0, 0, 0, 0, 0);
  perform test.ok((select has_expenses and expenses = 0 from public.profit_by_day('2026-12-11', '2026-12-11')), 'zeros mark a day as logged');
  perform public.log_transaction('2026-12-12', 'print payment', 3000);
  perform test.ok((select has_expenses and expenses = 0 from public.profit_by_day('2026-12-12', '2026-12-12')), 'a day with only a print payment is logged but costs 0 profit');
  perform test.ok((select sum(expenses) from public.profit_by_day('2026-12-01', public.money_today()))
    = (select sum(amount) from public.business_transactions where bucket is not null and voided_at is null and date between '2026-12-01' and public.money_today()),
    'parity: profit expenses = ledger entries with a profit bucket');
end $$;

-- 8 anchor: no double count
do $$ declare c0 numeric; h0 numeric; d date := public.money_today(); begin
  perform public.set_cash_anchor(1000000, (d::timestamp at time zone 'Africa/Algiers') + interval '1 second');
  c0 := test.cash(); h0 := (select history_net from public.money_cash);
  perform test.ok(c0 = 1000000 + (select sum(case kind when 'income' then amount else -amount end) from public.business_transactions where voided_at is null and booked_at > (d::timestamp at time zone 'Africa/Algiers') + interval '1 second'), 'balance = anchor + entries booked after it');
  perform public.log_transaction(d, 'misc', 700);
  perform test.ok(test.cash() = c0 - 700, 'today''s entry moves the balance');
  perform public.log_transaction(d - 1, 'misc', 900);
  perform test.ok(test.cash() = c0 - 700 and (select history_net from public.money_cash) = h0 - 900, 'back-dated entry (before anchor) shows in history only');
  perform test.ok((select implied_opening = anchor_amount - history_net from public.money_cash), 'implied opening = anchor - history');
  perform public.set_cash_anchor(6764719, '2026-12-15 21:11:00+01');
end $$;

-- 9 Wallet CSV import
create temp table csv as select $j$[
 {"account":"BUSINESS ARCO","category":"usdt","currency":"DZD","amount":"130000","type":"Expense","note":"","date":"2026-12-15T10:00:00.000Z","transfer":"false","payee":""},
 {"account":"BUSINESS ARCO","category":"Papier bulle","currency":"DZD","amount":"7800","type":"Expense","note":"carton","date":"2026-12-15T09:00:00.000Z","transfer":"false"},
 {"account":"BUSINESS ARCO","category":"Miscellaneous","currency":"DZD","amount":"1300","type":"Expense","note":"mazot","date":"2026-12-15T08:00:00.000Z","transfer":"false"},
 {"account":"BUSINESS ARCO","category":"Miscellaneous","currency":"DZD","amount":"1300","type":"Expense","note":"mazot","date":"2026-12-15T08:00:00.000Z","transfer":"false"},
 {"account":"BUSINESS ARCO","category":"Income","currency":"DZD","amount":"214500","type":"Income","note":"","date":"2026-12-15T07:00:00.000Z","transfer":"false"},
 {"account":"PERSONAL","category":"Food","currency":"DZD","amount":"600","type":"Expense","note":"chicken kebda","date":"2026-12-15T12:00:00.000Z","transfer":"false"},
 {"account":"BUSINESS ARCO","category":"Transfer, withdraw","currency":"DZD","amount":"50000","type":"Expense","note":"","date":"2026-12-14T12:00:00.000Z","transfer":"true"},
 {"account":"BUSINESS ARCO","category":"loan+","currency":"DZD","amount":"80000","type":"Income","note":"karim","date":"2026-12-13T12:00:00.000Z","transfer":"false"},
 {"account":"BUSINESS ARCO","category":"usdt","currency":"DZD","amount":"5000","type":"Expense","note":"","date":"2026-12-15T21:00:00.000Z","transfer":"false"},
 {"account":"BUSINESS ARCO","category":"print","currency":"DZD","amount":"20000","type":"Expense","note":"","date":"2026-12-01 10:00:00","transfer":"false"},
 {"account":"BUSINESS ARCO","category":"Clothes","currency":"DZD","amount":"4000","type":"Expense","note":"","date":"2026-12-02T10:00:00Z","transfer":"false"},
 {"account":"BUSINESS ARCO","category":"usdt","currency":"DZD","amount":"abc","type":"Expense","note":"","date":"2026-12-02T10:00:00Z","transfer":"false"},
 {"account":"BUSINESS ARCO","category":"employees payment","currency":"DZD","amount":"3000","type":"Expense","note":"","date":"2026-12-03T10:00:00Z","transfer":"false"}
]$j$::jsonb as rows;
grant select on csv to authenticated;
do $$ declare r jsonb; c0 numeric := test.cash(); h0 numeric := (select history_net from public.money_cash);
  n0 bigint := (select count(*) from public.business_transactions); l0 bigint := (select count(*) from public.debt_ledger); p0 numeric := test.bal('Print'); begin
  r := public.import_wallet_csv((select rows from csv), true);
  perform test.ok((r->>'imported')::int = 8 and (select count(*) from public.business_transactions) = n0, 'dry run counts 8 and writes nothing');
  r := public.import_wallet_csv((select rows from csv));
  perform test.ok((r->>'imported')::int = 8 and (r->>'skipped_after_anchor')::int = 1, 'imports 8 BUSINESS ARCO rows, skips the one after the anchor');
  perform test.ok(r->'skipped' = '{"other account":1,"transfer":1,"loan":1,"invalid":1}'::jsonb, 'skips other account, transfer, loan, invalid');
  perform test.ok(r->'unmapped_categories' = '["Clothes"]'::jsonb, 'reports categories that fell back to misc');
  perform test.ok((select count(*) from public.business_transactions where source = 'import' and note = 'mazot') = 2, 'two identical rows in one file are both kept');
  perform test.ok((select string_agg(category || '/' || coalesce(bucket, '-'), ',' order by booked_at) from public.business_transactions where source = 'import')
    = 'print payment/-,misc/other,employees payment/other,income/-,misc/other,misc/other,carton/packaging,usdt/ads', 'category + bucket mapping');
  perform test.ok((select date from public.business_transactions where source = 'import' and category = 'print payment') = '2026-12-01', 'zone-less date read as Algiers time');
  perform test.ok(test.cash() = c0, 'history import does not move the balance');
  perform test.ok((select history_net from public.money_cash) = h0 + 214500 - 130000 - 7800 - 1300 - 1300 - 20000 - 4000 - 3000, 'history import shows in history_net');
  perform test.ok((select count(*) from public.debt_ledger) = l0 and test.bal('Print') = p0, 'history import never touches debts');
  r := public.import_wallet_csv((select rows from csv));
  perform test.ok((r->>'imported')::int = 0 and (r->>'duplicates')::int = 8, 're-import: 0 new, 8 duplicates');
  r := public.import_wallet_csv((select rows from csv) || '[{"account":"Business ARCO","category":"carton","amount":"2500","type":"Expense","note":"new","date":"2026-12-04T10:00:00Z","transfer":"false"}]'::jsonb);
  perform test.ok((r->>'imported')::int = 1, 'export with one new row imports only that row');
  perform test.ok(test.exp('2026-12-15', 'ads') >= 130000, 'imported usdt shows in profit for its day');
end $$;

-- 10 budget with carry-over
do $$ declare r jsonb; id bigint; begin
  perform public.log_transaction('2026-10-05', 'usdt', 60000);
  perform public.log_transaction('2026-10-20', 'mdf', 30000);
  r := public.set_budget('2026-10-01', 100000, false);
  perform test.ok((r->>'spent')::numeric = 90000 and (r->>'remaining')::numeric = 10000 and (r->>'carried')::numeric = 0, 'Oct: plan 100,000, spent 90,000, 10,000 left');
  perform public.log_transaction('2026-11-03', 'usdt', 200000);
  perform public.log_transaction('2026-11-09', 'carton', 34630);
  perform public.log_transaction('2026-11-10', 'misc', 50000, 'big one-off', null, true);
  id := (public.log_transaction('2026-11-11', 'misc', 7777)->'transaction'->>'id')::bigint;
  perform public.void_transaction(id, 'wrong');
  r := public.set_budget('2026-11-01', 200000, true);
  perform test.ok((r->>'carried')::numeric = 10000 and (r->>'available')::numeric = 210000 and (r->>'spent')::numeric = 234630, 'Nov: +10,000 carried; excluded and voided rows ignored');
  perform test.ok((r->>'remaining')::numeric = -24630, 'Nov over by 24,630');
  perform public.set_budget('2026-11-01', 210000, false);
  r := public.set_budget('2026-12-01', 250000, true);
  perform test.ok((r->>'carried')::numeric = -24630 and (r->>'available')::numeric = 225370, 'Dec carries Nov''s overspend (-24,630)');
  r := public.set_budget('2026-12-01', 250000, false);
  perform test.ok((r->>'carried')::numeric = 0, 'no carry when the flag is off');
  perform test.ok(jsonb_array_length(r->'top_categories') > 0 and (r ? 'last_month_same_days'), 'insights: top categories + last month same days');
end $$;

-- 11 investor share
reset role;
update public.ws_settings set investor_from = '2026-09-16';
insert into public.noest_snapshots (date, cod_delivered, delivered_net) values ('2026-09-15', 100000, 40000), ('2026-09-30', 160000, 90000);  -- cash rise Sep 30 = 60,000; delivered net 90,000
set role authenticated;
do $$ declare r jsonb; b0 numeric := test.bal('Investor'); l0 bigint; begin
  perform public.log_transaction('2026-09-10', 'misc', 5000);   -- before investor_from: not in the base
  perform public.log_transaction('2026-09-20', 'usdt', 10000);
  r := public.investor_month('2026-09-01');
  perform test.ok((r->>'from')::date = '2026-09-16' and (r->>'base')::numeric = 50000 and (r->>'share')::numeric = 5000, 'Sep base from 16th: 60,000 cash in - 10,000 out = 50,000; 10% = 5,000');
  perform test.ok((select cod_in from public.profit_by_day('2026-09-30', '2026-09-30')) = 90000 and (select cod_in from public.profit_by_day_cash('2026-09-30', '2026-09-30')) = 60000, 'investor uses cash collected (60,000); profit uses delivered net (90,000)');
  perform test.ok(r->>'status' = 'due (unlocked)' and (r->>'missing_days')::int = 15, 'finished month shows due (unlocked) with missing days');
  r := public.close_investor_month('2026-09-01');
  perform test.ok(not (r->>'already_closed')::boolean and test.bal('Investor') = b0 + 5000, 'close locks 5,000 as a ledger accrual');
  l0 := (select count(*) from public.debt_ledger);
  perform public.log_transaction('2026-09-25', 'usdt', 20000);
  r := public.investor_month('2026-09-01');
  perform test.ok(r->>'status' = 'locked' and (r->>'locked_share')::numeric = 5000 and (r->>'share')::numeric = 3000 and test.bal('Investor') = b0 + 5000, 'late data shows live 3,000 but the locked 5,000 stays');
  r := public.close_investor_month('2026-09-01');
  perform test.ok((r->>'already_closed')::boolean and (select count(*) from public.debt_ledger) = l0, 'closing twice changes nothing');
  r := public.investor_month('2026-10-01');
  perform test.ok((r->>'base')::numeric < 0 and (r->>'share')::numeric = 0 and (r->>'loss_not_carried')::boolean, 'losing month owes 0, loss not carried');
  r := public.close_investor_month('2026-10-01');
  perform test.ok((r->'close'->>'share')::numeric = 0 and (r->'close'->>'ledger_id') is null and test.bal('Investor') = b0 + 5000, 'closing a losing month adds no debt');
  r := public.investor_month('2026-11-01');
  perform test.ok((r->>'share')::numeric = 0 and (r->>'from')::date = '2026-11-01', 'Nov not reduced by Oct loss');
  perform test.raises($q$select public.close_investor_month(public.money_today())$q$, 'current month cannot be closed');
  perform test.raises($q$select public.close_investor_month('2026-08-01')$q$, 'month before investor_from cannot be closed');
  perform test.ok((select count(*) from public.investor_months()) = 4, 'investor_months lists Sep..Dec');
end $$;
reset role;
update public.ws_settings set investor_from = '2026-12-16';
set role authenticated;
do $$ declare r jsonb; begin
  r := public.investor_month('2026-12-01');
  perform test.ok((r->>'from')::date = '2026-12-16', 'December share starts 16 Dec: Dec 1-15 is in the 29,688 opening');
  perform test.ok(r->>'status' = case when public.money_today() < '2026-12-16' then 'not started' else 'running' end, 'December is not started / running, never due yet');
  perform test.ok(test.bal('Investor') = 29688 - 1000 + 5000, 'investor balance = opening + locked shares - payments');
end $$;
