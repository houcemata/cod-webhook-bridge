-- ARCO: profit counts what Noest DELIVERED that day after fees, not the rise in collected cash.
-- NOT APPLIED. Run only after the owner approves this exact migration.
-- Needs supabase-noest-pipeline.sql and supabase-page-pay.sql (both live).
--
-- Why: noest_snapshots.cod_delivered is now a running total of cash COLLECTED from Noest (15 Dec = 296,881),
-- so its daily rise is cash, not earnings. profit_by_day read that rise as money in.
--
-- Change
--   * noest_snapshots.delivered_net: that day's delivered COD after Noest fees (null = not reported).
--   * record_noest_snapshot gets p_delivered_net (default null, last param); every old call works as before,
--     and leaving it out keeps what the day already had.
--   * profit_by_day: cod_in = delivered_net of that day's snapshot (null when missing), net = cod_in - costs.
--     Same columns, so the Finances and Overview profit read the new money in.
--   * The investor 10% keeps the cash basis: the old function is kept as profit_by_day_cash and investor_month uses it.
--   * finance_pipeline / finance_summary are not touched.
--   * PROPOSED backfill: 15 Dec delivered_net = 172,270 (COD 197,050 - fees 24,780, from STOKO's raw note).

begin;

alter table public.noest_snapshots
  add column delivered_net numeric(14,2) check (delivered_net >= 0);

-- PROPOSED: 15 Dec from the raw note on that snapshot. Only fills an empty value.
update public.noest_snapshots set delivered_net = 172270
where date = '2026-12-15' and delivered_net is null;

-- ---------------------------------------------------------------- record_noest_snapshot: + p_delivered_net
drop function public.record_noest_snapshot(date, int, numeric, numeric, numeric, numeric, numeric, jsonb, jsonb, int, numeric, int, int);

create function public.record_noest_snapshot(
  p_date date, p_delivered_count int, p_cod_delivered numeric, p_uncollected_total numeric,
  p_fees numeric, p_net_to_collect numeric, p_owed_to_noest numeric default 0,
  p_payouts jsonb default '[]'::jsonb, p_raw jsonb default null,
  p_in_transit_count int default null, p_in_transit_value numeric default null,
  p_noest_delivered int default null, p_noest_returned int default null,
  p_delivered_net numeric default null)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare sn public.noest_snapshots; n int;
begin
  perform public.ws_assert_admin();
  if p_date is null then raise exception 'p_date required'; end if;
  if least(p_in_transit_count, p_in_transit_value, p_noest_delivered, p_noest_returned, p_delivered_net) < 0 then
    raise exception 'pipeline numbers must be >= 0';
  end if;
  insert into public.noest_snapshots as t (date, delivered_count, cod_delivered, uncollected_total, fees,
    net_to_collect, owed_to_noest, raw, updated_at,
    in_transit_count, in_transit_value, noest_delivered, noest_returned, delivered_net)
  values (p_date, coalesce(p_delivered_count, 0), coalesce(p_cod_delivered, 0), coalesce(p_uncollected_total, 0),
    coalesce(p_fees, 0), coalesce(p_net_to_collect, 0), coalesce(p_owed_to_noest, 0), p_raw, now(),
    p_in_transit_count, p_in_transit_value, p_noest_delivered, p_noest_returned, p_delivered_net)
  on conflict (date) do update set delivered_count = excluded.delivered_count, cod_delivered = excluded.cod_delivered,
    uncollected_total = excluded.uncollected_total, fees = excluded.fees, net_to_collect = excluded.net_to_collect,
    owed_to_noest = excluded.owed_to_noest, raw = coalesce(excluded.raw, t.raw), updated_at = now(),
    -- a pipeline number left out (null) keeps what that day already had
    in_transit_count = coalesce(excluded.in_transit_count, t.in_transit_count),
    in_transit_value = coalesce(excluded.in_transit_value, t.in_transit_value),
    noest_delivered  = coalesce(excluded.noest_delivered, t.noest_delivered),
    noest_returned   = coalesce(excluded.noest_returned, t.noest_returned),
    delivered_net    = coalesce(excluded.delivered_net, t.delivered_net)
  returning * into sn;

  insert into public.noest_payout_receipts as t (payout_id, date, amount, updated_at)
  select p->>'id', (p->>'date')::date, (p->>'amount')::numeric, now()
  from jsonb_array_elements(coalesce(p_payouts, '[]'::jsonb)) p
  on conflict (payout_id) do update set date = excluded.date, amount = excluded.amount, updated_at = now();
  get diagnostics n = row_count;

  return jsonb_build_object('snapshot', to_jsonb(sn), 'payouts_upserted', n);
end $$;

revoke all on function public.record_noest_snapshot(date, int, numeric, numeric, numeric, numeric, numeric, jsonb, jsonb, int, numeric, int, int, numeric) from public, anon;
grant execute on function public.record_noest_snapshot(date, int, numeric, numeric, numeric, numeric, numeric, jsonb, jsonb, int, numeric, int, int, numeric) to authenticated, service_role;

-- ---------------------------------------------------------------- profit_by_day: money in = delivered after fees
-- Same as supabase-page-pay.sql except cod_in and net. snapshot_gap_days / counter_reset / baseline still
-- describe the collected running total (cod_delivered) and no longer feed profit.
-- The investor's 10% stays on CASH profit (owner, 15 Dec): keep today's function as profit_by_day_cash
-- (money in = daily rise in collected cod_delivered) and point investor_month at it. investor_months and
-- close_investor_month go through investor_month; locked months are ledger rows and do not change.
alter function public.profit_by_day(date, date) rename to profit_by_day_cash;

create or replace function public.investor_month(p_month date)
returns jsonb language plpgsql stable security invoker set search_path = '' as $$
declare s public.ws_settings; m date := date_trunc('month', p_month)::date; last date; f date; t date;
        today date := public.money_today(); base numeric; missing int; days int; cl public.investor_closes;
begin
  perform public.ws_assert_admin();
  select * into s from public.ws_settings where id;
  last := (m + interval '1 month' - interval '1 day')::date;
  f := greatest(m, s.investor_from);
  t := least(last, today);
  if f > last or f > t then
    return jsonb_build_object('month', m, 'from', f, 'status', case when f > last then 'not covered' else 'not started' end,
      'share', 0, 'base', 0, 'missing_days', 0);
  end if;
  select coalesce(sum(coalesce(p.cod_in, 0)), 0) - coalesce(sum(p.money_out), 0),
         count(*) filter (where not p.has_snapshot or not p.has_expenses or p.cod_in is null), count(*)
    into base, missing, days
  from public.profit_by_day_cash(f, t) p;
  select * into cl from public.investor_closes where month = m;
  return jsonb_build_object('month', m, 'from', f, 'to', t, 'days', days, 'rate', s.investor_rate,
    'base', base, 'missing_days', missing, 'loss_not_carried', base < 0,
    'share', round(greatest(base, 0) * s.investor_rate, 2),
    'status', case when cl.month is not null then 'locked' when last < today then 'due (unlocked)' else 'running' end,
    'locked_share', cl.share, 'locked_base', cl.base);
end $$;

create function public.profit_by_day(p_from date, p_to date)
returns table (day date, has_snapshot boolean, has_expenses boolean, snapshot_gap_days int, counter_reset boolean, baseline boolean,
  cod_in numeric, payouts numeric, orders_delivered_value numeric,
  ads numeric, materials numeric, packaging numeric, shipping numeric, other numeric,
  expenses numeric, production numeric, money_out numeric, net numeric, confirmatrice numeric, delivered_orders int, page numeric)
language sql stable security invoker set search_path = '' as $$
  with days as (select d::date as day from generate_series(p_from, p_to, interval '1 day') d),
  snap as (
    select s.date, s.cod_delivered, s.delivered_net,
           lag(s.cod_delivered) over (order by s.date) as prev_cod,
           lag(s.date) over (order by s.date) as prev_date
    from public.noest_snapshots s where s.date <= p_to),
  exp as (
    select e.date, sum(e.amount) total,
      sum(e.amount) filter (where e.category = 'ads') ads,
      sum(e.amount) filter (where e.category = 'materials') materials,
      sum(e.amount) filter (where e.category = 'packaging') packaging,
      sum(e.amount) filter (where e.category = 'shipping') shipping,
      sum(e.amount) filter (where e.category = 'other') other
    from public.daily_expenses e where e.date between p_from and p_to group by e.date),
  logged as (select b.date from public.business_transactions b
             where b.kind = 'expense' and b.voided_at is null and b.date between p_from and p_to group by b.date),
  prod as (select b.date, sum(b.print_debt + b.wail_debt + b.jouda_debt) total
           from public.ws_batches b where b.date between p_from and p_to group by b.date),
  pay as (select r.date, sum(r.amount) total from public.noest_payout_receipts r
          where r.date between p_from and p_to group by r.date),
  deliv as (
    select x.date, sum(x.prix_total) total, count(*)::int n from (
      select distinct on (o.order_id) o.prix_total,
             (h.changed_at at time zone 'UTC' at time zone 'Africa/Algiers')::date as date
      from public.order_history h join public.orders o on o.order_id = h.order_id
      where h.new_status = 'delivered' and o.status::text = 'delivered'
        and h.changed_at >= (p_from::timestamp - interval '1 day') and h.changed_at < (p_to::timestamp + interval '2 days')
      order by o.order_id, h.changed_at desc) x
    group by x.date),
  pg as (select a.day, a.amount from public.page_accruals(least(p_to, public.money_today())) a where a.day between p_from and p_to),
  cf as (select s.confirmatrice_rate r, s.confirmatrice_profit_from f from public.ws_settings s where s.id),
  rows as (
    select d.day, sn.date as sdate, sn.prev_cod, sn.prev_date, sn.cod_delivered, sn.delivered_net as dnet, ex.*, lg.date as lgdate,
      pr.total as prod_total, pa.total as pay_total, dv.total as dv_total, coalesce(dv.n, 0) as dv_n,
      case when d.day >= cf.f then coalesce(dv.n, 0) * cf.r else 0 end as conf,
      coalesce(pg.amount, 0) as pgc
    from days d
    cross join cf
    left join snap sn on sn.date = d.day
    left join exp ex on ex.date = d.day
    left join logged lg on lg.date = d.day
    left join prod pr on pr.date = d.day
    left join pay pa on pa.date = d.day
    left join deliv dv on dv.date = d.day
    left join pg on pg.day = d.day)
  select r.day, r.sdate is not null, r.lgdate is not null,
    case when r.prev_date is not null then (r.sdate - r.prev_date) end,
    coalesce(r.cod_delivered < r.prev_cod, false),
    r.sdate is not null and r.prev_cod is null,
    r.dnet,
    coalesce(r.pay_total, 0), coalesce(r.dv_total, 0),
    r.ads, r.materials, r.packaging, r.shipping, r.other,
    coalesce(r.total, 0), coalesce(r.prod_total, 0),
    coalesce(r.total, 0) + coalesce(r.prod_total, 0) + r.conf + r.pgc,
    r.dnet - coalesce(r.total, 0) - coalesce(r.prod_total, 0) - r.conf - r.pgc,
    r.conf, r.dv_n, r.pgc
  from rows r
  order by r.day;
$$;

revoke all on function public.profit_by_day(date, date), public.profit_by_day_cash(date, date), public.investor_month(date) from public, anon;
grant execute on function public.profit_by_day(date, date), public.profit_by_day_cash(date, date), public.investor_month(date) to authenticated;

commit;
