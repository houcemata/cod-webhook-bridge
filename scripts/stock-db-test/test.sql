-- Behaviour tests for supabase-stock-finance.sql. Run with scripts/stock-db-test/run.sh (local Postgres only).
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
grant execute on all functions in schema test to anon, authenticated;
create function test.qty(k text) returns numeric language sql as $$ select quantity from public.stock_items where key = k $$;
create function test.bal(n text) returns numeric language sql as $$ select balance from public.debt_balances where lower(name) = lower(n) $$;
grant execute on all functions in schema test to anon, authenticated;

-- act as the admin through the same role + JWT claim path PostgREST uses
set role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000a001","role":"authenticated"}', false);

-- 1 both workers
do $$ declare r jsonb; b jsonb; begin
  r := public.record_production_batch(p_date => '2026-12-01', p_length_m => 23.5, p_m_panels => 10, p_l_panels => 5, p_workers => array['wail','jouda']);
  b := r->'batch';
  perform test.ok((b->>'print_width_m')::numeric = 1.27, 'width defaults to settings 1.27');
  perform test.ok((b->>'print_debt')::numeric = 13430.25, 'print debt = 1.27 x 23.5 x 450 = 13430.25');
  perform test.ok((b->>'print_area_m2')::numeric = 29.845, 'area stored 29.845 m2');
  perform test.ok((b->>'wail_debt')::numeric = 450 and (b->>'jouda_debt')::numeric = 450, 'both workers: 15 panels x 30 each');
  perform test.ok((b->>'scotch_used')::numeric = 4 and (b->>'autocollant_used')::numeric = 23.5, 'scotch 10x0.2+5x0.4=4, autocollant = length');
  perform test.ok(test.qty('board_m') = 34 and test.qty('board_l') = 124 and test.qty('autocollant') = 2 and test.qty('scotch') = 444.9, 'stock deducted by key');
  perform test.ok((select count(*) from public.stock_movements where source_type = 'batch' and source_id = (b->>'id')::bigint) = 4, '4 stock movements logged');
  perform test.ok((select count(*) from public.debt_ledger where batch_id = (b->>'id')::bigint) = 3, '3 ledger accruals');
  perform test.ok(test.bal('print') = 13430.25 and test.bal('wail') = 450 and test.bal('jouda') = 450, 'balances updated');
  perform test.ok(jsonb_array_length(r->'warnings') = 0, 'no warnings while stock stays >= 0');
end $$;

-- 2 one worker + shipping
do $$ declare b jsonb; begin
  b := public.record_production_batch('2026-12-02', 5, 6, 0, array['Jouda'], 'jouda') -> 'batch';
  perform test.ok((b->>'jouda_debt')::numeric = 660 and (b->>'wail_debt')::numeric = 0, 'solo: 6 x 60 + 300 shipping = 660, wail 0');
  perform test.ok((select count(*) from public.debt_ledger where batch_id = (b->>'id')::bigint) = 2, 'no zero ledger row for idle worker');
  perform test.ok(test.qty('board_l') = 124, 'zero L panels leaves L board untouched');
end $$;

-- 3 shipping by the worker who did not do panels
do $$ declare b jsonb; begin
  b := public.record_production_batch('2026-12-02', 2, 2, 1, array['wail'], 'jouda') -> 'batch';
  perform test.ok((b->>'wail_debt')::numeric = 180 and (b->>'jouda_debt')::numeric = 300, 'shipping goes to its worker only');
end $$;

-- 4 custom width
do $$ declare b jsonb; begin
  b := public.record_production_batch(p_date => '2026-12-03', p_width_m => 1.5, p_length_m => 10, p_m_panels => 1, p_l_panels => 0, p_workers => '{wail}') -> 'batch';
  perform test.ok((b->>'print_debt')::numeric = 6750 and (b->>'print_area_m2')::numeric = 15, 'custom width 1.5 x 10 x 450 = 6750');
end $$;

