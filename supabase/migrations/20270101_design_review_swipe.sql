-- ARCO Design Review Swipe App (Tinder-style approval for DESIGNO batches).
-- NOT APPLIED. Run only after the owner explicitly approves this migration.

begin;

-- Admin check helper matching ARCO's user_roles convention (security invoker, safe search_path).
create or replace function public.design_review_is_admin()
returns boolean
language sql
stable
security invoker
set search_path = ''
as $$
  select exists (
    select 1
    from public.user_roles r
    where r.user_id = (select auth.uid())
      and r.role = 'admin'
  );
$$;

-- 1. Batches created by DESIGNO (each batch targets a stage + per-niche counts)
create table if not exists public.design_review_batches (
  id uuid primary key default gen_random_uuid(),
  name text not null check (btrim(name) <> ''),
  stage text not null check (stage in ('reference', 'final_design')),
  niche_targets jsonb not null default '{}'::jsonb,
  status text not null default 'active' check (status in ('active', 'completed', 'archived')),
  notes text,
  created_at timestamptz not null default now()
);

-- 2. Candidate designs / references to swipe on
create table if not exists public.design_review_items (
  id uuid primary key default gen_random_uuid(),
  batch_id uuid not null references public.design_review_batches(id) on delete cascade,
  stage text not null check (stage in ('reference', 'final_design')),
  niche text not null check (niche in ('girl', 'motivation', 'anime', 'football', 'cars', 'tv', 'art', 'games')),
  title text,
  image_url text not null check (btrim(image_url) <> ''),
  mockup_url text,
  source_url text,
  notes text,
  status text not null default 'pending' check (status in ('pending', 'accepted', 'rejected')),
  decided_at timestamptz,
  sort_order integer not null default 0,
  created_at timestamptz not null default now()
);

-- Indexes for fast mobile deck loads and DESIGNO progress queries
create index if not exists design_review_items_deck_idx
  on public.design_review_items (batch_id, stage, niche, status, sort_order);

create index if not exists design_review_items_decided_idx
  on public.design_review_items (status, decided_at desc);

create index if not exists design_review_batches_status_idx
  on public.design_review_batches (status, created_at desc);

-- Row Level Security: only authenticated ARCO admins can read/write from the browser.
-- Service role / Supabase MCP bypasses RLS so DESIGNO can insert batches & query counts.
alter table public.design_review_batches enable row level security;
alter table public.design_review_items enable row level security;

revoke all on public.design_review_batches from anon, public;
revoke all on public.design_review_items from anon, public;

grant select, insert, update, delete on public.design_review_batches to authenticated;
grant select, insert, update, delete on public.design_review_items to authenticated;
grant execute on function public.design_review_is_admin() to authenticated;

drop policy if exists "design_review_batches_admin_select" on public.design_review_batches;
create policy "design_review_batches_admin_select"
  on public.design_review_batches
  for select
  to authenticated
  using (public.design_review_is_admin());

drop policy if exists "design_review_batches_admin_insert" on public.design_review_batches;
create policy "design_review_batches_admin_insert"
  on public.design_review_batches
  for insert
  to authenticated
  with check (public.design_review_is_admin());

drop policy if exists "design_review_batches_admin_update" on public.design_review_batches;
create policy "design_review_batches_admin_update"
  on public.design_review_batches
  for update
  to authenticated
  using (public.design_review_is_admin())
  with check (public.design_review_is_admin());

drop policy if exists "design_review_batches_admin_delete" on public.design_review_batches;
create policy "design_review_batches_admin_delete"
  on public.design_review_batches
  for delete
  to authenticated
  using (public.design_review_is_admin());

drop policy if exists "design_review_items_admin_select" on public.design_review_items;
create policy "design_review_items_admin_select"
  on public.design_review_items
  for select
  to authenticated
  using (public.design_review_is_admin());

drop policy if exists "design_review_items_admin_insert" on public.design_review_items;
create policy "design_review_items_admin_insert"
  on public.design_review_items
  for insert
  to authenticated
  with check (public.design_review_is_admin());

drop policy if exists "design_review_items_admin_update" on public.design_review_items;
create policy "design_review_items_admin_update"
  on public.design_review_items
  for update
  to authenticated
  using (public.design_review_is_admin())
  with check (public.design_review_is_admin());

drop policy if exists "design_review_items_admin_delete" on public.design_review_items;
create policy "design_review_items_admin_delete"
  on public.design_review_items
  for delete
  to authenticated
  using (public.design_review_is_admin());

commit;
