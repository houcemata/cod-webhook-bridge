-- ARCO: Page's monthly pay accrues into her debt and counts as a profit cost.
-- NOT APPLIED. Run only after the owner approves this exact migration.
-- Needs supabase-money.sql and supabase-debt-schedule.sql (both live).
--
-- Rules
--   * ws_settings.page_monthly_pay (default 20,000 DA; NULL = no accrual) is credited in full to the Page
--     debt on the LAST day of each month, from the month of ws_settings.page_pay_from (default 1 Dec 2026),
--     once that day has arrived (Algiers date). Computed, like the confirmatrice accrual: no ledger rows.
--   * profit_by_day counts the same amount on the same day (new column "page", inside money_out and net).
--   * "employees payment / page" now pays down the Page debt and leaves profit (like wail/jouda/confirmatrice).
--   * Changing page_monthly_pay re-prices every accrued month (it is a rate, not a history). Use set_page_pay.

begin;

-- Page payments logged before this migration counted in profit as "other". Accruing her pay on top would
-- count her twice, so stop if any exist (live had none on 2026-12-15); void and re-log them first.
do $$ begin
  if exists (select 1 from public.business_transactions
             where person = 'page' and voided_at is null and bucket is not null) then
    raise exception 'page payments already counted in profit exist; void and re-log them first';
  end if;
  if not exists (select 1 from public.debt_creditors where lower(name) = 'page') then
    raise exception 'Page creditor missing (supabase-debt-schedule.sql first)';
  end if;
end $$;

alter table public.ws_settings
  add column page_monthly_pay numeric(12,2) default 20000 check (page_monthly_pay >= 0),
  add column page_pay_from date not null default '2026-12-01' check (extract(day from page_pay_from) = 1);

update public.money_categories
set how = 'Wail, Jouda, confirmatrice, page: pays down their debt, not in profit (batches, deliveries and the monthly page accrual already count their pay). Zizou: profit as other.'
where key = 'employees payment';

-- One row per month whose last day is on or before p_to (default: today in Algiers).
create or replace function public.page_accruals(p_to date default null)
returns table (day date, amount numeric)
language sql stable security invoker set search_path = '' as $$
  select (m + interval '1 month' - interval '1 day')::date, s.page_monthly_pay
  from public.ws_settings s,
       generate_series(s.page_pay_from, coalesce(p_to, public.money_today()), interval '1 month') m
  where s.id and s.page_monthly_pay > 0
    and (m + interval '1 month' - interval '1 day')::date <= coalesce(p_to, public.money_today())
$$;

create or replace function public.set_page_pay(p_amount numeric, p_from date default null)
returns jsonb language plpgsql security invoker set search_path = '' as $$
begin
  perform public.ws_assert_admin();
  if p_amount < 0 then raise exception 'p_amount must be >= 0 (NULL stops the accrual)'; end if;
  update public.ws_settings
  set page_monthly_pay = p_amount,
      page_pay_from = coalesce(date_trunc('month', p_from)::date, page_pay_from),
      updated_at = now()
  where id;
  return jsonb_build_object(
    'page_monthly_pay', (select page_monthly_pay from public.ws_settings where id),
    'page_pay_from', (select page_pay_from from public.ws_settings where id),
    'debt', (select to_jsonb(d) from public.debt_balances d where lower(d.name) = 'page'));
end $$;

create or replace view public.debt_balances with (security_invoker = true) as
with ca as (select coalesce(sum(amount), 0) as total, max(day) as last_day from public.confirmatrice_accruals),
pa as (select coalesce(sum(amount), 0) as total, max(day) as last_day from public.page_accruals())
select c.id as creditor_id, c.name, c.kind, c.active,
  coalesce(sum(l.amount) filter (where l.entry_type = 'opening'), 0) as opening,
  coalesce(sum(l.amount) filter (where l.entry_type = 'accrual'), 0)
    + case lower(c.name) when 'confirmatrice' then max(ca.total) when 'page' then max(pa.total) else 0 end as accrued,
  coalesce(sum(l.amount) filter (where l.entry_type = 'payment'), 0) as paid,
  coalesce(sum(case l.entry_type when 'payment' then -l.amount else l.amount end), 0)
    + case lower(c.name) when 'confirmatrice' then max(ca.total) when 'page' then max(pa.total) else 0 end as balance,
  case lower(c.name) when 'confirmatrice' then greatest(max(l.date), max(ca.last_day))
                     when 'page' then greatest(max(l.date), max(pa.last_day)) else max(l.date) end as last_entry
from public.debt_creditors c
cross join ca cross join pa
left join public.debt_ledger l on l.creditor_id = c.id
group by c.id;