-- 5 rate snapshot after a settings change
do $$ declare old_b jsonb; new_b jsonb; begin
  select to_jsonb(x) into old_b from public.ws_batches x order by id limit 1;
  update public.ws_settings set print_rate_m2 = 500, panel_rate_shared = 35 where id;
  new_b := public.record_production_batch('2026-12-04', 2, 2, 0, array['wail','jouda']) -> 'batch';
  perform test.ok((new_b->>'print_debt')::numeric = 1270 and (new_b->>'wail_debt')::numeric = 70, 'new batch uses new rates (500/m2, 35/panel)');
  perform test.ok((new_b->'rates'->>'print_rate_m2')::numeric = 500 and (new_b->'rates'->>'panel_rate')::numeric = 35, 'batch stores its rate snapshot');
  perform test.ok((select print_debt from public.ws_batches where id = (old_b->>'id')::bigint) = 13430.25
              and (select rates->>'print_rate_m2' from public.ws_batches where id = (old_b->>'id')::bigint)::numeric = 450, 'old batch keeps old debt and rates');
  update public.ws_settings set print_rate_m2 = 450, panel_rate_shared = 30 where id;
end $$;

-- 6 negative stock allowed with warning
do $$ declare r jsonb; begin
  r := public.record_production_batch('2026-12-05', 30, 1, 0, array['wail']);
  perform test.ok(test.qty('autocollant') < 0, 'autocollant may go negative');
  perform test.ok(jsonb_array_length(r->'warnings') = 1 and r->'warnings'->>0 like 'autocollant is now -%', 'warning returned for negative stock');
end $$;

-- 7 atomicity: a failure mid-way rolls back batch, ledger and earlier stock moves
reset role;
update public.stock_items set key = 'scotch_tmp' where key = 'scotch';
set role authenticated;
do $$ declare nb bigint; nl bigint; nm bigint; m0 numeric; a0 numeric; begin
  select count(*) into nb from public.ws_batches; select count(*) into nl from public.debt_ledger;
  select count(*) into nm from public.stock_movements; m0 := test.qty('board_m'); a0 := test.qty('autocollant');
  begin
    perform public.record_production_batch('2026-12-06', 3, 2, 0, array['wail']);
    raise exception 'FAIL - expected failure';
  exception when sqlstate 'P0002' then null; end;
  perform test.ok((select count(*) from public.ws_batches) = nb and (select count(*) from public.debt_ledger) = nl
              and (select count(*) from public.stock_movements) = nm, 'failed batch left no batch, ledger or movement rows');
  perform test.ok(test.qty('board_m') = m0 and test.qty('autocollant') = a0, 'failed batch left stock unchanged (autocollant + board_m were already moved before the failure)');
end $$;
reset role;
update public.stock_items set key = 'scotch' where key = 'scotch_tmp';
set role authenticated;

-- 8 validation
select test.raises($s$select public.record_production_batch('2026-12-06', 3, 2, 0, '{}')$s$, 'rejects no workers');
select test.raises($s$select public.record_production_batch('2026-12-06', 3, 2, 0, '{wail,karim}')$s$, 'rejects unknown worker');
select test.raises($s$select public.record_production_batch('2026-12-06', 0, 2, 0, '{wail}')$s$, 'rejects zero length');
select test.raises($s$select public.record_production_batch('2026-12-06', 3, 0, 0, '{wail}')$s$, 'rejects zero panels');
select test.raises($s$select public.record_production_batch('2026-12-06', 3, 1, 0, '{wail}', 'karim')$s$, 'rejects unknown shipping worker');

-- 9 purchases
do $$ declare r jsonb; a0 numeric; begin
  a0 := test.qty('autocollant');
  r := public.record_purchase('2026-12-02', 'autocollant', 'materials', 28000, 5000, 'autocollant', 100, '100 m roll');
  perform test.ok(test.qty('autocollant') = a0 + 100, 'purchase adds qty to stock');
  perform test.ok(test.bal('Autocollant') = 23000 and (r->'balance'->>'balance')::numeric = 23000, 'accrual 28000 - paid now 5000 = 23000 (name match is case-insensitive)');
  r := public.record_purchase('2026-12-02', 'Imprimerie Sétif', 'frames', 12000);
  perform test.ok((select kind from public.debt_creditors where name = 'Imprimerie Sétif') = 'supplier' and test.bal('Imprimerie Sétif') = 12000, 'new supplier created on first purchase');
  perform test.ok(r->'stock' = 'null'::jsonb, 'purchase without item_key leaves stock alone');
end $$;
select test.raises($s$select public.record_purchase('2026-12-02', 'X', 'm', 10, 0, 'scotch', null)$s$, 'item_key needs qty');

-- 10 payments
do $$ declare w0 numeric; begin
  w0 := test.bal('wail');
  perform public.record_payment('2026-12-07', 'Wail', 300, 'cash');
  perform test.ok(test.bal('wail') = w0 - 300, 'payment lowers balance');
