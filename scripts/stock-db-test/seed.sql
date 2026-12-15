-- Fake but realistic data for local UI checks. Local only.
\set ON_ERROR_STOP 1
set role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000a001","role":"authenticated"}', false);
select public.set_opening_balance('Print', 150000, '2026-11-01', 'counted with the printer');
select public.set_opening_balance('Wail', 42000, '2026-11-01');
select public.set_opening_balance('Jouda', 38500, '2026-11-01');
select public.set_opening_balance('Autocollant', 21000, '2026-11-01');
select public.adjust_stock('board_m', 400, 'opening count');
select public.adjust_stock('autocollant', 300, 'opening count');
do $$ declare d date; i int := 0; begin
  for d in select generate_series('2026-11-02'::date, '2026-12-15'::date, '1 day')::date loop
    continue when extract(dow from d) in (5);          -- Friday off
    i := i + 1;
    continue when i % 4 = 0;                           -- some days nothing printed
    perform public.record_production_batch(d, round((8 + (i * 7) % 18 + 0.5)::numeric, 1), 8 + (i * 5) % 14, 3 + (i * 3) % 9,
      case when i % 5 = 0 then array['wail'] when i % 7 = 0 then array['jouda'] else array['wail','jouda'] end,
      case when i % 3 = 0 then 'jouda' when i % 4 = 1 then 'wail' end,
      case when i % 6 = 0 then 'Rush order for Oran' end);
  end loop;
end $$;
select public.record_purchase('2026-11-20', 'Autocollant', 'materials', 28000, 0, 'autocollant', 100, '100 m roll');
select public.record_purchase('2026-12-04', 'Autocollant', 'materials', 28000, 10000, 'autocollant', 100, '100 m roll');
select public.record_purchase('2026-12-08', 'Menuiserie Benali', 'materials', 36000, 20000, 'board_m', 300, 'MDF M boards');
select public.record_purchase('2026-12-10', 'Emballage Sétif', 'packaging', 9500, 9500);
select public.record_payment('2026-11-30', 'Print', 60000, 'cash');
select public.record_payment('2026-12-07', 'Wail', 15000);
select public.record_payment('2026-12-07', 'Jouda', 15000);
select public.record_payment('2026-12-12', 'Autocollant', 30000);
do $$ declare d date; cod numeric := 2400000; k int := 0; begin
  for d in select generate_series('2026-12-01'::date, '2026-12-15'::date, '1 day')::date loop
    k := k + 1;
    cod := cod + 38000 + (k * 9100) % 52000;
    if d not in ('2026-12-06','2026-12-11') then
      perform public.record_noest_snapshot(d, 600 + k * 14, cod, 210000 + (k * 7300) % 90000, 18000 + k * 400, 182000 + (k * 6100) % 80000, 4200,
        case when k % 5 = 0 then jsonb_build_array(jsonb_build_object('id', 'NST-PAY-' || to_char(d, 'MMDD'), 'date', d, 'amount', 250000 + k * 1000)) else '[]'::jsonb end);
    end if;
    if d not in ('2026-12-03','2026-12-09','2026-12-14') then
      perform public.record_daily_expenses(d, 14000 + (k * 1300) % 9000, case when k % 4 = 0 then 3500 end, 1800, 0, case when k % 6 = 0 then 2500 end);
    end if;
  end loop;
end $$;
reset role;
-- orders for the pipeline view
insert into public.orders (order_id, prix_total, status, updated_at)
select 'ORD-' || g, 3200 + (g % 6) * 450,
  (array['shipping','shipping','attempt_1','attempt_2','delivered','delivered','delivered','returned','shipped'])[1 + g % 9]::public.order_status,
  now() - make_interval(days => (g % 40))
from generate_series(1, 900) g;
insert into public.order_history (order_id, new_status, changed_at)
select order_id, status::text, (updated_at at time zone 'UTC') from public.orders where status in ('delivered','returned');
