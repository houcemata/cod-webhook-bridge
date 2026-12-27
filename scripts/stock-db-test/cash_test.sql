-- Behaviour tests for supabase-cash-in-hand.sql. Local Postgres only.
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

-- the live 150,000 USDT entry, logged 16 Dec 15:39:10 Algiers, before the 16 Dec count (15:40)
insert into public.business_transactions (date, category, kind, amount, bucket, booked_at, created_at)
values ('2026-12-16', 'usdt', 'expense', 150000, 'ads', '2026-12-16 15:39:10+01', '2026-12-16 15:39:10+01');

do $$ begin
  perform test.ok((select count(*) from public.cash_counts) = 2, 'seed: 15 Dec and 16 Dec counts');
  perform test.ok((select relrowsecurity from pg_class where oid = 'public.cash_counts'::regclass), 'cash_counts has RLS on');
  perform test.ok(not has_table_privilege('anon', 'public.cash_counts', 'select') and not has_table_privilege('anon', 'public.cash_in_hand', 'select'), 'anon cannot read cash counts');
  perform test.ok(not has_function_privilege('anon', 'public.add_cash_count(date,numeric,numeric,numeric,numeric,timestamptz,text)', 'execute'), 'anon cannot call add_cash_count');
  perform test.ok((select bucket is null and kind = 'expense' from public.money_categories where key = 'personal'), 'personal category exists, expense, no profit bucket');
end $$;

set role anon;
select test.raises($$select * from public.cash_in_hand$$, 'anon select on cash_in_hand refused', '42501');
select test.raises($$select public.add_cash_count('2026-12-17', 1, 1, 1)$$, 'anon add_cash_count refused', '42501');
reset role;

insert into public.user_roles (user_id, role) values ('00000000-0000-0000-0000-00000000b002', 'operator') on conflict do nothing;
set role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000b002","role":"authenticated"}', false);
do $$ begin perform test.ok((select count(*) from public.cash_counts) = 0, 'non-admin sees no cash counts (RLS)'); end $$;
select test.raises($$select public.add_cash_count('2026-12-17', 1, 1, 1)$$, 'non-admin add_cash_count refused', '42501');
reset role;

set role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000a001","role":"authenticated"}', false);
do $$
declare c0 numeric := (select balance from public.money_cash); r jsonb; v_id bigint;
begin
  perform test.ok((select date = '2026-12-16' and total_in_hand = 2550000 and available = 50000 and car = 1000000 and savings = 1500000 and spent_since = 0
                   from public.cash_in_hand), 'latest count shown as counted: 2,550,000 = 50,000 + 1,000,000 + 1,500,000; the earlier USDT is not subtracted again');
  perform test.ok(c0 = 6764719 - 150000, 'business cash = anchor - 150,000 USDT');

  r := public.log_transaction(public.money_today(), 'personal', 20000, 'personal test');
  v_id := (r->'transaction'->>'id')::bigint;
  perform test.ok((select balance from public.money_cash) = c0, 'personal expense does not change business cash');
  perform test.ok((select money_out from public.profit_by_day(public.money_today(), public.money_today())) = 150000, 'personal expense not in profit (money_out still only the USDT)');
  perform test.ok((public.money_budget(public.money_today())->>'spent')::numeric = 150000, 'personal expense not in the budget spent');
  perform test.ok((select total_in_hand = 2530000 and available = 30000 and car = 1000000 and savings = 1500000 and expenses_since = 1 from public.cash_in_hand),
                  'personal expense comes out of available and total real cash; car and savings unchanged');

  perform public.log_transaction(public.money_today(), 'mdf', 10000);
  perform public.log_transaction(public.money_today(), 'print payment', 5000);
  perform public.log_transaction(public.money_today(), 'employees payment', 3000, null, 'wail');
  perform test.ok((select balance from public.money_cash) = c0 - 18000, 'business expenses (mdf, print payment, Wail payment) leave business cash');
  perform test.ok((select total_in_hand = 2512000 and available = 12000 and expenses_since = 4 from public.cash_in_hand), 'business expenses also leave available and total real cash');

  perform public.log_transaction(public.money_today(), 'income', 7000);
  perform test.ok((select balance from public.money_cash) = c0 - 18000 + 7000, 'income adds to business cash');
  perform test.ok((select total_in_hand = 2519000 and available = 19000 from public.cash_in_hand), 'logged income is added to available and total real cash in hand');

  perform public.void_transaction(v_id, 'test');
  perform test.ok((select total_in_hand = 2539000 and available = 39000 from public.cash_in_hand), 'voiding the personal expense puts real cash back');
  perform test.ok((select balance from public.money_cash) = c0 - 18000 + 7000, 'voiding the personal expense leaves business cash unchanged');

  perform public.log_transaction(public.money_today(), 'personal', 40000);
  perform test.ok((select available = -1000 and total_in_hand = 2499000 from public.cash_in_hand), 'available goes negative plainly; total follows');

  r := public.add_cash_count(public.money_today(), 100000, 1000000, 1500000);
  perform test.ok((r->>'total_in_hand')::numeric = 2600000, 'add_cash_count: total defaults to available + car + savings');
  perform test.ok((select available = 100000 and spent_since = 0 from public.cash_in_hand), 'a new count resets: earlier expenses are already in it');
  perform test.raises($q$select public.add_cash_count(public.money_today(), 1, 1, 1, 5)$q$, 'add_cash_count refuses a total that is not the sum');
  perform test.raises($q$select public.add_cash_count(public.money_today(), null, 1, 1)$q$, 'add_cash_count requires the parts');
  perform test.raises($q$insert into public.cash_counts (date, total_in_hand, available, car, savings) values ('2026-12-17', 9, 1, 1, 1)$q$, 'table refuses a total that is not the sum');