end $$;
select test.raises($s$select public.record_payment('2026-12-07', 'Nobody', 300)$s$, 'payment to unknown creditor fails', 'P0002');
select test.raises($s$select public.record_payment('2026-12-07', 'Wail', 0)$s$, 'payment must be > 0');

-- 11 opening balances replace
do $$ declare p0 numeric; begin
  p0 := test.bal('print');
  perform public.set_opening_balance('Print', 100000, '2026-12-01', 'first guess');
  perform public.set_opening_balance('Print', 192795.69, '2026-12-01', 'corrected');
  perform test.ok((select count(*) from public.debt_ledger l join public.debt_creditors c on c.id = l.creditor_id where c.name = 'Print' and entry_type = 'opening') = 1, 'one opening row per creditor');
  perform test.ok(test.bal('print') = p0 + 192795.69, 'opening replaced, not added');
  perform public.set_opening_balance('Landlord', 40000);
  perform test.ok((select kind from public.debt_creditors where name = 'Landlord') = 'other', 'opening for new creditor creates it (kind other)');
end $$;

-- 12 adjust stock
do $$ declare s0 numeric; begin
  s0 := test.qty('scotch');
  perform public.adjust_stock('scotch', 10.5, 'count correction');
  perform test.ok(test.qty('scotch') = s0 + 10.5 and (select reason from public.stock_movements order by id desc limit 1) = 'count correction', 'adjust_stock moves and logs');
end $$;
select test.raises($s$select public.adjust_stock('scotch', 5, '')$s$, 'adjust needs a reason');
select test.raises($s$select public.adjust_stock('nope', 5, 'x')$s$, 'adjust unknown key fails', 'P0002');

-- 13 noest snapshot idempotent
do $$ begin
  perform public.record_noest_snapshot('2026-12-10', 10, 50000, 20000, 4000, 46000, 1500, '[{"id":"PAY-1","date":"2026-12-09","amount":30000}]');
  perform public.record_noest_snapshot('2026-12-10', 12, 56000, 21000, 4800, 51200, 1500, '[{"id":"PAY-1","date":"2026-12-09","amount":30500},{"id":"PAY-2","date":"2026-12-10","amount":1000}]');
  perform test.ok((select count(*) from public.noest_snapshots where date = '2026-12-10') = 1 and (select cod_delivered from public.noest_snapshots where date = '2026-12-10') = 56000, 'snapshot upserts by date');
  perform test.ok((select count(*) from public.noest_payout_receipts) = 2 and (select amount from public.noest_payout_receipts where payout_id = 'PAY-1') = 30500, 'payouts upsert by id');
end $$;

-- 14 daily expenses upsert
do $$ declare r jsonb; begin
  perform public.record_daily_expenses('2026-12-10', p_ads => 5000);
  r := public.record_daily_expenses('2026-12-10', p_ads => 6000, p_packaging => 1000);
  perform test.ok(jsonb_array_length(r) = 2 and (select amount from public.daily_expenses where date = '2026-12-10' and category = 'ads') = 6000, 'expenses upsert per date+category; null = not reported');
end $$;

-- 15 non-admin rejected
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000b002","role":"authenticated"}', false);
select test.raises($s$select public.record_production_batch('2026-12-06', 3, 2, 0, '{wail}')$s$, 'operator cannot record batch', '42501');
select test.raises($s$select public.record_payment('2026-12-06', 'Wail', 1)$s$, 'operator cannot record payment', '42501');
select test.ok((select count(*) from public.ws_batches) = 0 and (select count(*) from public.debt_balances) = 0, 'operator sees no batches or balances (RLS)');
do $$ begin update public.ws_settings set print_rate_m2 = 1 where id; perform test.ok((select count(*) from public.ws_settings) = 0, 'operator cannot see or change settings'); end $$;
reset role;
set role anon;
select set_config('request.jwt.claims', '{"role":"anon"}', false);
select test.raises($s$select public.record_production_batch('2026-12-06', 3, 2, 0, '{wail}')$s$, 'anon cannot execute batch function', '42501');
select test.raises($s$select * from public.hand_stock$s$, 'anon cannot read hand_stock', '42501');
select test.raises($s$select * from public.debt_balances$s$, 'anon cannot read debt_balances', '42501');
reset role;
set role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000a001","role":"authenticated"}', false);
do $$ begin
  update public.hand_stock set quantity = quantity + 1 where name = 'Small Set 30×40';
  insert into public.hand_stock (name, quantity) values ('Test item', 1);
  delete from public.hand_stock where name = 'Test item';
  perform test.ok((select quantity from public.hand_stock where name = 'Small Set 30×40') = 73, 'admin can still read/update/insert/delete hand_stock');
