-- باب الخير اللي بينا — Supabase schema
-- Run in Supabase SQL editor after creating the project. EGP only, one admin.
-- Secrecy model: a member can read ONLY their own contribution rows (amount+receipt).
-- The admin reads all. Everyone (authenticated members) reads disbursements (transparent)
-- and aggregate totals via views that never expose per-member amounts or names.
-- Contributions enter totals immediately on insert — no confirmation/pending state.

create extension if not exists pgcrypto;

create table public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null,
  role text not null default 'member' check (role in ('admin','member')),
  created_at timestamptz not null default now()
);

create table public.contributions (
  id uuid primary key default gen_random_uuid(),
  member_id uuid not null references public.profiles(id),
  type text not null check (type in ('sadaqah','zakat')),
  amount numeric(14,2) not null check (amount > 0),
  date date not null default current_date,
  receipt_path text,               -- storage path in 'receipts' bucket, optional
  note text default '',
  created_at timestamptz not null default now()
);

create table public.disbursements (
  id uuid primary key default gen_random_uuid(),
  type text not null check (type in ('sadaqah','zakat')),
  category text not null,
  amount numeric(14,2) not null check (amount > 0),
  date date not null default current_date,
  photo_path text,                 -- storage path in 'disbursements' bucket
  note text default '',
  created_by uuid not null references public.profiles(id),
  created_at timestamptz not null default now()
);

create table public.audit_log (
  id bigint generated always as identity primary key,
  action text not null,
  actor uuid references public.profiles(id),
  ref_id uuid,
  detail text default '',
  created_at timestamptz not null default now()
);

-- Helper: is the caller the admin?
create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'admin');
$$;

alter table public.profiles enable row level security;
alter table public.contributions enable row level security;
alter table public.disbursements enable row level security;
alter table public.audit_log enable row level security;

-- Profiles: everyone sees own profile; admin sees all (names never shown to members in UI).
create policy profiles_self on public.profiles for select using (id = auth.uid() or public.is_admin());
create policy profiles_admin_write on public.profiles for all using (public.is_admin()) with check (public.is_admin());

-- Contributions: THE secrecy rule.
create policy contrib_read on public.contributions for select
  using (member_id = auth.uid() or public.is_admin());
create policy contrib_insert_own on public.contributions for insert
  with check (member_id = auth.uid());
-- No member update/delete. Admin may correct with an audit entry (app-level).
create policy contrib_admin_update on public.contributions for update
  using (public.is_admin()) with check (public.is_admin());
create policy contrib_admin_delete on public.contributions for delete
  using (public.is_admin());

-- Disbursements: transparent to all members, writable by admin only.
create policy disb_read on public.disbursements for select using (auth.uid() is not null);
create policy disb_admin_write on public.disbursements for all
  using (public.is_admin()) with check (public.is_admin());

-- Audit log: admin reads; inserts happen via triggers below.
create policy audit_admin_read on public.audit_log for select using (public.is_admin());

-- Balance guard: disbursement may not exceed the type's balance
-- (all contributions of that type minus all disbursements of that type; carry-over automatic).
create or replace function public.check_disbursement_balance()
returns trigger language plpgsql security definer set search_path = public as $$
declare bal numeric;
begin
  select coalesce((select sum(amount) from public.contributions where type = new.type),0)
       - coalesce((select sum(amount) from public.disbursements where type = new.type),0)
    into bal;
  if new.amount > bal then
    raise exception 'amount exceeds available % balance (%)', new.type, bal;
  end if;
  return new;
end $$;
create trigger trg_disb_balance before insert on public.disbursements
  for each row execute function public.check_disbursement_balance();

-- Audit triggers
create or replace function public.audit_row()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.audit_log(action, actor, ref_id, detail)
  values (tg_argv[0], auth.uid(), new.id, tg_table_name);
  return new;
end $$;
create trigger trg_audit_contrib after insert on public.contributions
  for each row execute function public.audit_row('contribution');
create trigger trg_audit_disb after insert on public.disbursements
  for each row execute function public.audit_row('disbursement');

-- Aggregate views for members: totals and participant COUNT only — no names, no per-member amounts.
-- security_invoker = false so the view owner reads base tables; the view itself exposes only aggregates.
create or replace view public.month_totals with (security_invoker = false) as
select date_trunc('month', date)::date as month,
       count(distinct member_id) as participants,
       sum(amount) as total,
       sum(amount) filter (where type='sadaqah') as sadaqah_total,
       sum(amount) filter (where type='zakat') as zakat_total
from public.contributions
group by 1;

create or replace view public.balances with (security_invoker = false) as
select t.type,
       coalesce((select sum(amount) from public.contributions c where c.type=t.type),0)
     - coalesce((select sum(amount) from public.disbursements d where d.type=t.type),0) as balance
from (values ('sadaqah'),('zakat')) as t(type);

grant select on public.month_totals, public.balances to authenticated;

-- Storage buckets (create in dashboard or uncomment):
-- insert into storage.buckets (id, name, public) values ('receipts','receipts',false), ('disbursements','disbursements',false);
-- Storage policies to add in dashboard:
--   receipts: member uploads/reads own folder (auth.uid()::text = (storage.foldername(name))[1]); admin reads all.
--   disbursements: admin uploads; all authenticated read.
