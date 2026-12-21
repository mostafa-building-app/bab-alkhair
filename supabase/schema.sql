-- باب خير — Supabase schema (multi-group)
-- Run in Supabase SQL editor after creating the project. EGP only.
-- Model (Mohamed's words): a user registers with a login name (اسم الدخول)
-- and creates a fund (صندوق) by naming it (اسم الصندوق); whoever creates the
-- fund is its admin and adds the members to it by login name. Many
-- independent funds; a user may belong to several, admin of one and member
-- of another. Role lives in group_members, never on the profile.
-- (Tables keep the generic name "groups" for a fund.)
-- Secrecy inside each group: a member reads ONLY their own contribution rows
-- (amount+receipt); that group's admin reads all of that group's rows;
-- non-members read nothing of the group. Disbursements are transparent to
-- the group's members only. Aggregates come from membership-checked
-- functions that expose totals + participant COUNT only (no names/amounts).
-- Contributions enter totals immediately on insert — no confirmation state.

create extension if not exists pgcrypto;

create table public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  login_name text not null unique
    check (login_name ~ '^[a-z0-9_.-]{3,30}$'),  -- اسم الدخول, lowercase
  display_name text not null,
  created_at timestamptz not null default now()
);

create table public.groups (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  created_by uuid not null references public.profiles(id),
  created_at timestamptz not null default now()
);

