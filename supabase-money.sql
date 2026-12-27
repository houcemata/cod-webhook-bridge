-- ARCO money tab: one business cash ledger, confirmatrice + investor debts.
-- NOT APPLIED. Run only after the owner approves this exact migration.
-- Needs supabase-stock-finance.sql (already live). Live public.wallets / wallet_transactions
-- (used by admin.html and api/finance.js) are NOT touched; the new ledger is business_transactions.

begin;

-- ---------------------------------------------------------------- settings
alter table public.ws_settings
  add column cash_anchor_amount numeric(14,2),
  add column cash_anchor_at timestamptz,
  add column confirmatrice_rate numeric(12,2) not null default 150 check (confirmatrice_rate >= 0),
  add column confirmatrice_accrue_after timestamptz not null default '2026-12-15 20:02:16+01',
  add column confirmatrice_profit_from date not null default '2026-12-01',
  add column investor_rate numeric(6,4) not null default 0.10 check (investor_rate between 0 and 1),
  add column investor_from date not null default '2026-12-16';
-- Wallet "BUSINESS ARCO" balance read on 2026-12-15 21:11 Algiers.
update public.ws_settings set cash_anchor_amount = 6764719, cash_anchor_at = '2026-12-15 21:11:00+01' where id;

-- The confirmatrice opening (99,600 = 664 x 150) counts Dec 1-15 deliveries by Algiers date. The last of those
-- on live is at 20:02:15.667 Algiers, so the automatic accrual starts just after it (not at 20:02:00).
-- Confirmatrice (id 5) and Investor (id 6) already exist live with their openings; only create when missing.
insert into public.debt_creditors (name, kind)
select v.name, v.kind from (values ('Confirmatrice','worker'), ('Investor','other')) v(name, kind)
where not exists (select 1 from public.debt_creditors c where lower(c.name) = lower(v.name));

-- ---------------------------------------------------------------- categories (fixed list, read-only)
create table public.money_categories (
  key text primary key,
  kind text not null check (kind in ('expense','income')),
  bucket text check (bucket in ('ads','materials','packaging','shipping','other')),
  creditor text,
  proposal boolean not null default false,
  sort int not null unique,
  how text not null
);
insert into public.money_categories (key, kind, bucket, creditor, proposal, sort, how) values
  ('usdt','expense','ads',null,false,1,'Profit: ads.'),
  ('mdf','expense','materials',null,false,2,'Profit: materials.'),
  ('carton','expense','packaging',null,false,3,'Profit: packaging.'),
  ('misc','expense','other',null,false,4,'Profit: other.'),
  ('autocollant','expense','materials','Autocollant',false,5,'Profit: materials, and pays down the Autocollant debt.'),
  ('print payment','expense',null,'Print',false,6,'Pays down the Print debt. Not in profit: batches already count print cost.'),
  ('employees payment','expense','other',null,false,7,'Wail, Jouda, confirmatrice: pays down their debt, not in profit (batches and deliveries already count their pay). Page, zizou: profit as other.'),
  ('investor payment','expense',null,'Investor',true,8,'Pays down the Investor debt. Not in profit.'),
  ('income','income',null,null,false,9,'Cash in. Not in profit: profit income comes from Noest snapshots.');

-- ---------------------------------------------------------------- the ledger
create table public.business_transactions (
  id bigint generated always as identity primary key,
  date date not null,
  category text not null references public.money_categories (key),
  kind text not null check (kind in ('expense','income')),
  amount numeric(14,2) not null check (amount >= 0),
  bucket text check (bucket in ('ads','materials','packaging','shipping','other')),  -- null = not in profit
  person text check (person in ('confirmatrice','page','jouda','wail','zizou')),
  note text,
  exclude_from_budget boolean not null default false,
  source text not null default 'app' check (source in ('app','daily','import')),
  source_key text unique,                   -- daily:<date>:<bucket> or csv:<hash>
  debt_ledger_id bigint unique references public.debt_ledger (id) on delete set null,
  booked_at timestamptz not null,           -- when the cash moved; the anchor compares against this
  import_category text,
  import_raw jsonb,
  voided_at timestamptz,
  void_reason text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check ((voided_at is null) = (void_reason is null)),
  check (category = 'employees payment' or person is null),
  check (category <> 'employees payment' or person is not null or source = 'import'),
  check (kind = 'expense' or bucket is null)
);
create index business_transactions_date_idx on public.business_transactions (date) where voided_at is null;
create index business_transactions_booked_idx on public.business_transactions (booked_at) where voided_at is null;

