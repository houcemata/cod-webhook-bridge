-- ARCO stock + finance redesign (stock app v2).
-- NOT APPLIED. Run only after the owner approves this exact migration.
-- Fresh start: the old workshop_* tables and stock_usage_log stay untouched as an archive.
-- Names: live already has public.creditors and public.noest_payouts (used by api/finance.js
-- and admin.html), so the new tables are debt_creditors and noest_payout_receipts.

begin;

-- ---------------------------------------------------------------- helpers
create or replace function public.ws_is_admin()
returns boolean language sql stable security invoker set search_path = '' as $$
  select exists (select 1 from public.user_roles r
                 where r.user_id = (select auth.uid()) and r.role = 'admin');
$$;

create or replace function public.ws_assert_admin()
returns void language plpgsql stable security invoker set search_path = '' as $$
begin
  if not public.ws_is_admin() then
    raise exception 'admin only' using errcode = '42501';
  end if;
end $$;

-- ---------------------------------------------------------------- settings
create table public.ws_settings (
  id boolean primary key default true check (id),
  print_rate_m2          numeric(12,2) not null default 450  check (print_rate_m2 >= 0),
  default_width_m        numeric(6,3)  not null default 1.27 check (default_width_m > 0),
  panel_rate_shared      numeric(12,2) not null default 30   check (panel_rate_shared >= 0),
  panel_rate_solo        numeric(12,2) not null default 60   check (panel_rate_solo >= 0),
  shipping_extra         numeric(12,2) not null default 300  check (shipping_extra >= 0),
  scotch_per_m_panel     numeric(8,3)  not null default 0.2  check (scotch_per_m_panel >= 0),
  scotch_per_l_panel     numeric(8,3)  not null default 0.4  check (scotch_per_l_panel >= 0),
  print_debt_alert_limit numeric(14,2) not null default 150000 check (print_debt_alert_limit >= 0),
  pipeline_window_days   int not null default 90 check (pipeline_window_days between 7 and 365),
  transit_stale_days     int not null default 30 check (transit_stale_days between 3 and 365),
  updated_at timestamptz not null default now()
);
insert into public.ws_settings default values;

-- ---------------------------------------------------------------- stock
alter table public.stock_items add column if not exists key text;
create unique index if not exists stock_items_key_uidx on public.stock_items (key);
update public.stock_items set key = 'board_m'     where id = 1  and name = 'M Board';
update public.stock_items set key = 'board_l'     where id = 2  and name = 'L Board';
update public.stock_items set key = 'board_xl'    where id = 3  and name = 'XL Board';
update public.stock_items set key = 'board_xxl'   where id = 4  and name = 'XXL Board';
update public.stock_items set key = 'autocollant' where id = 37 and name ilike '%autocollant%';
update public.stock_items set key = 'scotch'      where id = 38 and name ilike '%scotch%';
do $$ begin
  if (select count(*) from public.stock_items where key in ('board_m','board_l','autocollant','scotch')) <> 4 then
    raise exception 'stock_items keys did not match the expected rows';
  end if;
end $$;

create table public.stock_movements (
  id bigint generated always as identity primary key,
  item_key text not null references public.stock_items (key) on update cascade,
  delta numeric(14,3) not null check (delta <> 0),
  qty_after numeric(14,3) not null,
  reason text not null,
  source_type text not null check (source_type in ('batch','purchase','adjust')),
  source_id bigint,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now()
);
create index stock_movements_item_idx on public.stock_movements (item_key, created_at desc);

-- ---------------------------------------------------------------- debts
create table public.debt_creditors (
  id bigint generated always as identity primary key,
  name text not null check (btrim(name) <> ''),
  kind text not null default 'supplier' check (kind in ('worker','printer','supplier','other')),
  active boolean not null default true,
  created_at timestamptz not null default now()
);
create unique index debt_creditors_name_uidx on public.debt_creditors (lower(name));
insert into public.debt_creditors (name, kind) values
  ('Wail','worker'), ('Jouda','worker'), ('Print','printer'), ('Autocollant','supplier');