create table public.group_members (
  group_id uuid not null references public.groups(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  role text not null default 'member' check (role in ('admin','member')),
  joined_at timestamptz not null default now(),
  primary key (group_id, user_id)
);
-- Exactly one admin per group (Mohamed's decision).
create unique index one_admin_per_group
  on public.group_members (group_id) where role = 'admin';

create table public.group_invites (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.groups(id) on delete cascade,
  login_name text,           -- set for manual add by login name; null for invite links
  token uuid not null default gen_random_uuid(),  -- invite-link token
  expires_at timestamptz not null default now() + interval '14 days',
  invited_by uuid not null references public.profiles(id),
  accepted_by uuid references public.profiles(id),
  accepted_at timestamptz,
  created_at timestamptz not null default now()
);

create table public.contributions (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.groups(id) on delete cascade,
  member_id uuid not null references public.profiles(id),
  type text not null check (type in ('sadaqah','zakat')),
  amount numeric(14,2) not null check (amount > 0),
  date date not null default current_date,
  receipt_path text,               -- storage path: receipts/<group_id>/<user_id>/...
  note text default '',
  created_at timestamptz not null default now()
);

create table public.disbursements (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.groups(id) on delete cascade,
  type text not null check (type in ('sadaqah','zakat')),
  category text not null,
  amount numeric(14,2) not null check (amount > 0),
  date date not null default current_date,
  photo_path text,                 -- storage path: disbursements/<group_id>/...
  note text default '',
  created_by uuid not null references public.profiles(id),
  created_at timestamptz not null default now()
);

create table public.audit_log (
  id bigint generated always as identity primary key,
  group_id uuid references public.groups(id) on delete cascade,
  action text not null,
  actor uuid references public.profiles(id),
  ref_id uuid,
  detail text default '',
  created_at timestamptz not null default now()
);

create index contributions_group_idx on public.contributions (group_id, date);
create index disbursements_group_idx on public.disbursements (group_id, date);
create index audit_group_idx on public.audit_log (group_id, created_at);

-- Helpers (security definer so RLS policies can check membership without recursion)
create or replace function public.is_group_member(gid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.group_members
                 where group_id = gid and user_id = auth.uid());
$$;
create or replace function public.is_group_admin(gid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.group_members
                 where group_id = gid and user_id = auth.uid() and role = 'admin');
$$;

alter table public.profiles enable row level security;
alter table public.groups enable row level security;
alter table public.group_members enable row level security;
alter table public.group_invites enable row level security;
alter table public.contributions enable row level security;
alter table public.disbursements enable row level security;
alter table public.audit_log enable row level security;

-- Profiles: own profile; a group's admin sees that group's members' profiles.
create policy profiles_read on public.profiles for select using (
  id = auth.uid()
  or exists (select 1 from public.group_members gm
             where gm.user_id = profiles.id and public.is_group_admin(gm.group_id))
);
create policy profiles_self_write on public.profiles for insert
  with check (id = auth.uid());
create policy profiles_self_update on public.profiles for update
  using (id = auth.uid()) with check (id = auth.uid());

-- Groups: members see their groups. Creation goes through create_group()
-- below so the creator atomically becomes the group's admin.
create policy groups_read on public.groups for select
  using (public.is_group_member(id));
create policy groups_admin_update on public.groups for update
  using (public.is_group_admin(id)) with check (public.is_group_admin(id));

-- Create a fund by name (اسم الصندوق); creator becomes its admin.
create or replace function public.create_group(group_name text)
returns uuid language plpgsql security definer set search_path = public as $$
declare gid uuid;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  if coalesce(trim(group_name),'') = '' then raise exception 'group name required'; end if;
  insert into public.groups(name, created_by) values (trim(group_name), auth.uid())
    returning id into gid;
  insert into public.group_members(group_id, user_id, role)
    values (gid, auth.uid(), 'admin');
  insert into public.audit_log(group_id, action, actor, ref_id, detail)
    values (gid, 'group_created', auth.uid(), gid, trim(group_name));
  return gid;
end $$;
grant execute on function public.create_group(text) to authenticated;

-- Admin transfer: current admin hands the fund to another member and becomes
-- a regular member, atomically (old admin demoted first so the one-admin
-- unique index never sees two admins), with an audit entry.
create or replace function public.transfer_admin(gid uuid, new_admin uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_group_admin(gid) then
    raise exception 'only the current fund admin can transfer admin rights';
  end if;
  if new_admin = auth.uid() then raise exception 'you are already the admin'; end if;
  if not exists (select 1 from public.group_members
                  where group_id = gid and user_id = new_admin) then
    raise exception 'target is not a member of this fund';
  end if;
  update public.group_members set role = 'member'
   where group_id = gid and user_id = auth.uid();
  update public.group_members set role = 'admin'
   where group_id = gid and user_id = new_admin;
  insert into public.audit_log(group_id, action, actor, ref_id, detail)
    values (gid, 'admin_transfer', auth.uid(), gid,
            'admin transferred to ' || new_admin::text);
end $$;
grant execute on function public.transfer_admin(uuid, uuid) to authenticated;

-- Members: a group's members see the member list rows of their group
-- (names in UI are shown to the admin only; amounts are never here).
-- Only the group's admin adds/removes members (directly or via invite accept).
create policy members_read on public.group_members for select
  using (public.is_group_member(group_id));
create policy members_admin_write on public.group_members for all
  using (public.is_group_admin(group_id))
  with check (public.is_group_admin(group_id));

-- Join paths: (1) admin generates an invite LINK (token, 14-day expiry) and
-- anyone signed in who opens it joins; (2) admin manually adds a member by
-- login name (invite row bound to that login_name, or direct member insert).
-- Invites: only the group's admin creates/reads them. Acceptance goes
-- through accept_invite() so an invitee need not see the group beforehand.
create policy invites_admin on public.group_invites for all
  using (public.is_group_admin(group_id))
  with check (public.is_group_admin(group_id) and invited_by = auth.uid());

create or replace function public.accept_invite(invite_token uuid)
returns uuid language plpgsql security definer set search_path = public as $$
declare inv public.group_invites%rowtype;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  select * into inv from public.group_invites
   where token = invite_token and accepted_at is null and expires_at > now();
  if not found then raise exception 'invite not found or already used'; end if;
  -- Manual-add invites are bound to a login name; open invite links are not.
  if inv.login_name is not null and not exists (
       select 1 from public.profiles
        where id = auth.uid() and login_name = inv.login_name) then
    raise exception 'this invite is for login name %', inv.login_name;
  end if;
  insert into public.group_members(group_id, user_id, role)
    values (inv.group_id, auth.uid(), 'member')
    on conflict (group_id, user_id) do nothing;
  update public.group_invites
     set accepted_by = auth.uid(), accepted_at = now() where id = inv.id;
  insert into public.audit_log(group_id, action, actor, ref_id, detail)
    values (inv.group_id, 'invite_accepted', auth.uid(), inv.id, coalesce(inv.login_name,''));
  return inv.group_id;
end $$;
grant execute on function public.accept_invite(uuid) to authenticated;

-- Contributions: THE secrecy rule, scoped per group.
create policy contrib_read on public.contributions for select using (
  member_id = auth.uid() or public.is_group_admin(group_id)
);
create policy contrib_insert_own on public.contributions for insert with check (
  member_id = auth.uid() and public.is_group_member(group_id)
);
-- No member update/delete. The group's admin may correct (audit at app level).
create policy contrib_admin_update on public.contributions for update
  using (public.is_group_admin(group_id)) with check (public.is_group_admin(group_id));
create policy contrib_admin_delete on public.contributions for delete
  using (public.is_group_admin(group_id));

-- Disbursements: transparent to the group's members, writable by its admin only.
create policy disb_read on public.disbursements for select
  using (public.is_group_member(group_id));
create policy disb_admin_write on public.disbursements for all
  using (public.is_group_admin(group_id))
  with check (public.is_group_admin(group_id) and created_by = auth.uid());

-- Audit log: the group's admin reads; inserts happen via triggers/RPCs.
create policy audit_admin_read on public.audit_log for select
  using (public.is_group_admin(group_id));

-- Balance guard: disbursement may not exceed THAT GROUP's balance of that
-- type (carry-over across months automatic, groups never share balances).
create or replace function public.check_disbursement_balance()
returns trigger language plpgsql security definer set search_path = public as $$
declare bal numeric;
begin
  select coalesce((select sum(amount) from public.contributions
                    where group_id = new.group_id and type = new.type),0)
       - coalesce((select sum(amount) from public.disbursements
                    where group_id = new.group_id and type = new.type),0)
    into bal;
  if new.amount > bal then
    raise exception 'amount exceeds available % balance (%) in this group', new.type, bal;
  end if;
  return new;
end $$;
create trigger trg_disb_balance before insert on public.disbursements
  for each row execute function public.check_disbursement_balance();

-- Audit triggers
create or replace function public.audit_row()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.audit_log(group_id, action, actor, ref_id, detail)
  values (new.group_id, tg_argv[0], auth.uid(), new.id, tg_table_name);
  return new;
end $$;
create trigger trg_audit_contrib after insert on public.contributions
  for each row execute function public.audit_row('contribution');
create trigger trg_audit_disb after insert on public.disbursements
  for each row execute function public.audit_row('disbursement');

-- Aggregates for members: membership-checked functions (a plain view would
-- leak other groups' totals). Totals + participant COUNT only.
create or replace function public.group_month_totals(gid uuid, month_start date)
returns table(participants bigint, total numeric, sadaqah_total numeric, zakat_total numeric)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_group_member(gid) then raise exception 'not a member of this group'; end if;
  return query
  select count(distinct member_id),
         coalesce(sum(amount),0),
         coalesce(sum(amount) filter (where type='sadaqah'),0),
         coalesce(sum(amount) filter (where type='zakat'),0)
  from public.contributions
  where group_id = gid
    and date >= date_trunc('month', month_start)::date
    and date <  (date_trunc('month', month_start) + interval '1 month')::date;
end $$;
grant execute on function public.group_month_totals(uuid, date) to authenticated;

create or replace function public.group_balances(gid uuid)
returns table(type text, balance numeric)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_group_member(gid) then raise exception 'not a member of this group'; end if;
  return query
  select t.type,
         coalesce((select sum(amount) from public.contributions c
                    where c.group_id = gid and c.type = t.type),0)
       - coalesce((select sum(amount) from public.disbursements d
                    where d.group_id = gid and d.type = t.type),0)
  from (values ('sadaqah'),('zakat')) as t(type);
end $$;
grant execute on function public.group_balances(uuid) to authenticated;

-- Storage buckets + policies are created at the end of this file.

-- Manual add by login name: if that login is already registered, add them
-- directly; otherwise record a bound invite they claim on first sign-in.
create or replace function public.add_member_by_login(gid uuid, member_login text)
returns text language plpgsql security definer set search_path = public as $$
declare target uuid; login_norm text := lower(trim(member_login));
begin
  if not public.is_group_admin(gid) then
    raise exception 'only the fund admin can add members';
  end if;
  select id into target from public.profiles where login_name = login_norm;
  if target is not null then
    insert into public.group_members(group_id, user_id, role)
      values (gid, target, 'member')
      on conflict (group_id, user_id) do nothing;
    insert into public.audit_log(group_id, action, actor, ref_id, detail)
      values (gid, 'member_added', auth.uid(), target, login_norm);
    return 'added';
  end if;
  insert into public.group_invites(group_id, login_name, invited_by)
    values (gid, login_norm, auth.uid());
  insert into public.audit_log(group_id, action, actor, ref_id, detail)
    values (gid, 'invite_by_login', auth.uid(), gid, login_norm);
  return 'invited';
end $$;
grant execute on function public.add_member_by_login(uuid, text) to authenticated;

-- On first sign-in, join every fund whose admin invited my login name.
create or replace function public.claim_manual_invites()
returns int language plpgsql security definer set search_path = public as $$
declare n int := 0; inv record; my_login text;
begin
  select login_name into my_login from public.profiles where id = auth.uid();
  if my_login is null then return 0; end if;
  for inv in select * from public.group_invites
              where login_name = my_login and accepted_at is null
                and expires_at > now()
  loop
    insert into public.group_members(group_id, user_id, role)
      values (inv.group_id, auth.uid(), 'member')
      on conflict (group_id, user_id) do nothing;
    update public.group_invites
       set accepted_by = auth.uid(), accepted_at = now() where id = inv.id;
    insert into public.audit_log(group_id, action, actor, ref_id, detail)
      values (inv.group_id, 'invite_accepted', auth.uid(), inv.id, my_login);
    n := n + 1;
  end loop;
  return n;
end $$;
grant execute on function public.claim_manual_invites() to authenticated;

-- Table privileges for signed-in users (RLS above still governs every row).
grant select, insert, update, delete on
  public.profiles, public.groups, public.group_members, public.group_invites,
  public.contributions, public.disbursements
  to authenticated;
grant select on public.audit_log to authenticated;
grant usage, select on sequence public.audit_log_id_seq to authenticated;

-- Storage: private buckets; paths receipts/<group_id>/<user_id>/<file> and
-- disbursements/<group_id>/<file>.
insert into storage.buckets (id, name, public) values
  ('receipts','receipts',false), ('disbursements','disbursements',false)
on conflict (id) do nothing;

drop policy if exists receipts_insert_own on storage.objects;
create policy receipts_insert_own on storage.objects for insert to authenticated
  with check (bucket_id = 'receipts'
    and (storage.foldername(name))[2] = auth.uid()::text
    and public.is_group_member(((storage.foldername(name))[1])::uuid));
drop policy if exists receipts_read on storage.objects;
create policy receipts_read on storage.objects for select to authenticated
  using (bucket_id = 'receipts'
    and ((storage.foldername(name))[2] = auth.uid()::text
         or public.is_group_admin(((storage.foldername(name))[1])::uuid)));

drop policy if exists disb_photo_insert_admin on storage.objects;
create policy disb_photo_insert_admin on storage.objects for insert to authenticated
  with check (bucket_id = 'disbursements'
    and public.is_group_admin(((storage.foldername(name))[1])::uuid));
drop policy if exists disb_photo_read_members on storage.objects;
create policy disb_photo_read_members on storage.objects for select to authenticated
  using (bucket_id = 'disbursements'
    and public.is_group_member(((storage.foldername(name))[1])::uuid));

-- =====================================================================
-- MIGRATION 2026-12-22: aid cases (الحالات) — safe on the LIVE database.
-- To upgrade the existing live project, run ONLY this section (from here
-- to the end of file) in the SQL Editor; every statement is idempotent
-- (if not exists / drop policy if exists / create or replace). On a fresh
-- project, running the whole file top-to-bottom also works.
-- Cases belong to ONE fund: only that fund's members can read them, only
-- that fund's admin adds cases and records transfers to them. A transfer
-- is a disbursement linked by case_id, so zakat/sadaqah balances and the
-- balance guard apply unchanged. Status (open/completed) is derived from
-- remaining = amount_needed - sum(transfers); it is not stored.
-- =====================================================================

create table if not exists public.cases (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.groups(id) on delete cascade,
  title text not null,
  description text default '',
  category text not null check (category in
    ('أدوية','كشوفات','زواج','مساعدة','مواد غذائية','أخرى')),
  amount_needed numeric(14,2) not null check (amount_needed > 0),
  created_by uuid not null references public.profiles(id),
  created_at timestamptz not null default now()
);

alter table public.disbursements
  add column if not exists case_id uuid references public.cases(id) on delete set null;

create index if not exists cases_group_idx on public.cases (group_id, created_at);
create index if not exists disbursements_case_idx on public.disbursements (case_id);

alter table public.cases enable row level security;

-- Cases: visible to that fund's members only; writable by its admin only.
drop policy if exists cases_read on public.cases;
create policy cases_read on public.cases for select
  using (public.is_group_member(group_id));
drop policy if exists cases_admin_write on public.cases;
create policy cases_admin_write on public.cases for all
  using (public.is_group_admin(group_id))
  with check (public.is_group_admin(group_id) and created_by = auth.uid());

grant select, insert, update, delete on public.cases to authenticated;

-- Case guard: a transfer must target a case of the SAME fund and may not
-- exceed the case's remaining amount (so a case completes exactly at 0
-- remaining and can never be over-funded). The existing balance guard
-- still caps it by that fund's zakat/sadaqah balance.
create or replace function public.check_case_transfer()
returns trigger language plpgsql security definer set search_path = public as $$
declare needed numeric; already numeric;
begin
  if new.case_id is null then return new; end if;
  select amount_needed into needed from public.cases
   where id = new.case_id and group_id = new.group_id;
  if needed is null then
    raise exception 'case does not belong to this group';
  end if;
  select coalesce(sum(amount),0) into already from public.disbursements
   where case_id = new.case_id and id <> new.id;
  if already + new.amount > needed then
    raise exception 'amount exceeds case remaining (%)', needed - already;
  end if;
  return new;
end $$;
drop trigger if exists trg_case_transfer on public.disbursements;
create trigger trg_case_transfer before insert or update on public.disbursements
  for each row execute function public.check_case_transfer();

-- Audit: case creation joins the fund's audit log (transfers already audit
-- as disbursements).
drop trigger if exists trg_audit_case on public.cases;
create trigger trg_audit_case after insert on public.cases
  for each row execute function public.audit_row('case_created');
-- ===== END MIGRATION 2026-12-22 (aid cases) =====