-- ---------------------------------------------------------------- profit_by_day (adds the page column)
-- Same as supabase-money.sql, plus Page's monthly pay on the month's last day (in money_out and net).
drop function public.profit_by_day(date, date);
create function public.profit_by_day(p_from date, p_to date)
returns table (day date, has_snapshot boolean, has_expenses boolean, snapshot_gap_days int, counter_reset boolean, baseline boolean,
  cod_in numeric, payouts numeric, orders_delivered_value numeric,
  ads numeric, materials numeric, packaging numeric, shipping numeric, other numeric,
  expenses numeric, production numeric, money_out numeric, net numeric, confirmatrice numeric, delivered_orders int, page numeric)
language sql stable security invoker set search_path = '' as $$
  with days as (select d::date as day from generate_series(p_from, p_to, interval '1 day') d),
  snap as (
    select s.date, s.cod_delivered,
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
    select d.day, sn.date as sdate, sn.prev_cod, sn.prev_date, sn.cod_delivered, ex.*, lg.date as lgdate,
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
    case when r.sdate is null or r.prev_cod is null then null
         when r.cod_delivered < r.prev_cod then r.cod_delivered
         else r.cod_delivered - r.prev_cod end,
    coalesce(r.pay_total, 0), coalesce(r.dv_total, 0),
    r.ads, r.materials, r.packaging, r.shipping, r.other,
    coalesce(r.total, 0), coalesce(r.prod_total, 0),
    coalesce(r.total, 0) + coalesce(r.prod_total, 0) + r.conf + r.pgc,
    case when r.sdate is null or r.prev_cod is null then null
         else (case when r.cod_delivered < r.prev_cod then r.cod_delivered
                    else r.cod_delivered - r.prev_cod end) - coalesce(r.total, 0) - coalesce(r.prod_total, 0) - r.conf - r.pgc end,
    r.conf, r.dv_n, r.pgc
  from rows r
  order by r.day;
$$;

-- ---------------------------------------------------------------- page payments pay down her debt
create or replace function public.log_transaction(p_date date, p_category text, p_amount numeric,
  p_note text default null, p_person text default null, p_exclude_from_budget boolean default false)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare c public.money_categories; v_person text; v_bucket text; v_cred text; v_cred_id bigint; v_led bigint;
        t public.business_transactions;
begin
  perform public.ws_assert_admin();
  if p_date is null then raise exception 'p_date required'; end if;
  if coalesce(p_amount, 0) <= 0 then raise exception 'p_amount must be > 0'; end if;
  select * into c from public.money_categories where key = lower(btrim(p_category));
  if not found then
    raise exception 'unknown category %, use one of: %', p_category,
      (select string_agg(key, ', ' order by sort) from public.money_categories) using errcode = 'P0002';
  end if;
  v_person := nullif(lower(btrim(p_person)), '');
  if c.key = 'employees payment' then
    if v_person is null then raise exception 'p_person required: confirmatrice, page, jouda, wail or zizou'; end if;
    if v_person not in ('confirmatrice','page','jouda','wail','zizou') then raise exception 'unknown person %', p_person; end if;
  elsif v_person is not null then
    raise exception 'p_person only goes with employees payment';
  end if;
  v_bucket := c.bucket; v_cred := c.creditor;
  if v_person in ('wail','jouda','confirmatrice','page') then v_bucket := null; v_cred := initcap(v_person); end if;
  if v_cred is not null then
    v_cred_id := public.ws_creditor_id(v_cred);
    insert into public.debt_ledger (creditor_id, date, entry_type, amount, category, note)
    values (v_cred_id, p_date, 'payment', p_amount, 'payment',
            'money tab: ' || c.key || coalesce(', ' || nullif(btrim(p_note), ''), ''))
    returning id into v_led;
  end if;
  insert into public.business_transactions (date, category, kind, amount, bucket, person, note,
    exclude_from_budget, debt_ledger_id, booked_at)
  values (p_date, c.key, c.kind, p_amount, v_bucket, v_person, nullif(btrim(p_note), ''),
    coalesce(p_exclude_from_budget, false), v_led, public.money_booked_at(p_date))
  returning * into t;
  return jsonb_build_object('transaction', to_jsonb(t),
    'debt', (select to_jsonb(d) from public.debt_balances d where d.creditor_id = v_cred_id),
    'cash', (select to_jsonb(m) from public.money_cash m));
end $$;

-- ---------------------------------------------------------------- grants
revoke all on function public.page_accruals(date), public.set_page_pay(numeric, date), public.profit_by_day(date, date) from public, anon;
grant execute on function public.page_accruals(date), public.set_page_pay(numeric, date), public.profit_by_day(date, date) to authenticated;
revoke all on public.debt_balances from anon;
grant select on public.debt_balances to authenticated;

commit;