end $$;

-- 16 balances over > 80 batches
do $$ declare i int; begin
  for i in 1..100 loop
    perform public.record_production_batch(('2026-10-01'::date + (i % 28)), 1 + i % 7, 2 + i % 3, i % 2,
      case i % 3 when 0 then array['wail'] when 1 then array['jouda'] else array['wail','jouda'] end,
      case when i % 5 = 0 then 'wail' end);
  end loop;
  perform test.ok((select count(*) from public.ws_batches) > 100, 'more than 100 batches recorded');
  perform test.ok(
    (select accrued from public.debt_balances where name = 'Wail') = (select sum(wail_debt) from public.ws_batches)
    and (select accrued from public.debt_balances where name = 'Jouda') = (select sum(jouda_debt) from public.ws_batches)
    and (select accrued from public.debt_balances where name = 'Print') = (select sum(print_debt) from public.ws_batches),
    'debt_balances accrue every batch (no row limit)');
end $$;

-- 17 profit with missing days (money in = delivered after fees, supabase-profit-delivered.sql)
do $$ declare r record; begin
  perform public.record_noest_snapshot('2026-11-01', 5, 100000, 0, 0, 0, 0, null, p_delivered_net => 10000);
  perform public.record_noest_snapshot('2026-11-02', 7, 112000, 0, 0, 0, 0, null, p_delivered_net => 12000);
  perform public.record_noest_snapshot('2026-11-04', 9, 130000, 0, 0, 0, 0, null, p_delivered_net => 18000);
  perform public.record_noest_snapshot('2026-11-05', 1, 4000, 0, 0, 0, 0, null);   -- old call, no delivered_net
  perform public.record_daily_expenses('2026-11-01', 3000, 0, 0, 0, 0);
  perform public.record_daily_expenses('2026-11-02', 2500);
  perform public.record_daily_expenses('2026-11-03', 2000);
  perform public.record_daily_expenses('2026-11-05', 1000);
  perform public.record_production_batch('2026-11-02', 2, 2, 0, array['wail']);   -- 1143 + 120
  perform public.record_purchase('2026-11-02', 'Print', 'materials', 99999);       -- must NOT count
  select * into r from public.profit_by_day('2026-11-01', '2026-11-01');
  perform test.ok(r.has_snapshot and r.cod_in = 10000 and r.net = 7000, 'first snapshot counts its own delivered net (no baseline needed)');
  select * into r from public.profit_by_day('2026-11-02', '2026-11-02');
  perform test.ok(r.cod_in = 12000 and r.expenses = 2500 and r.production = 1263 and r.money_out = 3763 and r.net = 8237, 'day 2: in 12000, out 2500 + 1263 production, purchase ignored');
  select * into r from public.profit_by_day('2026-11-03', '2026-11-03');
  perform test.ok(not r.has_snapshot and r.has_expenses and r.cod_in is null and r.net is null, 'day 3 flagged: no snapshot');
  select * into r from public.profit_by_day('2026-11-04', '2026-11-04');
  perform test.ok(r.has_snapshot and not r.has_expenses and r.snapshot_gap_days = 2 and r.cod_in = 18000, 'day 4 flagged: no expenses; money in is that day''s delivered net, not the rise');
  select * into r from public.profit_by_day('2026-11-05', '2026-11-05');
  perform test.ok(r.has_snapshot and r.cod_in is null and r.net is null and r.money_out = 1000, 'old call without delivered_net: money in unknown, the collected total is not read as profit');
  perform test.ok((select count(*) from public.profit_by_day('2026-11-01', '2026-11-06')) = 6
              and (select count(*) from public.profit_by_day('2026-11-01', '2026-11-06') where not has_snapshot or not has_expenses) = 3, 'range returns every day, 3 days missing a source');
  perform public.record_noest_snapshot('2026-11-02', 7, 113000, 0, 0, 0, 0, null);
  perform test.ok((select delivered_net from public.noest_snapshots where date = '2026-11-02') = 12000 and (select cod_delivered from public.noest_snapshots where date = '2026-11-02') = 113000, 're-recording a day without delivered_net keeps it');
  perform test.raises($q$select public.record_noest_snapshot('2026-11-06', 0, 0, 0, 0, 0, 0, null, p_delivered_net => -1)$q$, 'negative delivered_net rejected');