end $$;

-- income and collected Noest payouts raise real cash in hand
set role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000a001","role":"authenticated"}', false);
do $$
declare h record; c0 numeric;
begin
  insert into public.noest_snapshots (date, cod_delivered) values (public.money_today() - 1, 296881) on conflict (date) do update set cod_delivered = 296881;
  -- fresh count now: baseline = current cod_delivered
  perform public.add_cash_count(public.money_today(), 50000, 1000000, 1500000);
end $$;
reset role;
  update public.cash_counts set counted_at = counted_at - interval '1 hour' where id < (select max(id) from public.cash_counts);
  update public.cash_counts set counted_at = clock_timestamp() where id = (select max(id) from public.cash_counts);
set role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000a001","role":"authenticated"}', false);
do $$
declare h record; c0 numeric;
begin
  perform test.ok((select noest_collected = coalesce((select cod_delivered from public.noest_snapshots order by date desc limit 1), 0) from public.cash_counts order by id desc limit 1),
                  'add_cash_count saves the current Noest collected total');
  select * into h from public.cash_in_hand;
  perform test.ok(h.available = 50000 and h.total_in_hand = 2550000, 'fresh count shows counted values');
  c0 := (select balance from public.money_cash);

  perform public.log_transaction(public.money_today(), 'income', 30000, 'cash from a customer');
  select * into h from public.cash_in_hand;
  perform test.ok(h.available = 80000 and h.total_in_hand = 2580000 and h.income_since = 30000, 'logged income raises available and total real cash');
  perform test.ok(h.car = 1000000 and h.savings = 1500000, 'car and savings stay as counted');
  perform test.ok((select balance from public.money_cash) = c0 + 30000, 'logged income also adds to business cash');

  -- a new Noest payout: the running collected total rises by 100,000
  insert into public.noest_snapshots (date, cod_delivered) values (public.money_today(), coalesce((select cod_delivered from public.noest_snapshots order by date desc limit 1), 0) + 100000)
  on conflict (date) do update set cod_delivered = public.noest_snapshots.cod_delivered + 100000, updated_at = now();
  select * into h from public.cash_in_hand;
  perform test.ok(h.available = 180000 and h.total_in_hand = 2680000 and h.noest_collected_since = 100000, 'a collected Noest payout (cod_delivered rise) raises available and total');

  -- the same payout also logged as income, note names Noest: not counted twice
  perform public.log_transaction(public.money_today(), 'income', 100000, 'Noest payout received');
  select * into h from public.cash_in_hand;
  perform test.ok(h.available = 180000 and h.noest_collected_since = 100000 and h.income_since = 30000, 'a Noest payout logged as income (note names Noest) is not counted twice');

  -- spending still lowers it
  perform public.log_transaction(public.money_today(), 'personal', 10000);
  select * into h from public.cash_in_hand;
  perform test.ok(h.available = 170000 and h.total_in_hand = 2670000, 'expenses still lower available and total after income');

  -- counter reset: cod_delivered drops below the saved total -> no negative collection
  update public.noest_snapshots set cod_delivered = 1 where date = (select max(date) from public.noest_snapshots);
  select * into h from public.cash_in_hand;
  perform test.ok(h.noest_collected_since = 0 and h.available = 70000, 'a cod_delivered reset counts as 0 collected, not negative');

  -- a new count resets income and collections too
  perform public.add_cash_count(public.money_today(), 20000, 1000000, 1500000);
  select * into h from public.cash_in_hand;
  perform test.ok(h.available = 20000 and h.income_since = 0 and h.noest_collected_since = 0 and h.spent_since = 0, 'a new count resets: earlier income and payouts are already in it');
end $$;
reset role;

-- the seeded 16 Dec count: payouts collected before it (cod_delivered 296,881) are not added
do $$ begin
  perform test.ok((select noest_collected from public.cash_counts where date = '2026-12-16' and note like 'after 150,000%') = 296881, 'seed: 16 Dec count stores the 296,881 collected total');
end $$;
