-- ARCO debts: pay schedules + "due now / later" split.
-- NOT APPLIED. Run only after the owner approves this exact migration.
-- Changes no balances: no debt_ledger rows, no openings. Needs supabase-money.sql (live since 15 Dec).

begin;

-- ---------------------------------------------------------------- schedule on the creditor
alter table public.debt_creditors
  add column pay_schedule text check (pay_schedule in ('weekly', 'biweekly', 'month_end')),
  add column pay_weekday int check (pay_weekday between 1 and 7),   -- ISO weekday, 1 = Monday .. 7 = Sunday (weekly only)
  add column pay_anchor date,                                        -- one real pay day (biweekly only)
  add constraint debt_creditors_schedule_shape check (
    (pay_schedule is null and pay_weekday is null and pay_anchor is null)
    or (pay_schedule = 'weekly' and pay_weekday is not null and pay_anchor is null)
    or (pay_schedule = 'biweekly' and pay_weekday is null and pay_anchor is not null)
    or (pay_schedule = 'month_end' and pay_weekday is null and pay_anchor is null));

-- Live ids checked 2026-12-15: 1 Wail, 2 Jouda, 3 Print, 4 Autocollant, 5 Confirmatrice, 6 Investor.
update public.debt_creditors set pay_schedule = 'weekly', pay_weekday = 4 where lower(name) in ('wail', 'jouda');       -- Thursday
update public.debt_creditors set pay_schedule = 'month_end' where lower(name) in ('confirmatrice', 'investor');
update public.debt_creditors set pay_schedule = 'biweekly', pay_anchor = '2026-12-17' where lower(name) = 'print';    -- 17 Dec, 31 Dec, ...
-- Autocollant: no schedule. It is listed only while its balance is not 0.
do $$ begin
  if (select count(*) from public.debt_creditors where pay_schedule is not null) <> 5 then
    raise exception 'expected Wail, Jouda, Print, Confirmatrice and Investor to get a schedule';
  end if;
end $$;

-- ---------------------------------------------------------------- PROPOSED: Page as a creditor (owner to approve or drop)
-- A month-end creditor with a 0 opening (no ledger row, so its balance is 0). Paying "employees payment / page"
-- still counts in profit as "other" and does NOT pay this debt down; see the PR for the trade-off.
insert into public.debt_creditors (name, kind, pay_schedule)
select 'Page', 'worker', 'month_end'
where not exists (select 1 from public.debt_creditors where lower(name) = 'page');
-- ---------------------------------------------------------------- end of proposed block

-- ---------------------------------------------------------------- investor payment approved by the owner
update public.money_categories set proposal = false where key = 'investor payment';

-- ---------------------------------------------------------------- due-date maths
-- Next pay day on or after p_today (so a pay day is "due today"). Dates are Algiers calendar dates.
create or replace function public.debt_next_due(p_schedule text, p_weekday int, p_anchor date, p_today date)
returns date language sql immutable security invoker set search_path = '' as $$
  select case p_schedule
    when 'weekly' then p_today + ((p_weekday - extract(isodow from p_today)::int + 7) % 7)
    when 'biweekly' then p_today + (((p_anchor - p_today) % 14) + 14) % 14
    when 'month_end' then (date_trunc('month', p_today) + interval '1 month' - interval '1 day')::date
  end $$;

-- One row per active creditor that has a schedule or a non-zero balance.
-- bucket 'due' = next pay day within 7 days (0..7), 'later' = further out or no set day.
create or replace function public.debts_due(p_today date default null)
returns table (creditor_id bigint, name text, kind text, balance numeric, pay_schedule text, pay_weekday int,
  pay_anchor date, next_due_date date, days_until int, bucket text)
language plpgsql stable security invoker set search_path = '' as $$
declare d date := coalesce(p_today, public.money_today());
begin
  perform public.ws_assert_admin();
  return query
  select c.id, c.name, c.kind, b.balance, c.pay_schedule, c.pay_weekday, c.pay_anchor, x.due, x.due - d,
         case when x.due - d <= 7 then 'due' else 'later' end
  from public.debt_creditors c
  join public.debt_balances b on b.creditor_id = c.id
  cross join lateral (select public.debt_next_due(c.pay_schedule, c.pay_weekday, c.pay_anchor, d) as due) x
  where c.active and (c.pay_schedule is not null or b.balance <> 0)
  order by 10, 8 nulls last, 4 desc;
end $$;

do $$
declare f regprocedure;
begin
  for f in select p.oid::regprocedure from pg_proc p
           where p.pronamespace = 'public'::regnamespace and p.proname in ('debt_next_due', 'debts_due') loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

commit;
