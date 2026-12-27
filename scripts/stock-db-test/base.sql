-- Local stand-in for the live Supabase pieces the stock migration touches.
-- Columns copied from live (read-only catalog reads, 2026-12-15). Test-only; never run on live.
create extension if not exists pgcrypto;
do $$ begin
  create role anon nologin; create role authenticated nologin; create role service_role nologin bypassrls;
  create role authenticator login noinherit password 'local-only';
exception when duplicate_object then null; end $$;
grant anon, authenticated, service_role to authenticator;
create schema if not exists auth;
grant usage on schema auth to anon, authenticated;
create or replace function auth.uid() returns uuid language sql stable as $$
  select nullif(coalesce(current_setting('request.jwt.claim.sub', true),
    (current_setting('request.jwt.claims', true)::jsonb ->> 'sub')), '')::uuid $$;
grant execute on function auth.uid() to anon, authenticated;
grant usage on schema public to anon, authenticated, service_role;
-- Supabase default: new public tables/functions are granted to anon + authenticated
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
alter default privileges in schema public grant execute on functions to anon, authenticated, service_role;

create table public.user_roles (id bigint generated always as identity primary key, user_id uuid not null,
  email text, role text not null, name text, created_at timestamp default now());
alter table public.user_roles enable row level security;
create policy user_roles_own_read on public.user_roles for select to authenticated using (user_id = auth.uid());

create table public.stock_items (id bigint primary key, name text not null, size text, unit text default 'units',
  quantity numeric default 0, low_stock_threshold numeric default 10, cost_per_unit numeric default 0,
  created_at timestamp default now(), stock_kind text, product_slug text, variant_label text, variant_options jsonb);
alter table public.stock_items enable row level security;
create policy stock_items_admin_write on public.stock_items for all to authenticated
  using (exists (select 1 from public.user_roles where user_roles.user_id = auth.uid() and user_roles.role = 'admin'));
create policy stock_items_auth_read on public.stock_items for select to authenticated
  using (exists (select 1 from public.user_roles where user_roles.user_id = auth.uid() and user_roles.role = any (array['operator','admin'])));
insert into public.stock_items (id, name, size, unit, quantity, low_stock_threshold, cost_per_unit, stock_kind) values
 (1,'M Board','30x40cm','pieces',44,60,80,'production_material'),(2,'L Board','40x60cm','pieces',129,30,160,'production_material'),
 (3,'XL Board','60x80cm','pieces',76,15,320,'production_material'),(4,'XXL Board','120x60cm','pieces',18,10,450,'production_material'),
 (37,'Rouleau d''autocollant','linear meters','meters',25.5,30,0,'production_material'),
 (38,'Scotch double face','linear meters','meters',448.9,10,0,'production_material');

create table public.hand_stock (id serial primary key, name text not null, retail_price numeric not null default 0,
  cost_price numeric not null default 0, quantity int not null default 0, sort_order int default 0, created_at timestamptz default now());
insert into public.hand_stock (name, quantity, sort_order) values ('Small Poster 30×40',4,1),('Large Poster 40×60',5,2),('Small Set 30×40',72,3),('Large Set 40×60',17,4);

create type public.order_status as enum ('pending','confirmed','nrp/inj','shipped','delivered','canceled','delayed','to_recall',
  'attempt_1','attempt_2','attempt_3','rescheduled','not_delivered','duplicated','shipping','suspended','draft','returned');
create table public.orders (id bigint generated always as identity primary key, order_id text unique, name text,
  prix_total numeric, status public.order_status, created_at timestamp default now(), updated_at timestamptz default now());
alter table public.orders enable row level security;
create policy orders_auth_read on public.orders for select to authenticated
  using (exists (select 1 from public.user_roles where user_roles.user_id = auth.uid() and user_roles.role = any (array['operator','admin'])));
create table public.order_history (id bigint generated always as identity primary key, order_id text, old_status text,
  new_status text, changed_by text, changed_at timestamp default now(), field_name text);
alter table public.order_history enable row level security;
create policy order_history_auth_all on public.order_history for all to authenticated
  using (exists (select 1 from public.user_roles where user_roles.user_id = auth.uid() and user_roles.role = any (array['operator','admin'])));

-- test users
insert into public.user_roles (user_id, email, role) values
 ('00000000-0000-0000-0000-00000000a001','admin@test.local','admin'),
 ('00000000-0000-0000-0000-00000000b002','operator@test.local','operator');
