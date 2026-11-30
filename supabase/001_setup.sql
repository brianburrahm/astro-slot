-- Zodiac Ascendant v12: points-only backend, phase 1.
-- Run as the project owner in the Supabase SQL Editor.
begin;

create table if not exists public.profiles (
 user_id uuid primary key references auth.users(id) on delete cascade,
 nickname text not null check (char_length(nickname) between 1 and 24),
 created_at timestamptz not null default now()
);
create table if not exists public.game_state (
 user_id uuid primary key references public.profiles(user_id) on delete cascade,
 state jsonb not null check (jsonb_typeof(state) = 'object'),
 updated_at timestamptz not null default now()
);
create table if not exists public.spin_history (
 user_id uuid not null references public.profiles(user_id) on delete cascade,
 request_id uuid not null,
 result jsonb not null,
 state_after jsonb not null,
 created_at timestamptz not null default now(),
 primary key(user_id,request_id)
);
create table if not exists public.admin_users (
 user_id uuid primary key references auth.users(id) on delete cascade
);
create table if not exists public.adjustments (
 id bigint generated always as identity primary key,
 user_id uuid not null references public.profiles(user_id) on delete cascade,
 admin_id uuid references auth.users(id) on delete set null,
 extra_spins integer not null check (extra_spins between 1 and 20),
 note text not null check(char_length(note)<=200),
 created_at timestamptz not null default now()
);
alter table public.profiles enable row level security;
alter table public.game_state enable row level security;
alter table public.spin_history enable row level security;
alter table public.admin_users enable row level security;
alter table public.adjustments enable row level security;
revoke all on public.profiles,public.game_state,public.spin_history,public.admin_users,public.adjustments from public,anon,authenticated;
grant select on public.profiles,public.game_state,public.spin_history,public.adjustments to authenticated;
drop policy if exists zodiac_own_profile on public.profiles;
create policy zodiac_own_profile on public.profiles for select to authenticated using ((select auth.uid())=user_id);
drop policy if exists zodiac_own_state on public.game_state;
create policy zodiac_own_state on public.game_state for select to authenticated using ((select auth.uid())=user_id);
drop policy if exists zodiac_own_history on public.spin_history;
create policy zodiac_own_history on public.spin_history for select to authenticated using ((select auth.uid())=user_id);
drop policy if exists zodiac_own_adjustments on public.adjustments;
create policy zodiac_own_adjustments on public.adjustments for select to authenticated using ((select auth.uid())=user_id);

-- Private helper functions are not exposed through the Data API.
create schema if not exists zodiac_private;
revoke all on schema zodiac_private from public,anon,authenticated;
create or replace function zodiac_private.blank_state()
returns jsonb language sql volatile security invoker set search_path='' as $$
 select jsonb_build_object(
 'board',(select jsonb_agg(col order by c) from (select c,(select jsonb_agg(floor(random()*12)::int order by r) from generate_series(0,3) r where c>=0) col from generate_series(0,5) c) t),
 'wilds',jsonb_build_array(0,0,0,0,0,0),'score',0,'credits',20,'free',0,
 'starSpin',0,'starSolved',false,'starChart',floor(random()*11)::int,
 'bonus',false,'sticky',0,'moonBank',0,'last',0,'spins',0,'bestScore',0,
 'lifetimePoints',0,'lifetimeSpins',0,'sessionCount',1,'extraSpins',0)
$$;
revoke all on function zodiac_private.blank_state() from public,anon,authenticated;

