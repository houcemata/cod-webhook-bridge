-- Page accrues from November so the local screens show one arrived month (30 Nov).
update public.ws_settings set page_pay_from = '2026-11-01' where id;
-- Fake money data for local UI checks (runs after seed.sql). Local only.
\set ON_ERROR_STOP 1
set role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000a001","role":"authenticated"}', false);
select public.set_opening_balance('Confirmatrice', 99600, '2026-12-15', '664 deliveries Dec 1-15');
select public.set_opening_balance('Investor', 29688, '2026-12-15', 'share Dec 1-15');
-- history from Wallet (before the anchor): Nov 1 .. Dec 14, BUSINESS ARCO only
select public.import_wallet_csv((
  select jsonb_agg(jsonb_build_object('account', 'BUSINESS ARCO', 'currency', 'DZD', 'transfer', 'false',
     'category', c, 'type', t, 'amount', a::text, 'note', nt, 'date', to_char(d + time '11:00', 'YYYY-MM-DD"T"HH24:MI:SS".000Z"')))
  from (
    select d::date, x.c, x.t, x.a, x.nt from generate_series('2026-11-01'::date, '2026-12-14'::date, '1 day') d,
    lateral (values
      ('usdt', 'Expense', 90000 + (extract(day from d)::int * 3700) % 60000, ''),
      ('Papier bulle', 'Expense', case when extract(dow from d) in (0, 3) then 7800 end, 'carton'),
      ('Miscellaneous', 'Expense', 600 + (extract(day from d)::int * 170) % 1500, 'mazot'),
      ('Income', 'Income', case when extract(dow from d) in (1, 4) then 180000 + (extract(day from d)::int * 5300) % 90000 end, 'noest payout'),
      ('Mdf', 'Expense', case when extract(day from d) in (4, 18) then 36000 end, ''),
      ('print', 'Expense', case when extract(day from d) in (7, 21) then 60000 end, ''),
      ('employees payment', 'Expense', case when extract(dow from d) = 4 then 15000 end, 'weekly')
    ) x(c, t, a, nt)
    where x.a is not null and d::date not in ('2026-12-03', '2026-12-09', '2026-12-14')) r));  -- leave the unlogged days unlogged
-- today, after the anchor (the 15 Dec example from Wallet)
select public.log_transaction(public.money_today(), 'income', 214500, 'noest payout');
select public.log_transaction(public.money_today(), 'carton', 7800, 'papier bulle');
select public.log_transaction(public.money_today(), 'usdt', 130000);
select public.log_transaction(public.money_today(), 'misc', 1300, 'mazot');
select public.log_transaction(public.money_today(), 'employees payment', 8000, null, 'page');
select public.log_transaction(public.money_today(), 'print payment', 40000, 'cash to printer');
select public.set_budget('2026-11-01', 2400000, false);
select public.set_budget('2026-12-01', 2600000, true);
reset role;

-- Finances screen: delivered after fees per day (supabase-profit-delivered.sql), today's Noest numbers like
-- live on 15 Dec, and the XXL boards under their alert level so the stock strip shows red.
reset role;
update public.noest_snapshots set delivered_net = 150000 + (extract(day from date)::int * 7700) % 60000
where date between '2026-12-01' and public.money_today() - 1;
set role authenticated;
select public.record_noest_snapshot(public.money_today(), 46, 2950000, 326550, 24780, 0, 0, '[]'::jsonb,
  '{"uncollected_count": 73}'::jsonb, 207, 863650, 1392, 682, p_delivered_net => 172270);
reset role;
update public.stock_items set quantity = least(quantity, low_stock_threshold - 2) where key = 'board_xxl';