end $$;

-- 18 pipeline (CRM orders are inserted as before; the pipeline must ignore them once supabase-noest-pipeline.sql is applied)
reset role;
insert into public.orders (order_id, prix_total, status, updated_at) values
  ('T1', 4000, 'shipping', now()), ('T2', 3000, 'attempt_2', now() - interval '5 days'), ('T3', 9999, 'shipped', now() - interval '60 days'),
  ('D1', 3500, 'delivered', now()), ('D2', 3500, 'delivered', now()), ('D3', 3500, 'delivered', now()),
  ('R1', 3500, 'returned', now()), ('OLD', 3500, 'delivered', now());
insert into public.order_history (order_id, new_status, changed_at) values
  ('D1','delivered', now() at time zone 'UTC'), ('D2','delivered', now() at time zone 'UTC' - interval '10 days'),
  ('D3','delivered', now() at time zone 'UTC' - interval '80 days'), ('R1','returned', now() at time zone 'UTC' - interval '3 days'),
  ('OLD','delivered', now() at time zone 'UTC' - interval '200 days');
set role authenticated;
do $$ declare p record; begin
  select * into p from public.finance_pipeline;
  perform test.ok(not found, 'pipeline is empty while no snapshot has Noest pipeline data (CRM orders ignored)');
perform test.ok((select owed_total from public.finance_summary) = (select sum(balance) from public.debt_balances) + 1500, 'summary owed = debts + owed to noest');
end $$;
reset role;

