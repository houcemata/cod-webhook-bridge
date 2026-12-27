-- ARCO pipeline from Noest: finance_pipeline reads Noest snapshots instead of the CRM orders table.
-- NOT APPLIED. Run only after the owner approves this exact migration.
-- Needs supabase-stock-finance.sql and supabase-money.sql (both live).
-- Touches no balances and no existing rows. Existing snapshots get the new columns as null.

begin;

-- ---------------------------------------------------------------- snapshot columns (nullable: null = not reported)
alter table public.noest_snapshots
  add column in_transit_count int           check (in_transit_count >= 0),
  add column in_transit_value numeric(14,2) check (in_transit_value >= 0),
  add column noest_delivered  int           check (noest_delivered >= 0),
  add column noest_returned   int           check (noest_returned >= 0);

-- ---------------------------------------------------------------- record_noest_snapshot: 4 new optional params
-- The signature changes, so drop and recreate. Same body as before for the old params, same
-- security (invoker, search_path ''), same grants (postgres, authenticated, service_role).
drop function public.record_noest_snapshot(date, int, numeric, numeric, numeric, numeric, numeric, jsonb, jsonb);

create function public.record_noest_snapshot(
  p_date date, p_delivered_count int, p_cod_delivered numeric, p_uncollected_total numeric,
  p_fees numeric, p_net_to_collect numeric, p_owed_to_noest numeric default 0,
  p_payouts jsonb default '[]'::jsonb, p_raw jsonb default null,
  p_in_transit_count int default null, p_in_transit_value numeric default null,
  p_noest_delivered int default null, p_noest_returned int default null)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare sn public.noest_snapshots; n int;
begin
  perform public.ws_assert_admin();
  if p_date is null then raise exception 'p_date required'; end if;
  if least(p_in_transit_count, p_in_transit_value, p_noest_delivered, p_noest_returned) < 0 then
    raise exception 'pipeline numbers must be >= 0';
  end if;
  insert into public.noest_snapshots as t (date, delivered_count, cod_delivered, uncollected_total, fees,
    net_to_collect, owed_to_noest, raw, updated_at,
    in_transit_count, in_transit_value, noest_delivered, noest_returned)
  values (p_date, coalesce(p_delivered_count, 0), coalesce(p_cod_delivered, 0), coalesce(p_uncollected_total, 0),
    coalesce(p_fees, 0), coalesce(p_net_to_collect, 0), coalesce(p_owed_to_noest, 0), p_raw, now(),
    p_in_transit_count, p_in_transit_value, p_noest_delivered, p_noest_returned)
  on conflict (date) do update set delivered_count = excluded.delivered_count, cod_delivered = excluded.cod_delivered,
    uncollected_total = excluded.uncollected_total, fees = excluded.fees, net_to_collect = excluded.net_to_collect,
    owed_to_noest = excluded.owed_to_noest, raw = coalesce(excluded.raw, t.raw), updated_at = now(),
    -- a pipeline number left out (null) keeps what that day already had
    in_transit_count = coalesce(excluded.in_transit_count, t.in_transit_count),
    in_transit_value = coalesce(excluded.in_transit_value, t.in_transit_value),
    noest_delivered  = coalesce(excluded.noest_delivered, t.noest_delivered),
    noest_returned   = coalesce(excluded.noest_returned, t.noest_returned)
  returning * into sn;

  insert into public.noest_payout_receipts as t (payout_id, date, amount, updated_at)
  select p->>'id', (p->>'date')::date, (p->>'amount')::numeric, now()
  from jsonb_array_elements(coalesce(p_payouts, '[]'::jsonb)) p
  on conflict (payout_id) do update set date = excluded.date, amount = excluded.amount, updated_at = now();
  get diagnostics n = row_count;

  return jsonb_build_object('snapshot', to_jsonb(sn), 'payouts_upserted', n);
end $$;

revoke all on function public.record_noest_snapshot(date, int, numeric, numeric, numeric, numeric, numeric, jsonb, jsonb, int, numeric, int, int) from public, anon;
grant execute on function public.record_noest_snapshot(date, int, numeric, numeric, numeric, numeric, numeric, jsonb, jsonb, int, numeric, int, int) to authenticated, service_role;

-- ---------------------------------------------------------------- pipeline from the latest Noest snapshot with pipeline data
-- finance_summary reads finance_pipeline, so both are dropped and recreated.
drop view public.finance_summary;
drop view public.finance_pipeline;

-- One row: the latest snapshot (by date) that has any pipeline number. No rows = no Noest pipeline data yet.
-- Rate = noest_delivered / (noest_delivered + noest_returned); null when either is missing or both are 0.
create view public.finance_pipeline with (security_invoker = true) as
select s.date as snapshot_date,
  s.updated_at as snapshot_taken_at,
  s.in_transit_count,
  s.in_transit_value,
  s.noest_delivered,
  s.noest_returned,
  round(s.noest_delivered::numeric / nullif(s.noest_delivered + s.noest_returned, 0), 4) as delivery_rate,
  round(s.in_transit_value * s.noest_delivered::numeric / nullif(s.noest_delivered + s.noest_returned, 0), 0) as estimated_income
from public.noest_snapshots s
where s.in_transit_count is not null or s.in_transit_value is not null
   or s.noest_delivered is not null or s.noest_returned is not null
order by s.date desc
limit 1;

-- Unchanged from supabase-stock-finance.sql.
create view public.finance_summary with (security_invoker = true) as
with n as (select * from public.noest_snapshots order by date desc limit 1)
select
  (select coalesce(sum(balance), 0) from public.debt_balances) as debts_total,
  coalesce((select owed_to_noest from n), 0) as owed_to_noest,
  (select coalesce(sum(balance), 0) from public.debt_balances) + coalesce((select owed_to_noest from n), 0) as owed_total,
  coalesce((select net_to_collect from n), 0) as net_to_collect,
  (select estimated_income from public.finance_pipeline) as pipeline_estimate,
  coalesce((select net_to_collect from n), 0) + coalesce((select estimated_income from public.finance_pipeline), 0) as coming_in_total,
  (select date from n) as snapshot_date;

revoke all on public.finance_pipeline, public.finance_summary from anon;
grant select on public.finance_pipeline, public.finance_summary to authenticated;

commit;
