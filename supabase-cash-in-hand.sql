-- ARCO real cash in hand counts + a "personal" spending category.
-- NOT APPLIED. Run only after the owner approves this exact migration.
-- Needs supabase-money.sql and supabase-page-pay.sql (both live).
-- Does not touch money_cash data or ws_settings. No existing transaction is changed.

begin;

-- ---------------------------------------------------------------- real cash in hand (counted by the owner)
create table public.cash_counts (
  id bigint generated always as identity primary key,
  date date not null,
  counted_at timestamptz not null default now(),   -- when the count was taken; expenses logged after this come off
  total_in_hand numeric(14,2) not null check (total_in_hand >= 0),
  available numeric(14,2) not null,
  car numeric(14,2) not null check (car >= 0),
  savings numeric(14,2) not null check (savings >= 0),
  noest_collected numeric(14,2) not null default 0,  -- Noest running collected total (latest cod_delivered) when the count was taken
  note text,
  created_at timestamptz not null default now(),
  check (total_in_hand = available + car + savings)
);
comment on table public.cash_counts is 'Real cash in hand, as counted by the owner. Separate from business cash (money_cash).';

alter table public.cash_counts enable row level security;
revoke all on public.cash_counts from anon, authenticated;
grant select, insert on public.cash_counts to authenticated;
create policy cash_counts_admin_all on public.cash_counts for all to authenticated
  using ((select public.ws_is_admin())) with check ((select public.ws_is_admin()));