create or replace function public.zodiac_get_state(p_nickname text default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
 uid uuid := auth.uid(); result jsonb; nick text;
begin
 if uid is null then raise exception 'Authentication required' using errcode='28000'; end if;
 nick:=left(coalesce(nullif(btrim(p_nickname),''),'Player'),24);
 insert into public.profiles(user_id,nickname) values(uid,nick) on conflict(user_id) do nothing;
 insert into public.game_state(user_id,state) values(uid,zodiac_private.blank_state()) on conflict(user_id) do nothing;
 select jsonb_build_object('nickname',p.nickname,'state',g.state) into result
 from public.game_state g join public.profiles p on p.user_id=g.user_id where g.user_id=uid;
 return result;
end $$;
revoke all on function public.zodiac_get_state(text) from public,anon,authenticated;
grant execute on function public.zodiac_get_state(text) to authenticated;

-- A new session resets session progress, but retains lifetime totals and admin-granted spins.
create or replace function public.zodiac_reset()
returns jsonb language plpgsql security definer set search_path='' as $$
declare uid uuid:=auth.uid(); old jsonb; fresh jsonb;
begin
 if uid is null then raise exception 'Authentication required' using errcode='28000'; end if;
 perform public.zodiac_get_state();
 select state into old from public.game_state where user_id=uid for update;
 fresh:=zodiac_private.blank_state() || jsonb_build_object(
 'bestScore',(old->>'bestScore')::bigint,'lifetimePoints',(old->>'lifetimePoints')::bigint,
 'lifetimeSpins',(old->>'lifetimeSpins')::bigint,'sessionCount',(old->>'sessionCount')::bigint+1,
 'extraSpins',coalesce((old->>'extraSpins')::int,0));
 update public.game_state set state=fresh,updated_at=now() where user_id=uid;
 return fresh;
end $$;
revoke all on function public.zodiac_reset() from public,anon,authenticated;
grant execute on function public.zodiac_reset() to authenticated;

-- Administrator-only listing. Membership must be assigned via the SQL Editor.
create or replace function public.zodiac_admin_players()
returns table(user_id uuid,nickname text,state jsonb,updated_at timestamptz)
language plpgsql security definer set search_path='' as $$
begin
 if auth.uid() is null or not exists(select 1 from public.admin_users a where a.user_id=auth.uid()) then
  raise exception 'Administrator required' using errcode='42501';
 end if;
 return query select p.user_id,p.nickname,g.state,g.updated_at
 from public.profiles p join public.game_state g on g.user_id=p.user_id order by g.updated_at desc;
end $$;
revoke all on function public.zodiac_admin_players() from public,anon,authenticated;
grant execute on function public.zodiac_admin_players() to authenticated;

-- Points-only complimentary arcade spins, with an audit record; no monetary fields.
create or replace function public.zodiac_admin_grant(p_user_id uuid,p_count integer,p_note text default '')
returns jsonb language plpgsql security definer set search_path='' as $$
declare uid uuid:=auth.uid(); st jsonb; balance integer;
begin
 if uid is null or not exists(select 1 from public.admin_users a where a.user_id=uid) then
  raise exception 'Administrator required' using errcode='42501';
 end if;
 if p_count is null or p_count not between 1 and 20 then raise exception 'Grant must be 1 to 20 spins'; end if;
 select state into st from public.game_state where user_id=p_user_id for update;
 if not found then raise exception 'Player not found'; end if;
 balance:=coalesce((st->>'extraSpins')::int,0)+p_count;
 if balance>100 then raise exception 'Extra spin balance cannot exceed 100'; end if;
 st:=jsonb_set(st,'{extraSpins}',to_jsonb(balance));
 update public.game_state set state=st,updated_at=now() where user_id=p_user_id;
 insert into public.adjustments(user_id,admin_id,extra_spins,note) values(p_user_id,uid,p_count,left(coalesce(p_note,''),200));
 return st;
end $$;
revoke all on function public.zodiac_admin_grant(uuid,integer,text) from public,anon,authenticated;
grant execute on function public.zodiac_admin_grant(uuid,integer,text) to authenticated;
commit;

-- Verification: the result should list five public tables with rowsecurity=true.
select tablename,rowsecurity from pg_catalog.pg_tables
where schemaname='public' and tablename in ('profiles','game_state','spin_history','admin_users','adjustments')
order by tablename;