create table public.ws_batches (
  id bigint generated always as identity primary key,
  date date not null,
  print_width_m  numeric(6,3)  not null check (print_width_m > 0),
  print_length_m numeric(10,3) not null check (print_length_m > 0),
  print_area_m2  numeric(12,4) not null,
  m_panels int not null default 0 check (m_panels >= 0),
  l_panels int not null default 0 check (l_panels >= 0),
  wail_worked  boolean not null,
  jouda_worked boolean not null,
  shipping_worker text check (shipping_worker in ('wail','jouda')),
  print_debt numeric(14,2) not null,
  wail_debt  numeric(14,2) not null,
  jouda_debt numeric(14,2) not null,
  autocollant_used numeric(10,3) not null,
  scotch_used      numeric(10,3) not null,
  rates jsonb not null,
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  check (wail_worked or jouda_worked),
  check (m_panels + l_panels > 0)
);
create index ws_batches_date_idx on public.ws_batches (date desc);

create table public.ws_purchases (
  id bigint generated always as identity primary key,
  date date not null,
  creditor_id bigint not null references public.debt_creditors (id),
  category text not null default 'materials',
  amount   numeric(14,2) not null check (amount >= 0),
  paid_now numeric(14,2) not null default 0 check (paid_now >= 0),
  item_key text references public.stock_items (key) on update cascade,
  qty numeric(14,3) check (qty > 0),
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  check ((item_key is null) = (qty is null))
);
create index ws_purchases_date_idx on public.ws_purchases (date desc);
create index ws_purchases_creditor_idx on public.ws_purchases (creditor_id);

create table public.debt_ledger (
  id bigint generated always as identity primary key,
  creditor_id bigint not null references public.debt_creditors (id),
  date date not null,
  entry_type text not null check (entry_type in ('opening','accrual','payment')),
  amount numeric(14,2) not null,
  category text,
  note text,
  batch_id bigint references public.ws_batches (id),
  purchase_id bigint references public.ws_purchases (id),
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  check (entry_type = 'opening' or amount > 0)
);
create index debt_ledger_creditor_idx on public.debt_ledger (creditor_id, date desc);
create index debt_ledger_batch_idx on public.debt_ledger (batch_id) where batch_id is not null;
create index debt_ledger_purchase_idx on public.debt_ledger (purchase_id) where purchase_id is not null;
create unique index debt_ledger_one_opening on public.debt_ledger (creditor_id) where entry_type = 'opening';

-- ---------------------------------------------------------------- noest + expenses
create table public.noest_snapshots (
  date date primary key,
  delivered_count   int not null default 0,
  cod_delivered     numeric(14,2) not null default 0,
  uncollected_total numeric(14,2) not null default 0,
  fees              numeric(14,2) not null default 0,
  net_to_collect    numeric(14,2) not null default 0,
  owed_to_noest     numeric(14,2) not null default 0,
  raw jsonb,
  updated_at timestamptz not null default now()
);

create table public.noest_payout_receipts (
  payout_id text primary key,
  date date not null,
  amount numeric(14,2) not null check (amount >= 0),
  updated_at timestamptz not null default now()
);
create index noest_payout_receipts_date_idx on public.noest_payout_receipts (date desc);

create table public.daily_expenses (
  date date not null,
  category text not null check (category in ('ads','materials','packaging','shipping','other')),
  amount numeric(14,2) not null check (amount >= 0),
  note text,
  updated_at timestamptz not null default now(),
  primary key (date, category)
);