-- 16 Dec counted_at = 15:40 Algiers, just after the 150,000 USDT entry (15:39:10 Algiers), which the count already reflects.
-- noest_collected 296,881 = cod_delivered on the 15 and 16 Dec snapshots: every payout so far (#687728 is the latest) is already counted.
insert into public.cash_counts (date, counted_at, total_in_hand, available, car, savings, noest_collected, note) values
  ('2026-12-15', '2026-12-15 23:59:59+01', 2700000, 200000, 1000000, 1500000, 296881, 'counted by the owner'),
  ('2026-12-16', '2026-12-16 15:40:00+01', 2550000,  50000, 1000000, 1500000, 296881, 'after 150,000 USDT spent from available');

-- Latest count
--   minus every expense (personal and business, debt/employee payments included) logged after counted_at
--   plus income logged after counted_at
--   plus Noest money collected after the count.
-- Noest collections are not logged as income rows: they show up as rises of the running total cod_delivered in
-- noest_snapshots. Collected since the count = latest cod_delivered - noest_collected saved with the count.
-- Snapshots are daily and a day's row can be rewritten, so "after the count" means: the rise above the running
-- total as it stood when the count was taken, whenever the snapshot that shows it was written.
-- If cod_delivered drops below the saved total (counter reset), Noest collected since counts as 0.
-- Logged income whose note or import category names Noest or a payout is left out: that money is already in the rise.
-- Car and savings stay as counted. available can go negative.
create view public.cash_in_hand with (security_invoker = true) as
with c as (select * from public.cash_counts order by date desc, counted_at desc, id desc limit 1),
e as (select coalesce(sum(b.amount), 0) as spent, count(*) as n
      from public.business_transactions b, c
      where b.kind = 'expense' and b.voided_at is null and b.created_at > c.counted_at),
i as (select coalesce(sum(b.amount), 0) as income, count(*) as n
      from public.business_transactions b, c
      where b.kind = 'income' and b.voided_at is null and b.created_at > c.counted_at
        and coalesce(b.note, '') !~* '(noest|payout)' and coalesce(b.import_category, '') !~* '(noest|payout)'),
p as (select greatest(coalesce((select s.cod_delivered from public.noest_snapshots s order by s.date desc limit 1), 0) - c.noest_collected, 0) as collected
      from c)
select c.id, c.date, c.counted_at,
  c.total_in_hand as counted_total, c.available as counted_available, c.car, c.savings,
  e.spent as spent_since, e.n as expenses_since,
  i.income as income_since, i.n as income_entries_since,
  p.collected as noest_collected_since,
  c.total_in_hand - e.spent + i.income + p.collected as total_in_hand,
  c.available - e.spent + i.income + p.collected as available
from c, e, i, p;

revoke all on public.cash_in_hand from anon, authenticated;
grant select on public.cash_in_hand to authenticated;

-- Add a count. It saves the current Noest collected total, so later payouts count from there.
-- p_total may be left null: then it is available + car + savings. p_counted_at defaults to now.
create function public.add_cash_count(p_date date, p_available numeric, p_car numeric, p_savings numeric,
  p_total numeric default null, p_counted_at timestamptz default null, p_note text default null)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare r public.cash_counts; v_total numeric := coalesce(p_total, p_available + p_car + p_savings);
begin
  perform public.ws_assert_admin();
  if p_date is null or p_available is null or p_car is null or p_savings is null then
    raise exception 'p_date, p_available, p_car and p_savings are required';
  end if;
  if v_total <> p_available + p_car + p_savings then
    raise exception 'total % is not available + car + savings (%)', v_total, p_available + p_car + p_savings;
  end if;
  insert into public.cash_counts (date, counted_at, total_in_hand, available, car, savings, noest_collected, note)
  values (p_date, coalesce(p_counted_at, now()), v_total, p_available, p_car, p_savings,
          coalesce((select s.cod_delivered from public.noest_snapshots s order by s.date desc limit 1), 0),
          nullif(btrim(p_note), ''))
  returning * into r;
  return to_jsonb(r);
end $$;
revoke all on function public.add_cash_count(date, numeric, numeric, numeric, numeric, timestamptz, text) from public, anon;
grant execute on function public.add_cash_count(date, numeric, numeric, numeric, numeric, timestamptz, text) to authenticated;

-- ---------------------------------------------------------------- personal spending category
-- Logged like any entry, but bucket null keeps it out of daily_expenses and profit_by_day.
insert into public.money_categories (key, kind, bucket, creditor, proposal, sort, how) values
  ('personal', 'expense', null, null, false, 10,
   'Personal spending. Logged, and comes out of real cash in hand. Not taken from business cash, not in profit, budget or business totals.');

-- Business cash: personal spending does not leave it. Everything else is unchanged.
create or replace view public.money_cash with (security_invoker = true) as
with s as (select cash_anchor_amount a, cash_anchor_at t from public.ws_settings where id),
x as (select b.booked_at, b.kind, b.amount, case b.kind when 'income' then b.amount else -b.amount end as signed
      from public.business_transactions b where b.voided_at is null and b.category <> 'personal')
select s.a as anchor_amount, s.t as anchor_at,
  coalesce(sum(x.amount) filter (where x.booked_at > s.t and x.kind = 'income'), 0) as in_since_anchor,
  coalesce(sum(x.amount) filter (where x.booked_at > s.t and x.kind = 'expense'), 0) as out_since_anchor,
  s.a + coalesce(sum(x.signed) filter (where x.booked_at > s.t), 0) as balance,
  coalesce(sum(x.signed) filter (where x.booked_at <= s.t), 0) as history_net,
  s.a - coalesce(sum(x.signed) filter (where x.booked_at <= s.t), 0) as implied_opening
from s left join x on true
group by s.a, s.t;

-- Budget: personal spending is not business spending.
create or replace function public.money_budget_spent(p_from date, p_to date)
returns numeric language sql stable security invoker set search_path = '' as $$
  select coalesce(sum(amount), 0) from public.business_transactions
  where kind = 'expense' and voided_at is null and not exclude_from_budget and category <> 'personal'
    and date between p_from and p_to $$;

create or replace function public.money_budget(p_month date)
returns jsonb language plpgsql stable security invoker set search_path = '' as $$
declare m date := date_trunc('month', p_month)::date; last date; today date := public.money_today();
        b public.money_budgets; avail numeric; spent numeric; days_left int; prev_spent numeric; upto date;
begin
  perform public.ws_assert_admin();
  last := (m + interval '1 month' - interval '1 day')::date;
  select * into b from public.money_budgets where month = m;
  avail := public.money_budget_available(m);
  spent := public.money_budget_spent(m, last);
  days_left := case when today > last then 0 when today < m then last - m + 1 else last - today + 1 end;
  upto := least(last, greatest(today, m));
  prev_spent := public.money_budget_spent((m - interval '1 month')::date,
                  least(((m - interval '1 month')::date + (upto - m)), m - 1));
  return jsonb_build_object('month', m, 'plan', b.amount, 'carry_over', coalesce(b.carry_over, false),
    'carried', avail - b.amount, 'available', avail, 'spent', spent, 'remaining', avail - spent,
    'days_left', days_left, 'per_day_left', case when days_left > 0 and avail is not null then round((avail - spent) / days_left, 0) end,
    'last_month_same_days', prev_spent,
    'top_categories', (select coalesce(jsonb_agg(jsonb_build_object('category', category, 'amount', amt) order by amt desc), '[]'::jsonb)
       from (select category, sum(amount) amt from public.business_transactions
             where kind = 'expense' and voided_at is null and not exclude_from_budget and category <> 'personal'
               and date between m and last
             group by category order by 2 desc limit 5) x));
end $$;

commit;