-- 19 pipeline from Noest (supabase-noest-pipeline.sql)
reset role;
do $$ declare p record; s record; debts_before numeric; begin
  select coalesce(sum(balance), 0) into debts_before from public.debt_balances;

  -- old calls without the new params still work, and leave pipeline columns null
  perform public.record_noest_snapshot(p_date => '2026-12-16', p_delivered_count => 20, p_cod_delivered => 90000,
    p_uncollected_total => 1000, p_fees => 100, p_net_to_collect => 900, p_owed_to_noest => 1500);
  select * into s from public.noest_snapshots where date = '2026-12-16';
  perform test.ok(s.cod_delivered = 90000 and s.in_transit_count is null and s.in_transit_value is null
    and s.noest_delivered is null and s.noest_returned is null, 'old call works and leaves pipeline columns null');
  perform test.ok(not exists (select 1 from public.finance_pipeline), 'snapshots without pipeline data do not fill the pipeline');
  perform test.ok((select pipeline_estimate from public.finance_summary) is null, 'summary estimate is null with no pipeline data');

  -- positional old-style call (9 args) still resolves
  perform public.record_noest_snapshot('2026-12-17', 21, 95000, 1000, 100, 900, 1500, '[]'::jsonb, null);
  perform test.ok((select cod_delivered from public.noest_snapshots where date = '2026-12-17') = 95000, 'old positional 9-arg call still works');

  -- rate maths: 30 delivered, 10 returned = 0.75; 40,000 x 0.75 = 30,000
  perform public.record_noest_snapshot(p_date => '2026-12-17', p_delivered_count => 21, p_cod_delivered => 95000,
    p_uncollected_total => 1000, p_fees => 100, p_net_to_collect => 900, p_owed_to_noest => 1500,
    p_in_transit_count => 12, p_in_transit_value => 40000, p_noest_delivered => 30, p_noest_returned => 10);
  select * into p from public.finance_pipeline;
  perform test.ok(p.snapshot_date = '2026-12-17' and p.snapshot_taken_at is not null and p.in_transit_count = 12
    and p.in_transit_value = 40000 and p.noest_delivered = 30 and p.noest_returned = 10, 'pipeline reads the snapshot with pipeline data');
  perform test.ok(p.delivery_rate = 0.75 and p.estimated_income = 30000, 'rate 30/(30+10) = 0.75, estimate 40,000 x 0.75 = 30,000');
  perform test.ok((select pipeline_estimate from public.finance_summary) = 30000
    and (select coming_in_total from public.finance_summary) = (select net_to_collect from public.finance_summary) + 30000, 'summary uses the Noest estimate');

  -- re-saving the same day the old way keeps the pipeline numbers
  perform public.record_noest_snapshot('2026-12-17', 22, 96000, 1000, 100, 900, 1500);
  select * into p from public.finance_pipeline;
  perform test.ok(p.in_transit_value = 40000 and p.delivery_rate = 0.75
    and (select cod_delivered from public.noest_snapshots where date = '2026-12-17') = 96000, 'old-style re-save of the same day keeps pipeline numbers');

  -- a newer snapshot without pipeline data does not hide the older one that has it
  perform public.record_noest_snapshot('2026-12-18', 23, 99000, 1000, 100, 900, 1500);
  perform test.ok((select snapshot_date from public.finance_pipeline) = '2026-12-17', 'newer snapshot without pipeline data is skipped');

  -- latest snapshot WITH pipeline data wins
  perform public.record_noest_snapshot(p_date => '2026-12-18', p_delivered_count => 23, p_cod_delivered => 99000,
    p_uncollected_total => 1000, p_fees => 100, p_net_to_collect => 900,
    p_in_transit_count => 8, p_in_transit_value => 20000, p_noest_delivered => 9, p_noest_returned => 1);
  perform public.record_noest_snapshot(p_date => '2026-12-14', p_delivered_count => 5, p_cod_delivered => 50000,
    p_uncollected_total => 0, p_fees => 0, p_net_to_collect => 0,
    p_in_transit_count => 99, p_in_transit_value => 99000, p_noest_delivered => 1, p_noest_returned => 9);
  select * into p from public.finance_pipeline;
  perform test.ok(p.snapshot_date = '2026-12-18' and p.in_transit_count = 8 and p.delivery_rate = 0.9 and p.estimated_income = 18000,
    'latest snapshot with pipeline data wins, even if an older day is saved later');
  perform test.ok((select count(*) from public.finance_pipeline) = 1, 'pipeline returns at most one row');

  -- 0 delivered and 0 returned: rate and estimate are null, not an error
  perform public.record_noest_snapshot(p_date => '2026-12-19', p_delivered_count => 0, p_cod_delivered => 99000,
    p_uncollected_total => 0, p_fees => 0, p_net_to_collect => 0,
    p_in_transit_count => 3, p_in_transit_value => 9000, p_noest_delivered => 0, p_noest_returned => 0);
  select * into p from public.finance_pipeline;
  perform test.ok(p.snapshot_date = '2026-12-19' and p.delivery_rate is null and p.estimated_income is null, '0 delivered and 0 returned gives null rate, no divide-by-zero');

  -- partial data: counts missing -> rate null
  perform public.record_noest_snapshot(p_date => '2026-12-20', p_delivered_count => 0, p_cod_delivered => 99000,
    p_uncollected_total => 0, p_fees => 0, p_net_to_collect => 0, p_in_transit_count => 3, p_in_transit_value => 9000);
  select * into p from public.finance_pipeline;
  perform test.ok(p.snapshot_date = '2026-12-20' and p.in_transit_value = 9000 and p.delivery_rate is null and p.estimated_income is null,
    'pipeline data without delivered/returned counts gives null rate');

  perform test.raises($q$select public.record_noest_snapshot(p_date => '2026-12-21', p_delivered_count => 0, p_cod_delivered => 0,
    p_uncollected_total => 0, p_fees => 0, p_net_to_collect => 0, p_in_transit_count => -1)$q$, 'negative pipeline number refused');
  perform test.ok((select coalesce(sum(balance), 0) from public.debt_balances) = debts_before, 'pipeline snapshots leave debt balances alone');
end $$;

-- access: operator and anon cannot read the pipeline or call the snapshot function
set role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000b002","role":"authenticated"}', false);
do $$ begin
  perform test.ok(not exists (select 1 from public.finance_pipeline), 'operator sees no pipeline rows (RLS)');
  perform test.raises($q$select public.record_noest_snapshot(p_date => '2026-12-22', p_delivered_count => 0, p_cod_delivered => 0,
    p_uncollected_total => 0, p_fees => 0, p_net_to_collect => 0, p_in_transit_count => 1)$q$, 'operator cannot record a snapshot');
end $$;
reset role;
set role anon;
do $$ begin
  perform test.raises('select * from public.finance_pipeline', 'anon cannot read the pipeline', '42501');
  perform test.raises($q$select public.record_noest_snapshot('2026-12-22', 0, 0, 0, 0, 0)$q$, 'anon cannot record a snapshot', '42501');
end $$;
reset role;