-- ---------------------------------------------------------------- RLS + grants
do $$
declare t text;
begin
  foreach t in array array['ws_settings','stock_movements','debt_creditors','ws_batches','ws_purchases',
                           'debt_ledger','noest_snapshots','noest_payout_receipts','daily_expenses','hand_stock'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
    execute format($p$create policy %I on public.%I for all to authenticated
                     using ((select public.ws_is_admin())) with check ((select public.ws_is_admin()))$p$,
                   t || '_admin_all', t);
  end loop;
end $$;
-- hand_stock keeps its sequence for admin inserts
grant usage, select on sequence public.hand_stock_id_seq to authenticated;
revoke all on sequence public.hand_stock_id_seq from anon;

-- ---------------------------------------------------------------- internal: move stock with a row lock
create or replace function public.ws_move_stock(p_key text, p_delta numeric, p_reason text,
                                                p_source_type text, p_source_id bigint)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare v_qty numeric;
begin
  perform public.ws_assert_admin();
  if p_delta = 0 then return null; end if;
  select quantity into v_qty from public.stock_items where key = p_key for update;
  if not found then raise exception 'unknown stock item %', p_key using errcode = 'P0002'; end if;
  v_qty := coalesce(v_qty, 0) + p_delta;
  update public.stock_items set quantity = v_qty where key = p_key;
  insert into public.stock_movements (item_key, delta, qty_after, reason, source_type, source_id)
  values (p_key, p_delta, v_qty, p_reason, p_source_type, p_source_id);
  return jsonb_build_object('item_key', p_key, 'delta', p_delta, 'qty_after', v_qty, 'negative', v_qty < 0);
end $$;

create or replace function public.ws_creditor_id(p_name text, p_create_kind text default null)
returns bigint language plpgsql security invoker set search_path = '' as $$
declare v_id bigint;
begin
  if p_name is null or btrim(p_name) = '' then raise exception 'creditor name required'; end if;
  select id into v_id from public.debt_creditors where lower(name) = lower(btrim(p_name));
  if v_id is null and p_create_kind is not null then
    insert into public.debt_creditors (name, kind) values (btrim(p_name), p_create_kind) returning id into v_id;
  end if;
  if v_id is null then raise exception 'unknown creditor %', p_name using errcode = 'P0002'; end if;
  return v_id;
end $$;

-- ---------------------------------------------------------------- record_production_batch
create or replace function public.record_production_batch(
  p_date date, p_length_m numeric, p_m_panels int, p_l_panels int, p_workers text[],
  p_shipping_worker text default null, p_notes text default null, p_width_m numeric default null)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare
  s public.ws_settings;
  w text[];
  v_wail boolean; v_jouda boolean; v_rate numeric; v_panels int;
  v_width numeric; v_area numeric; v_print numeric; v_wail_debt numeric; v_jouda_debt numeric;
  v_scotch numeric; v_ship text;
  b public.ws_batches;
  moves jsonb := '[]'::jsonb; mv jsonb;
  k record;
begin
  perform public.ws_assert_admin();
  select * into s from public.ws_settings where id;
  w := array(select distinct lower(btrim(x)) from unnest(coalesce(p_workers, '{}')) x);
  if array_length(w, 1) is null then raise exception 'p_workers must name wail and/or jouda'; end if;
  if not (w <@ array['wail','jouda']) then raise exception 'unknown worker in %', p_workers; end if;
  v_ship := nullif(lower(btrim(p_shipping_worker)), '');
  if v_ship is not null and v_ship not in ('wail','jouda') then raise exception 'unknown shipping worker %', p_shipping_worker; end if;
  if p_date is null then raise exception 'p_date required'; end if;
  if coalesce(p_length_m, 0) <= 0 then raise exception 'p_length_m must be > 0'; end if;
  if coalesce(p_m_panels, -1) < 0 or coalesce(p_l_panels, -1) < 0 or p_m_panels + p_l_panels = 0 then
    raise exception 'panel counts must be >= 0 with at least one panel';
  end if;
  v_width := coalesce(p_width_m, s.default_width_m);
  if v_width <= 0 then raise exception 'p_width_m must be > 0'; end if;

  v_wail := 'wail' = any(w); v_jouda := 'jouda' = any(w);
  v_panels := p_m_panels + p_l_panels;
  v_rate := case when v_wail and v_jouda then s.panel_rate_shared else s.panel_rate_solo end;
  v_area := round(v_width * p_length_m, 4);
  v_print := round(v_width * p_length_m * s.print_rate_m2, 2);
  v_wail_debt  := case when v_wail  then v_panels * v_rate else 0 end + case when v_ship = 'wail'  then s.shipping_extra else 0 end;
  v_jouda_debt := case when v_jouda then v_panels * v_rate else 0 end + case when v_ship = 'jouda' then s.shipping_extra else 0 end;
  v_scotch := p_m_panels * s.scotch_per_m_panel + p_l_panels * s.scotch_per_l_panel;

  insert into public.ws_batches (date, print_width_m, print_length_m, print_area_m2, m_panels, l_panels,
    wail_worked, jouda_worked, shipping_worker, print_debt, wail_debt, jouda_debt,
    autocollant_used, scotch_used, rates, notes)
  values (p_date, v_width, p_length_m, v_area, p_m_panels, p_l_panels, v_wail, v_jouda, v_ship,
    v_print, v_wail_debt, v_jouda_debt, p_length_m, v_scotch,
    jsonb_build_object('print_rate_m2', s.print_rate_m2, 'panel_rate', v_rate,
      'panel_rate_shared', s.panel_rate_shared, 'panel_rate_solo', s.panel_rate_solo,
      'shipping_extra', s.shipping_extra, 'scotch_per_m_panel', s.scotch_per_m_panel,
      'scotch_per_l_panel', s.scotch_per_l_panel),
    nullif(btrim(p_notes), ''))
  returning * into b;

  insert into public.debt_ledger (creditor_id, date, entry_type, amount, category, batch_id, note)
  select public.ws_creditor_id(c.name), p_date, 'accrual', c.amt, 'production', b.id, c.note
  from (values ('Print', v_print, 'print ' || trim_scale(v_width) || ' × ' || trim_scale(p_length_m) || ' m'),
               ('Wail',  v_wail_debt,  null), ('Jouda', v_jouda_debt, null)) c(name, amt, note)
  where c.amt > 0;

  -- fixed key order keeps lock order stable across concurrent calls
  for k in select * from (values ('autocollant', -p_length_m), ('board_l', -p_l_panels::numeric),
                                 ('board_m', -p_m_panels::numeric), ('scotch', -v_scotch)) v(key, delta)
           where v.delta <> 0 order by 1 loop
    mv := public.ws_move_stock(k.key, k.delta, 'batch #' || b.id, 'batch', b.id);
    moves := moves || mv;
  end loop;

  return jsonb_build_object('batch', to_jsonb(b), 'stock', moves,
    'warnings', coalesce((select jsonb_agg(m->>'item_key' || ' is now ' || (m->>'qty_after'))
                          from jsonb_array_elements(moves) m where (m->>'negative')::boolean), '[]'::jsonb));
end $$;

-- ---------------------------------------------------------------- record_purchase
create or replace function public.record_purchase(
  p_date date, p_creditor text, p_category text, p_amount numeric, p_paid_now numeric default 0,
  p_item_key text default null, p_qty numeric default null, p_notes text default null)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare v_cred bigint; p public.ws_purchases; mv jsonb;
begin
  perform public.ws_assert_admin();
  if p_date is null then raise exception 'p_date required'; end if;
  if coalesce(p_amount, -1) < 0 then raise exception 'p_amount must be >= 0'; end if;
  if coalesce(p_paid_now, 0) < 0 then raise exception 'p_paid_now must be >= 0'; end if;
  if (p_item_key is null) <> (p_qty is null) then raise exception 'p_item_key and p_qty go together'; end if;
  v_cred := public.ws_creditor_id(p_creditor, 'supplier');
  insert into public.ws_purchases (date, creditor_id, category, amount, paid_now, item_key, qty, notes)
  values (p_date, v_cred, coalesce(nullif(btrim(p_category), ''), 'materials'), p_amount,
          coalesce(p_paid_now, 0), p_item_key, p_qty, nullif(btrim(p_notes), ''))
  returning * into p;
  if p_amount > 0 then
    insert into public.debt_ledger (creditor_id, date, entry_type, amount, category, purchase_id, note)
    values (v_cred, p_date, 'accrual', p_amount, p.category, p.id, p.notes);
  end if;
  if coalesce(p_paid_now, 0) > 0 then
    insert into public.debt_ledger (creditor_id, date, entry_type, amount, category, purchase_id, note)
    values (v_cred, p_date, 'payment', p_paid_now, p.category, p.id, 'paid at purchase');
  end if;
  if p_item_key is not null then
    mv := public.ws_move_stock(p_item_key, p_qty, 'purchase #' || p.id, 'purchase', p.id);
  end if;
  return jsonb_build_object('purchase', to_jsonb(p), 'stock', mv,
    'balance', (select to_jsonb(d) from public.debt_balances d where d.creditor_id = v_cred));
end $$;

-- ---------------------------------------------------------------- payments, openings, adjustments
create or replace function public.record_payment(p_date date, p_creditor text, p_amount numeric, p_notes text default null)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare v_cred bigint; l public.debt_ledger;
begin
  perform public.ws_assert_admin();
  if p_date is null then raise exception 'p_date required'; end if;
  if coalesce(p_amount, 0) <= 0 then raise exception 'p_amount must be > 0'; end if;
  v_cred := public.ws_creditor_id(p_creditor);
  insert into public.debt_ledger (creditor_id, date, entry_type, amount, category, note)
  values (v_cred, p_date, 'payment', p_amount, 'payment', nullif(btrim(p_notes), ''))
  returning * into l;
  return jsonb_build_object('entry', to_jsonb(l),
    'balance', (select to_jsonb(d) from public.debt_balances d where d.creditor_id = v_cred));
end $$;

create or replace function public.set_opening_balance(p_creditor text, p_amount numeric,
  p_date date default current_date, p_notes text default null, p_kind text default 'other')
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare v_cred bigint; l public.debt_ledger;
begin
  perform public.ws_assert_admin();
  if p_amount is null then raise exception 'p_amount required'; end if;
  v_cred := public.ws_creditor_id(p_creditor, coalesce(p_kind, 'other'));
  delete from public.debt_ledger where creditor_id = v_cred and entry_type = 'opening';
  insert into public.debt_ledger (creditor_id, date, entry_type, amount, category, note)
  values (v_cred, coalesce(p_date, current_date), 'opening', p_amount, 'opening', nullif(btrim(p_notes), ''))
  returning * into l;
  return jsonb_build_object('entry', to_jsonb(l),
    'balance', (select to_jsonb(d) from public.debt_balances d where d.creditor_id = v_cred));
end $$;

create or replace function public.adjust_stock(p_item_key text, p_delta numeric, p_reason text)
returns jsonb language plpgsql security invoker set search_path = '' as $$
begin
  perform public.ws_assert_admin();
  if coalesce(p_delta, 0) = 0 then raise exception 'p_delta must not be 0'; end if;
  if p_reason is null or btrim(p_reason) = '' then raise exception 'p_reason required'; end if;
  return public.ws_move_stock(p_item_key, p_delta, btrim(p_reason), 'adjust', null);
end $$;

-- ---------------------------------------------------------------- noest + daily expenses
create or replace function public.record_noest_snapshot(
  p_date date, p_delivered_count int, p_cod_delivered numeric, p_uncollected_total numeric,
  p_fees numeric, p_net_to_collect numeric, p_owed_to_noest numeric default 0,
  p_payouts jsonb default '[]'::jsonb, p_raw jsonb default null)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare sn public.noest_snapshots; n int;
begin
  perform public.ws_assert_admin();
  if p_date is null then raise exception 'p_date required'; end if;
  insert into public.noest_snapshots as t (date, delivered_count, cod_delivered, uncollected_total, fees,
    net_to_collect, owed_to_noest, raw, updated_at)
  values (p_date, coalesce(p_delivered_count, 0), coalesce(p_cod_delivered, 0), coalesce(p_uncollected_total, 0),
    coalesce(p_fees, 0), coalesce(p_net_to_collect, 0), coalesce(p_owed_to_noest, 0), p_raw, now())
  on conflict (date) do update set delivered_count = excluded.delivered_count, cod_delivered = excluded.cod_delivered,
    uncollected_total = excluded.uncollected_total, fees = excluded.fees, net_to_collect = excluded.net_to_collect,
    owed_to_noest = excluded.owed_to_noest, raw = coalesce(excluded.raw, t.raw), updated_at = now()
  returning * into sn;

  insert into public.noest_payout_receipts as t (payout_id, date, amount, updated_at)
  select p->>'id', (p->>'date')::date, (p->>'amount')::numeric, now()
  from jsonb_array_elements(coalesce(p_payouts, '[]'::jsonb)) p
  on conflict (payout_id) do update set date = excluded.date, amount = excluded.amount, updated_at = now();
  get diagnostics n = row_count;

  return jsonb_build_object('snapshot', to_jsonb(sn), 'payouts_upserted', n);
end $$;

create or replace function public.record_daily_expenses(p_date date, p_ads numeric default null,
  p_materials numeric default null, p_packaging numeric default null, p_shipping numeric default null,
  p_other numeric default null, p_note text default null)
returns jsonb language plpgsql security invoker set search_path = '' as $$
begin
  perform public.ws_assert_admin();
  if p_date is null then raise exception 'p_date required'; end if;
  if least(p_ads, p_materials, p_packaging, p_shipping, p_other) < 0 then raise exception 'amounts must be >= 0'; end if;
  insert into public.daily_expenses as t (date, category, amount, note, updated_at)
  select p_date, c, a, nullif(btrim(p_note), ''), now()
  from (values ('ads', p_ads), ('materials', p_materials), ('packaging', p_packaging),
               ('shipping', p_shipping), ('other', p_other)) v(c, a)
  where a is not null
  on conflict (date, category) do update set amount = excluded.amount,
    note = coalesce(excluded.note, t.note), updated_at = now();
  return (select coalesce(jsonb_agg(to_jsonb(e) order by e.category), '[]'::jsonb)
          from public.daily_expenses e where e.date = p_date);
end $$;

-- helps finance_pipeline and profit_by_day find status changes by date
create index if not exists order_history_status_changed_idx on public.order_history (new_status, changed_at);

-- ---------------------------------------------------------------- views
create view public.debt_balances with (security_invoker = true) as
select c.id as creditor_id, c.name, c.kind, c.active,
  coalesce(sum(l.amount) filter (where l.entry_type = 'opening'), 0) as opening,
  coalesce(sum(l.amount) filter (where l.entry_type = 'accrual'), 0) as accrued,
  coalesce(sum(l.amount) filter (where l.entry_type = 'payment'), 0) as paid,
  coalesce(sum(case l.entry_type when 'payment' then -l.amount else l.amount end), 0) as balance,
  max(l.date) as last_entry
from public.debt_creditors c
left join public.debt_ledger l on l.creditor_id = c.id
group by c.id;

-- In transit = shipped/out-for-delivery statuses touched within transit_stale_days.
-- Rate = delivered / (delivered + returned) over orders that reached that final status
-- within pipeline_window_days (dated from order_history).
create view public.finance_pipeline with (security_invoker = true) as
with s as (select pipeline_window_days w, transit_stale_days st from public.ws_settings where id),
transit as (
  select count(*) filter (where o.updated_at >= now() - make_interval(days => s.st)) as n,
         coalesce(sum(o.prix_total) filter (where o.updated_at >= now() - make_interval(days => s.st)), 0) as value,
         count(*) filter (where o.updated_at < now() - make_interval(days => s.st)) as stale_n,
         coalesce(sum(o.prix_total) filter (where o.updated_at < now() - make_interval(days => s.st)), 0) as stale_value
  from public.orders o, s
  where o.status::text in ('shipped','shipping','attempt_1','attempt_2','attempt_3','delayed','rescheduled','suspended')),
final as (
  select count(*) filter (where o.status::text = 'delivered') as delivered,
         count(*) filter (where o.status::text in ('returned','not_delivered')) as returned
  from public.orders o, s
  where o.status::text in ('delivered','returned','not_delivered')
    and exists (select 1 from public.order_history h
                where h.order_id = o.order_id and h.new_status = o.status::text
                  and h.changed_at >= (now() at time zone 'UTC') - make_interval(days => s.w)))
select s.w as window_days, s.st as stale_after_days,
  t.n as in_transit_count, t.value as in_transit_value,
  t.stale_n as stale_count, t.stale_value,
  f.delivered, f.returned,
  round(f.delivered::numeric / nullif(f.delivered + f.returned, 0), 4) as delivery_rate,
  round(t.value * f.delivered::numeric / nullif(f.delivered + f.returned, 0), 0) as estimated_income
from s, transit t, final f;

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

-- Money in per day = increase of cumulative Noest cod_delivered since the previous snapshot.
-- A drop means Noest reset the counter: that day counts its own cod_delivered and is flagged.
-- The very first snapshot has no baseline, so its money in is unknown (null, flagged baseline).
-- Money out per day = daily_expenses (all categories) + production debts accrued by batches that day.
-- ws_purchases are NOT counted (materials spending comes only from daily_expenses, no double count).
create or replace function public.profit_by_day(p_from date, p_to date)
returns table (day date, has_snapshot boolean, has_expenses boolean, snapshot_gap_days int, counter_reset boolean, baseline boolean,
  cod_in numeric, payouts numeric, orders_delivered_value numeric,
  ads numeric, materials numeric, packaging numeric, shipping numeric, other numeric,
  expenses numeric, production numeric, money_out numeric, net numeric)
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
  prod as (select b.date, sum(b.print_debt + b.wail_debt + b.jouda_debt) total
           from public.ws_batches b where b.date between p_from and p_to group by b.date),
  pay as (select r.date, sum(r.amount) total from public.noest_payout_receipts r
          where r.date between p_from and p_to group by r.date),
  deliv as (
    select x.date, sum(x.prix_total) total from (
      select distinct on (o.order_id) o.prix_total,
             (h.changed_at at time zone 'UTC' at time zone 'Africa/Algiers')::date as date
      from public.order_history h join public.orders o on o.order_id = h.order_id
      where h.new_status = 'delivered' and o.status::text = 'delivered'
        and h.changed_at >= (p_from::timestamp - interval '1 day') and h.changed_at < (p_to::timestamp + interval '2 days')
      order by o.order_id, h.changed_at desc) x
    group by x.date)
  select d.day, sn.date is not null, ex.date is not null,
    case when sn.prev_date is not null then (sn.date - sn.prev_date) end,
    coalesce(sn.cod_delivered < sn.prev_cod, false),
    sn.date is not null and sn.prev_cod is null,
    case when sn.date is null or sn.prev_cod is null then null
         when sn.cod_delivered < sn.prev_cod then sn.cod_delivered
         else sn.cod_delivered - sn.prev_cod end,
    coalesce(pa.total, 0), coalesce(dv.total, 0),
    ex.ads, ex.materials, ex.packaging, ex.shipping, ex.other,
    coalesce(ex.total, 0), coalesce(pr.total, 0), coalesce(ex.total, 0) + coalesce(pr.total, 0),
    case when sn.date is null or sn.prev_cod is null then null
         else (case when sn.cod_delivered < sn.prev_cod then sn.cod_delivered
                    else sn.cod_delivered - sn.prev_cod end) - coalesce(ex.total, 0) - coalesce(pr.total, 0) end
  from days d
  left join snap sn on sn.date = d.day
  left join exp ex on ex.date = d.day
  left join prod pr on pr.date = d.day
  left join pay pa on pa.date = d.day
  left join deliv dv on dv.date = d.day
  order by d.day;
$$;

-- ---------------------------------------------------------------- function grants
do $$
declare f regprocedure;
begin
  for f in select p.oid::regprocedure from pg_proc p
           where p.pronamespace = 'public'::regnamespace
             and p.proname in ('ws_is_admin','ws_assert_admin','ws_move_stock','ws_creditor_id',
               'record_production_batch','record_purchase','record_payment','set_opening_balance',
               'adjust_stock','record_noest_snapshot','record_daily_expenses','profit_by_day') loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;
revoke all on public.debt_balances, public.finance_pipeline, public.finance_summary from anon;
grant select on public.debt_balances, public.finance_pipeline, public.finance_summary to authenticated;

commit;