create table public.money_budgets (
  month date primary key check (extract(day from month) = 1),
  amount numeric(14,2) not null check (amount >= 0),
  carry_over boolean not null default false,
  updated_at timestamptz not null default now()
);

create table public.investor_closes (
  month date primary key check (extract(day from month) = 1),
  base numeric(14,2) not null,
  share numeric(14,2) not null,
  rate numeric(6,4) not null,
  period_from date not null,
  period_to date not null,
  missing_days int not null,
  ledger_id bigint references public.debt_ledger (id),
  closed_by uuid default auth.uid(),
  closed_at timestamptz not null default now()
);

-- daily_expenses was an empty table on live (checked 2026-12-15); it becomes a view over the ledger.
do $$ begin
  if (select count(*) from public.daily_expenses) > 0 then
    raise exception 'daily_expenses is not empty; migrate its rows first';
  end if;
end $$;
drop table public.daily_expenses;
create view public.daily_expenses with (security_invoker = true) as
select b.date, b.bucket as category, sum(b.amount) as amount,
       string_agg(b.note, '; ' order by b.id) as note, max(b.updated_at) as updated_at
from public.business_transactions b
where b.voided_at is null and b.bucket is not null
group by b.date, b.bucket;

-- ---------------------------------------------------------------- RLS + grants
do $$
declare t text;
begin
  foreach t in array array['business_transactions','money_categories','money_budgets','investor_closes'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format($p$create policy %I on public.%I for all to authenticated
                     using ((select public.ws_is_admin())) with check ((select public.ws_is_admin()))$p$,
                   t || '_admin_all', t);
  end loop;
end $$;
-- no delete on the ledger: mistakes are voided with a reason
grant select, insert, update on public.business_transactions to authenticated;
grant select on public.money_categories to authenticated;
grant select, insert, update, delete on public.money_budgets to authenticated;
grant select, insert on public.investor_closes to authenticated;

-- ---------------------------------------------------------------- helpers
create or replace function public.money_today()
returns date language sql stable security invoker set search_path = '' as $$
  select (now() at time zone 'Africa/Algiers')::date $$;

-- Cash moment for an entry: today (or later) = now; a past day = the last second of that day.
-- So a back-dated entry for a day before the anchor is treated as already inside the anchor.
create or replace function public.money_booked_at(p_date date)
returns timestamptz language sql stable security invoker set search_path = '' as $$
  select case when p_date >= public.money_today() then now()
              else ((p_date + 1)::timestamp at time zone 'Africa/Algiers') - interval '1 second' end $$;

-- ---------------------------------------------------------------- confirmatrice accrual (computed, no rows)
-- Delivered = the order's latest order_history 'delivered' transition, and the order is still delivered
-- (same source profit_by_day already uses for orders_delivered_value). The debt counts orders first
-- delivered AFTER confirmatrice_accrue_after; earlier ones are inside the live opening balance.
create view public.confirmatrice_accruals with (security_invoker = true) as
with s as (select confirmatrice_rate r, confirmatrice_accrue_after a from public.ws_settings where id),
d as (
  select distinct on (o.order_id) o.order_id, h.changed_at
  from s, public.order_history h join public.orders o on o.order_id = h.order_id
  where h.new_status = 'delivered' and o.status::text = 'delivered'
    and h.changed_at > (s.a at time zone 'UTC')
    and not exists (select 1 from public.order_history h2
                    where h2.order_id = o.order_id and h2.new_status = 'delivered'
                      and h2.changed_at <= (s.a at time zone 'UTC'))
  order by o.order_id, h.changed_at desc)
select (d.changed_at at time zone 'UTC' at time zone 'Africa/Algiers')::date as day,
       count(*)::int as delivered_orders, count(*) * s.r as amount
from d, s group by 1, s.r;

create or replace view public.debt_balances with (security_invoker = true) as
with ca as (select coalesce(sum(amount), 0) as total, max(day) as last_day from public.confirmatrice_accruals)
select c.id as creditor_id, c.name, c.kind, c.active,
  coalesce(sum(l.amount) filter (where l.entry_type = 'opening'), 0) as opening,
  coalesce(sum(l.amount) filter (where l.entry_type = 'accrual'), 0)
    + case when lower(c.name) = 'confirmatrice' then max(ca.total) else 0 end as accrued,
  coalesce(sum(l.amount) filter (where l.entry_type = 'payment'), 0) as paid,
  coalesce(sum(case l.entry_type when 'payment' then -l.amount else l.amount end), 0)
    + case when lower(c.name) = 'confirmatrice' then max(ca.total) else 0 end as balance,
  case when lower(c.name) = 'confirmatrice' then greatest(max(l.date), max(ca.last_day)) else max(l.date) end as last_entry
from public.debt_creditors c
cross join ca
left join public.debt_ledger l on l.creditor_id = c.id
group by c.id;

-- ---------------------------------------------------------------- profit_by_day (adds confirmatrice + delivered_orders)
-- Unchanged rules: money in = rise of Noest cod_delivered (gross COD; Noest fees are NOT subtracted),
-- production = batch print + worker debts. New: confirmatrice cost = delivered orders x rate per day
-- from confirmatrice_profit_from (the debt opening does not change profit). has_expenses = any
-- non-voided expense entry that day in the business ledger.
drop function public.profit_by_day(date, date);
create function public.profit_by_day(p_from date, p_to date)
returns table (day date, has_snapshot boolean, has_expenses boolean, snapshot_gap_days int, counter_reset boolean, baseline boolean,
  cod_in numeric, payouts numeric, orders_delivered_value numeric,
  ads numeric, materials numeric, packaging numeric, shipping numeric, other numeric,
  expenses numeric, production numeric, money_out numeric, net numeric, confirmatrice numeric, delivered_orders int)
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
  cf as (select s.confirmatrice_rate r, s.confirmatrice_profit_from f from public.ws_settings s where s.id),
  rows as (
    select d.day, sn.date as sdate, sn.prev_cod, sn.prev_date, sn.cod_delivered, ex.*, lg.date as lgdate,
      pr.total as prod_total, pa.total as pay_total, dv.total as dv_total, coalesce(dv.n, 0) as dv_n,
      case when d.day >= cf.f then coalesce(dv.n, 0) * cf.r else 0 end as conf
    from days d
    cross join cf
    left join snap sn on sn.date = d.day
    left join exp ex on ex.date = d.day
    left join logged lg on lg.date = d.day
    left join prod pr on pr.date = d.day
    left join pay pa on pa.date = d.day
    left join deliv dv on dv.date = d.day)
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
    coalesce(r.total, 0) + coalesce(r.prod_total, 0) + r.conf,
    case when r.sdate is null or r.prev_cod is null then null
         else (case when r.cod_delivered < r.prev_cod then r.cod_delivered
                    else r.cod_delivered - r.prev_cod end) - coalesce(r.total, 0) - coalesce(r.prod_total, 0) - r.conf end,
    r.conf, r.dv_n
  from rows r
  order by r.day;
$$;

-- ---------------------------------------------------------------- cash balance
-- balance = anchor + every live entry booked after the anchor. Entries booked at or before the anchor
-- (imported history, back-dated days) show in reports but never move the balance.
create view public.money_cash with (security_invoker = true) as
with s as (select cash_anchor_amount a, cash_anchor_at t from public.ws_settings where id),
x as (select b.booked_at, b.kind, b.amount, case b.kind when 'income' then b.amount else -b.amount end as signed
      from public.business_transactions b where b.voided_at is null)
select s.a as anchor_amount, s.t as anchor_at,
  coalesce(sum(x.amount) filter (where x.booked_at > s.t and x.kind = 'income'), 0) as in_since_anchor,
  coalesce(sum(x.amount) filter (where x.booked_at > s.t and x.kind = 'expense'), 0) as out_since_anchor,
  s.a + coalesce(sum(x.signed) filter (where x.booked_at > s.t), 0) as balance,
  coalesce(sum(x.signed) filter (where x.booked_at <= s.t), 0) as history_net,
  s.a - coalesce(sum(x.signed) filter (where x.booked_at <= s.t), 0) as implied_opening
from s left join x on true
group by s.a, s.t;

create or replace function public.set_cash_anchor(p_amount numeric, p_at timestamptz default now())
returns jsonb language plpgsql security invoker set search_path = '' as $$
begin
  perform public.ws_assert_admin();
  if p_amount is null or p_at is null then raise exception 'p_amount and p_at required'; end if;
  update public.ws_settings set cash_anchor_amount = p_amount, cash_anchor_at = p_at, updated_at = now() where id;
  return (select to_jsonb(c) from public.money_cash c);
end $$;

-- ---------------------------------------------------------------- log + void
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
  if v_person in ('wail','jouda','confirmatrice') then v_bucket := null; v_cred := initcap(v_person); end if;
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

create or replace function public.void_transaction(p_id bigint, p_reason text)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare t public.business_transactions; v_led bigint;
begin
  perform public.ws_assert_admin();
  if p_reason is null or btrim(p_reason) = '' then raise exception 'p_reason required'; end if;
  select * into t from public.business_transactions where id = p_id for update;
  if not found then raise exception 'unknown transaction %', p_id using errcode = 'P0002'; end if;
  if t.voided_at is not null then raise exception 'transaction % is already void', p_id; end if;
  v_led := t.debt_ledger_id;
  update public.business_transactions set voided_at = now(), void_reason = btrim(p_reason),
    debt_ledger_id = null, updated_at = now() where id = p_id returning * into t;
  -- the linked debt payment existed only because of this entry
  if v_led is not null then delete from public.debt_ledger where id = v_led; end if;
  return jsonb_build_object('transaction', to_jsonb(t), 'debt_payment_removed', v_led is not null,
    'cash', (select to_jsonb(m) from public.money_cash m));
end $$;

-- Shortcut kept for STOKO: one entry per date + bucket, upserted. ads->usdt, materials->mdf,
-- packaging->carton, shipping and other->misc (bucket kept, so profit buckets do not change).
create or replace function public.record_daily_expenses(p_date date, p_ads numeric default null,
  p_materials numeric default null, p_packaging numeric default null, p_shipping numeric default null,
  p_other numeric default null, p_note text default null)
returns jsonb language plpgsql security invoker set search_path = '' as $$
begin
  perform public.ws_assert_admin();
  if p_date is null then raise exception 'p_date required'; end if;
  if least(p_ads, p_materials, p_packaging, p_shipping, p_other) < 0 then raise exception 'amounts must be >= 0'; end if;
  insert into public.business_transactions as t (date, category, kind, amount, bucket, note, source, source_key, booked_at)
  select p_date, v.cat, 'expense', v.a, v.b, nullif(btrim(p_note), ''), 'daily', 'daily:' || p_date || ':' || v.b,
         public.money_booked_at(p_date)
  from (values ('ads', p_ads, 'usdt'), ('materials', p_materials, 'mdf'), ('packaging', p_packaging, 'carton'),
               ('shipping', p_shipping, 'misc'), ('other', p_other, 'misc')) v(b, a, cat)
  where v.a is not null
  on conflict (source_key) do update set amount = excluded.amount, note = coalesce(excluded.note, t.note),
    voided_at = null, void_reason = null, updated_at = now();
  return (select coalesce(jsonb_agg(to_jsonb(e) order by e.category), '[]'::jsonb)
          from public.daily_expenses e where e.date = p_date);
end $$;

-- ---------------------------------------------------------------- budget
create or replace function public.money_budget_spent(p_from date, p_to date)
returns numeric language sql stable security invoker set search_path = '' as $$
  select coalesce(sum(amount), 0) from public.business_transactions
  where kind = 'expense' and voided_at is null and not exclude_from_budget and date between p_from and p_to $$;

-- available = plan + (if carry_over) what the previous month had left (negative when it went over)
create or replace function public.money_budget_available(p_month date, p_depth int default 0)
returns numeric language plpgsql stable security invoker set search_path = '' as $$
declare b public.money_budgets; prev date := (p_month - interval '1 month')::date; prev_avail numeric;
begin
  select * into b from public.money_budgets where month = p_month;
  if not found then return null; end if;
  if b.carry_over and p_depth < 24 then
    prev_avail := public.money_budget_available(prev, p_depth + 1);
    if prev_avail is not null then
      return b.amount + prev_avail - public.money_budget_spent(prev, (p_month - 1));
    end if;
  end if;
  return b.amount;
end $$;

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
  -- last month over the same number of days, for a fair change figure
  prev_spent := public.money_budget_spent((m - interval '1 month')::date,
                  least(((m - interval '1 month')::date + (upto - m)), m - 1));
  return jsonb_build_object('month', m, 'plan', b.amount, 'carry_over', coalesce(b.carry_over, false),
    'carried', avail - b.amount, 'available', avail, 'spent', spent, 'remaining', avail - spent,
    'days_left', days_left, 'per_day_left', case when days_left > 0 and avail is not null then round((avail - spent) / days_left, 0) end,
    'last_month_same_days', prev_spent,
    'top_categories', (select coalesce(jsonb_agg(jsonb_build_object('category', category, 'amount', amt) order by amt desc), '[]'::jsonb)
       from (select category, sum(amount) amt from public.business_transactions
             where kind = 'expense' and voided_at is null and not exclude_from_budget and date between m and last
             group by category order by 2 desc limit 5) x));
end $$;

create or replace function public.set_budget(p_month date, p_amount numeric, p_carry_over boolean default false)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare m date := date_trunc('month', p_month)::date;
begin
  perform public.ws_assert_admin();
  if p_month is null then raise exception 'p_month required'; end if;
  if p_amount is null then
    delete from public.money_budgets where month = m;
  else
    if p_amount < 0 then raise exception 'p_amount must be >= 0'; end if;
    insert into public.money_budgets as t (month, amount, carry_over) values (m, p_amount, coalesce(p_carry_over, false))
    on conflict (month) do update set amount = excluded.amount, carry_over = excluded.carry_over, updated_at = now();
  end if;
  return public.money_budget(m);
end $$;

-- ---------------------------------------------------------------- investor share
-- Base = profit_by_day for the covered days of the month: sum(cod_in, null as 0) - sum(money_out),
-- i.e. after production, expenses and confirmatrice, before the investor share. Covered days start at
-- investor_from (2026-12-16; Dec 1-15 sits in the live opening). A losing month owes 0 and the loss is
-- NOT carried forward (flagged). Past months stay live ("due, unlocked") until close_investor_month.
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
  from public.profit_by_day(f, t) p;
  select * into cl from public.investor_closes where month = m;
  return jsonb_build_object('month', m, 'from', f, 'to', t, 'days', days, 'rate', s.investor_rate,
    'base', base, 'missing_days', missing, 'loss_not_carried', base < 0,
    'share', round(greatest(base, 0) * s.investor_rate, 2),
    'status', case when cl.month is not null then 'locked' when last < today then 'due (unlocked)' else 'running' end,
    'locked_share', cl.share, 'locked_base', cl.base);
end $$;

create or replace function public.investor_months()
returns setof jsonb language sql stable security invoker set search_path = '' as $$
  select public.investor_month(m::date)
  from public.ws_settings s,
       generate_series(date_trunc('month', s.investor_from), date_trunc('month', public.money_today()::timestamp), interval '1 month') m
  where s.id
  order by m desc $$;

create or replace function public.close_investor_month(p_month date)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare m date := date_trunc('month', p_month)::date; last date; r jsonb; v_led bigint; cl public.investor_closes;
begin
  perform public.ws_assert_admin();
  last := (m + interval '1 month' - interval '1 day')::date;
  select * into cl from public.investor_closes where month = m;
  if found then return jsonb_build_object('already_closed', true, 'close', to_jsonb(cl)); end if;
  if last >= public.money_today() then raise exception 'month % has not ended', to_char(m, 'YYYY-MM'); end if;
  perform pg_advisory_xact_lock(hashtext('investor_close'), extract(epoch from m)::int);
  r := public.investor_month(m);
  if r->>'status' = 'not covered' then raise exception 'month % is before investor_from', to_char(m, 'YYYY-MM'); end if;
  if (r->>'share')::numeric > 0 then
    insert into public.debt_ledger (creditor_id, date, entry_type, amount, category, note)
    values (public.ws_creditor_id('Investor'), last, 'accrual', (r->>'share')::numeric, 'investor share',
            to_char(m, 'YYYY-MM') || ': ' || ((r->>'rate')::numeric * 100)::int || '% of ' || (r->>'base') || ' profit, ' || (r->>'from') || ' to ' || (r->>'to'))
    returning id into v_led;
  end if;
  insert into public.investor_closes (month, base, share, rate, period_from, period_to, missing_days, ledger_id)
  values (m, (r->>'base')::numeric, (r->>'share')::numeric, (r->>'rate')::numeric, (r->>'from')::date, (r->>'to')::date,
          (r->>'missing_days')::int, v_led)
  returning * into cl;
  return jsonb_build_object('already_closed', false, 'close', to_jsonb(cl), 'loss_not_carried', (r->>'loss_not_carried')::boolean,
    'balance', (select to_jsonb(d) from public.debt_balances d where lower(d.name) = 'investor'));
end $$;

-- ---------------------------------------------------------------- Wallet CSV import
-- Wallet (BudgetBakers) CSV: ; separated, header
--   account;category;currency;amount;ref_currency_amount;type;payment_type;note;date;transfer;payee;labels
-- amount is positive and type (Expense/Income) gives the sign; date is ISO (UTC "Z", or no zone = Algiers);
-- transfers have transfer=true / category "Transfer, withdraw". STOKO or the UI parses the file into
-- an array of objects keyed by the header names. All mapping lives in this one function.
create or replace function public.wallet_csv_map(r jsonb)
returns jsonb language plpgsql stable security invoker set search_path = '' as $$
declare acct text; typ text; cat text; amt numeric; ts timestamptz; raw_date text; kind text; v_key text; bucket text;
begin
  acct := upper(btrim(coalesce(r->>'account', '')));
  if acct <> 'BUSINESS ARCO' then return jsonb_build_object('skip', 'other account'); end if;
  cat := lower(btrim(coalesce(r->>'category', '')));
  if lower(coalesce(r->>'transfer', 'false')) in ('true', '1', 'yes') or cat like 'transfer%' then
    return jsonb_build_object('skip', 'transfer');
  end if;
  if cat in ('loan+', 'loan-', 'loan−') then return jsonb_build_object('skip', 'loan'); end if;
  begin
    amt := replace(regexp_replace(coalesce(r->>'amount', ''), '[\s ]', '', 'g'), ',', '.')::numeric;
    raw_date := btrim(r->>'date');
    ts := case when raw_date ~ '(Z|[+-]\d\d:?\d\d)$' then raw_date::timestamptz
               else raw_date::timestamp at time zone 'Africa/Algiers' end;
  exception when others then
    return jsonb_build_object('skip', 'invalid', 'error', sqlerrm);
  end;
  if amt is null or amt = 0 or ts is null then return jsonb_build_object('skip', 'invalid', 'error', 'no amount or date'); end if;
  typ := lower(btrim(coalesce(r->>'type', '')));
  kind := case when typ like 'income%' then 'income' when typ like 'expense%' then 'expense'
               when amt > 0 then 'income' else 'expense' end;
  if kind = 'income' then v_key := 'income';
  else
    v_key := case
      when cat = 'usdt' then 'usdt'
      when cat in ('mdf', 'plexi', 'quincaillerie') then 'mdf'
      when cat in ('papier bulle', 'carton', 'emblg') then 'carton'
      when cat = 'autocollant' then 'autocollant'
      when cat = 'print' then 'print payment'
      when cat = 'employees payment' then 'employees payment'
      else 'misc' end;
  end if;
  -- history never touches debts; buckets follow the category (employee pay before the app = other)
  bucket := case v_key when 'income' then null when 'print payment' then null
                     when 'employees payment' then 'other'
                     else (select c.bucket from public.money_categories c where c.key = v_key) end;
  return jsonb_build_object('date', (ts at time zone 'Africa/Algiers')::date, 'booked_at', ts, 'kind', kind,
    'category', v_key, 'bucket', bucket, 'amount', abs(amt),
    'note', nullif(btrim(concat_ws(' / ', nullif(btrim(r->>'note'), ''), nullif(btrim(r->>'payee'), ''))), ''),
    'import_category', r->>'category', 'unmapped', kind = 'expense' and v_key = 'misc' and cat not in ('misc', 'miscellaneous', ''));
end $$;

-- one row per importable line: mapping, dedupe key (row content + its occurrence number among
-- identical lines, so two real identical expenses both import), and whether it is after the anchor
create or replace function public.wallet_csv_rows(p_rows jsonb)
returns table (ord bigint, r jsonb, m jsonb, late boolean, key text)
language sql stable security invoker set search_path = '' as $$
  with src as (select x.r, x.ord from jsonb_array_elements(p_rows) with ordinality x(r, ord)),
  mapped as (select src.ord, src.r, public.wallet_csv_map(src.r) m from src),
  ok as (select mapped.*, md5(concat_ws('|', upper(btrim(mapped.r->>'account')), btrim(mapped.r->>'date'), lower(mapped.r->>'type'),
                                 mapped.r->>'amount', mapped.r->>'category', mapped.r->>'note', mapped.r->>'payee')) as base
         from mapped where mapped.m->>'skip' is null)
  select ok.ord, ok.r, ok.m,
    (ok.m->>'booked_at')::timestamptz > (select s.cash_anchor_at from public.ws_settings s where s.id),
    'csv:' || md5(ok.base || '#' || row_number() over (partition by ok.base order by ok.ord))
  from ok $$;

create or replace function public.import_wallet_csv(p_rows jsonb, p_dry_run boolean default false)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare n_new int := 0;
begin
  perform public.ws_assert_admin();
  if jsonb_typeof(p_rows) is distinct from 'array' then raise exception 'p_rows must be a json array of row objects'; end if;
  if p_dry_run then
    select count(*) into n_new from public.wallet_csv_rows(p_rows) w
    where not w.late and not exists (select 1 from public.business_transactions b where b.source_key = w.key);
  else
    insert into public.business_transactions (date, category, kind, amount, bucket, note, source, source_key,
      booked_at, import_category, import_raw)
    select (w.m->>'date')::date, w.m->>'category', w.m->>'kind', (w.m->>'amount')::numeric, w.m->>'bucket', w.m->>'note',
      'import', w.key, (w.m->>'booked_at')::timestamptz, w.m->>'import_category', w.r
    from public.wallet_csv_rows(p_rows) w where not w.late
    on conflict (source_key) do nothing;
    get diagnostics n_new = row_count;
  end if;
  return (select jsonb_build_object('dry_run', p_dry_run, 'rows', jsonb_array_length(p_rows), 'imported', n_new,
      'duplicates', count(*) filter (where not w.late) - n_new,
      'skipped_after_anchor', count(*) filter (where w.late),
      'skipped', (select coalesce(jsonb_object_agg(k, c), '{}'::jsonb) from (
          select y.m->>'skip' k, count(*) c from (select public.wallet_csv_map(x) m from jsonb_array_elements(p_rows) x) y
          where y.m->>'skip' is not null group by 1) z),
      'unmapped_categories', coalesce(jsonb_agg(distinct w.m->>'import_category') filter (where (w.m->>'unmapped')::boolean), '[]'::jsonb))
    from public.wallet_csv_rows(p_rows) w);
end $$;

-- ---------------------------------------------------------------- function grants
do $$
declare f regprocedure;
begin
  for f in select p.oid::regprocedure from pg_proc p
           where p.pronamespace = 'public'::regnamespace
             and p.proname in ('money_today','money_booked_at','profit_by_day','set_cash_anchor','log_transaction',
               'void_transaction','record_daily_expenses','money_budget_spent','money_budget_available','money_budget',
               'set_budget','investor_month','investor_months','close_investor_month','wallet_csv_map','wallet_csv_rows','import_wallet_csv') loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;
revoke all on public.daily_expenses, public.money_cash, public.confirmatrice_accruals, public.debt_balances from anon;
grant select on public.daily_expenses, public.money_cash, public.confirmatrice_accruals, public.debt_balances to authenticated;

commit;
