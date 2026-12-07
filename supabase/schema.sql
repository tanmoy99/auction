-- =====================================================================
-- Cricket Auction - database schema
-- Run this whole file once in Supabase: Dashboard -> SQL Editor -> New query -> Run
-- It is safe to re-run (drops and recreates functions/policies, keeps data).
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------

-- One row per login. role = 'organiser' (runs tournaments) or 'owner' (team owner, can only bid)
create table if not exists public.profiles (
  id uuid primary key references auth.users on delete cascade,
  role text not null default 'organiser' check (role in ('organiser', 'owner')),
  full_name text,
  created_at timestamptz not null default now()
);

create table if not exists public.tournaments (
  id uuid primary key default gen_random_uuid(),
  organiser_id uuid not null default auth.uid() references auth.users on delete cascade,
  name text not null,
  venue text,
  starts_on date,
  team_budget integer not null default 100000 check (team_budget > 0),
  base_price integer not null default 500 check (base_price > 0),
  min_squad integer not null default 11 check (min_squad >= 0),
  max_squad integer not null default 15 check (max_squad > 0),
  bid_timer_seconds integer not null default 30 check (bid_timer_seconds >= 0),
  -- bid increments by slab: below "upto" the step is "step". Last slab has upto = null.
  increment_slabs jsonb not null default '[{"upto":5000,"step":500},{"upto":20000,"step":1000},{"upto":null,"step":2000}]',
  registration_open boolean not null default true,
  registration_token uuid not null default gen_random_uuid() unique,
  status text not null default 'setup' check (status in ('setup', 'live', 'completed')),
  created_at timestamptz not null default now()
);

create table if not exists public.teams (
  id uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references public.tournaments on delete cascade,
  name text not null,
  short_name text,
  color text not null default '#059669',
  logo_url text,
  owner_name text,
  owner_user_id uuid references auth.users on delete set null,
  owner_login text,
  purse integer not null check (purse >= 0),
  spent integer not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists teams_tournament_idx on public.teams (tournament_id);

create table if not exists public.players (
  id uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references public.tournaments on delete cascade,
  name text not null,
  role text,
  batting_style text,
  bowling_style text,
  age integer,
  city text,
  photo_url text,
  category text,
  base_price integer not null check (base_price > 0),
  status text not null default 'available' check (status in ('pending', 'available', 'sold', 'unsold')),
  team_id uuid references public.teams on delete set null,
  sold_price integer,
  source text not null default 'manual',
  created_at timestamptz not null default now()
);
create index if not exists players_tournament_idx on public.players (tournament_id);
create index if not exists players_team_idx on public.players (team_id);

-- Phone numbers are kept apart so the public big screen can never read them
create table if not exists public.player_contacts (
  player_id uuid primary key references public.players on delete cascade,
  tournament_id uuid not null references public.tournaments on delete cascade,
  phone text
);
create index if not exists player_contacts_phone_idx on public.player_contacts (tournament_id, phone);

-- Exactly one row per tournament: what is on the auction stage right now
create table if not exists public.auction_state (
  tournament_id uuid primary key references public.tournaments on delete cascade,
  player_id uuid references public.players on delete set null,
  current_bid integer,
  leading_team_id uuid references public.teams on delete set null,
  phase text not null default 'idle' check (phase in ('idle', 'bidding', 'sold', 'unsold')),
  ends_at timestamptz,
  updated_at timestamptz not null default now()
);

create table if not exists public.bids (
  id bigint generated always as identity primary key,
  tournament_id uuid not null references public.tournaments on delete cascade,
  player_id uuid not null references public.players on delete cascade,
  team_id uuid not null references public.teams on delete cascade,
  amount integer not null,
  created_at timestamptz not null default now()
);
create index if not exists bids_player_idx on public.bids (tournament_id, player_id, created_at desc);

-- ---------------------------------------------------------------------
-- Triggers
-- ---------------------------------------------------------------------

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, role, full_name)
  values (
    new.id,
    case when new.raw_app_meta_data->>'role' = 'owner' then 'owner' else 'organiser' end,
    new.raw_user_meta_data->>'full_name'
  )
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- Supabase sets app_metadata (our "owner" flag) just after the insert, so keep the profile in sync on update too
create or replace function public.handle_user_role_change() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.raw_app_meta_data->>'role' = 'owner' then
    update public.profiles set role = 'owner' where id = new.id and role <> 'owner';
  end if;
  return new;
end $$;

drop trigger if exists on_auth_user_role_change on auth.users;
create trigger on_auth_user_role_change after update of raw_app_meta_data on auth.users
  for each row execute function public.handle_user_role_change();

create or replace function public.handle_new_tournament() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.auction_state (tournament_id) values (new.id) on conflict do nothing;
  return new;
end $$;

drop trigger if exists on_tournament_created on public.tournaments;
create trigger on_tournament_created after insert on public.tournaments
  for each row execute function public.handle_new_tournament();

-- ---------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------

create or replace function public.is_organiser(p_tournament uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.tournaments where id = p_tournament and organiser_id = auth.uid());
$$;

-- Step to add on top of the current bid (mirrors bidStep() in src/lib/format.ts)
create or replace function public.bid_step(p_slabs jsonb, p_amount integer) returns integer
language sql immutable as $$
  select coalesce((
    select (s.value->>'step')::integer
    from jsonb_array_elements(p_slabs) with ordinality as s(value, idx)
    where coalesce(s.value->>'upto', '') = '' or p_amount < (s.value->>'upto')::integer
    order by s.idx
    limit 1
  ), 500);
$$;

create or replace function public.server_now() returns timestamptz
language sql stable as $$ select now() $$;

-- ---------------------------------------------------------------------
-- Auction functions (all bidding goes through these, never direct table writes)
-- ---------------------------------------------------------------------

-- Internal: validates and records a bid. Row lock on auction_state makes
-- simultaneous bids safe - only one can win each increment.
create or replace function public.apply_bid(p_tournament uuid, p_team uuid, p_amount integer)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  st public.auction_state%rowtype;
  t public.tournaments%rowtype;
  tm public.teams%rowtype;
  p public.players%rowtype;
  v_min integer;
  v_squad integer;
  v_max integer;
begin
  select * into st from public.auction_state where tournament_id = p_tournament for update;
  if not found or st.phase <> 'bidding' or st.player_id is null then
    raise exception 'Bidding is not open right now';
  end if;
  if st.ends_at is not null and now() > st.ends_at then
    raise exception 'Time is up for this player';
  end if;

  select * into tm from public.teams where id = p_team and tournament_id = p_tournament;
  if not found then raise exception 'Team not found'; end if;
  if st.leading_team_id = tm.id then raise exception 'You already have the highest bid'; end if;

  select * into t from public.tournaments where id = p_tournament;
  select * into p from public.players where id = st.player_id;

  v_min := case when st.current_bid is null then p.base_price
                else st.current_bid + public.bid_step(t.increment_slabs, st.current_bid) end;
  if p_amount < v_min then raise exception 'Minimum bid is Rs %', v_min; end if;

  select count(*) into v_squad from public.players where team_id = tm.id and status = 'sold';
  if v_squad >= t.max_squad then raise exception 'Squad is full (% players)', t.max_squad; end if;

  -- keep enough money to fill the remaining minimum squad at base price
  v_max := (tm.purse - tm.spent) - greatest(t.min_squad - v_squad - 1, 0) * t.base_price;
  if p_amount > v_max then
    raise exception 'Not enough purse. Max bid allowed is Rs %', greatest(v_max, 0);
  end if;

  update public.auction_state
     set current_bid = p_amount,
         leading_team_id = tm.id,
         ends_at = case when t.bid_timer_seconds > 0 then now() + make_interval(secs => t.bid_timer_seconds) end,
         updated_at = now()
   where tournament_id = p_tournament;

  insert into public.bids (tournament_id, player_id, team_id, amount)
  values (p_tournament, st.player_id, tm.id, p_amount);

  return jsonb_build_object('amount', p_amount, 'team_id', tm.id);
end $$;

-- Team owner bids for their own team
create or replace function public.place_bid(p_tournament uuid, p_amount integer)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_team uuid;
begin
  select id into v_team from public.teams
   where tournament_id = p_tournament and owner_user_id = auth.uid();
  if v_team is null then raise exception 'You are not a team owner in this tournament'; end if;
  return public.apply_bid(p_tournament, v_team, p_amount);
end $$;

-- Organiser bids on behalf of a team (owner bidding by hand-raise in the room)
create or replace function public.admin_bid(p_tournament uuid, p_team uuid, p_amount integer)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public.is_organiser(p_tournament) then raise exception 'Only the organiser can do this'; end if;
  return public.apply_bid(p_tournament, p_team, p_amount);
end $$;

create or replace function public.start_player(p_tournament uuid, p_player uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  st public.auction_state%rowtype;
  t public.tournaments%rowtype;
  p public.players%rowtype;
begin
  if not public.is_organiser(p_tournament) then raise exception 'Only the organiser can do this'; end if;
  select * into st from public.auction_state where tournament_id = p_tournament for update;
  if st.phase = 'bidding' then raise exception 'Finish the current player first'; end if;

  select * into p from public.players where id = p_player and tournament_id = p_tournament;
  if not found or p.status not in ('available', 'unsold') then
    raise exception 'This player is not available for auction';
  end if;

  select * into t from public.tournaments where id = p_tournament;
  update public.auction_state
     set player_id = p_player,
         current_bid = null,
         leading_team_id = null,
         phase = 'bidding',
         ends_at = case when t.bid_timer_seconds > 0 then now() + make_interval(secs => t.bid_timer_seconds) end,
         updated_at = now()
   where tournament_id = p_tournament;
  update public.tournaments set status = 'live' where id = p_tournament and status = 'setup';
end $$;

-- Close bidding: sold to the highest bidder, or unsold if nobody bid
create or replace function public.close_player(p_tournament uuid)
returns text language plpgsql security definer set search_path = public as $$
declare
  st public.auction_state%rowtype;
begin
  if not public.is_organiser(p_tournament) then raise exception 'Only the organiser can do this'; end if;
  select * into st from public.auction_state where tournament_id = p_tournament for update;
  if st.phase <> 'bidding' then raise exception 'No player is being auctioned'; end if;

  if st.leading_team_id is not null then
    update public.players set status = 'sold', team_id = st.leading_team_id, sold_price = st.current_bid
     where id = st.player_id;
    update public.teams set spent = spent + st.current_bid where id = st.leading_team_id;
    update public.auction_state set phase = 'sold', ends_at = null, updated_at = now()
     where tournament_id = p_tournament;
    return 'sold';
  end if;

  update public.players set status = 'unsold' where id = st.player_id;
  update public.auction_state set phase = 'unsold', ends_at = null, updated_at = now()
   where tournament_id = p_tournament;
  return 'unsold';
end $$;

-- Take the current player off the stage without a result (bids are kept as history)
create or replace function public.cancel_player(p_tournament uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_organiser(p_tournament) then raise exception 'Only the organiser can do this'; end if;
  update public.auction_state
     set player_id = null, current_bid = null, leading_team_id = null, phase = 'idle', ends_at = null, updated_at = now()
   where tournament_id = p_tournament;
end $$;

create or replace function public.reset_timer(p_tournament uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_secs integer;
begin
  if not public.is_organiser(p_tournament) then raise exception 'Only the organiser can do this'; end if;
  select bid_timer_seconds into v_secs from public.tournaments where id = p_tournament;
  update public.auction_state
     set ends_at = case when v_secs > 0 then now() + make_interval(secs => v_secs) end, updated_at = now()
   where tournament_id = p_tournament and phase = 'bidding';
end $$;

-- Undo a sale / send a player back to the auction pool
create or replace function public.release_player(p_player uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  p public.players%rowtype;
begin
  select * into p from public.players where id = p_player for update;
  if not found or not public.is_organiser(p.tournament_id) then raise exception 'Only the organiser can do this'; end if;
  if exists (select 1 from public.auction_state where player_id = p_player and phase = 'bidding') then
    raise exception 'This player is being auctioned right now';
  end if;
  if p.status = 'sold' and p.team_id is not null then
    update public.teams set spent = greatest(spent - coalesce(p.sold_price, 0), 0) where id = p.team_id;
  end if;
  update public.players set status = 'available', team_id = null, sold_price = null where id = p_player;
end $$;

-- Directly put a player in a team (icon / captain / retained players)
create or replace function public.assign_player(p_player uuid, p_team uuid, p_price integer)
returns void language plpgsql security definer set search_path = public as $$
declare
  p public.players%rowtype;
  tm public.teams%rowtype;
begin
  select * into p from public.players where id = p_player for update;
  if not found or not public.is_organiser(p.tournament_id) then raise exception 'Only the organiser can do this'; end if;
  if p.status = 'sold' then raise exception 'Release this player first'; end if;
  if exists (select 1 from public.auction_state where player_id = p_player and phase = 'bidding') then
    raise exception 'This player is being auctioned right now';
  end if;
  select * into tm from public.teams where id = p_team and tournament_id = p.tournament_id for update;
  if not found then raise exception 'Team not found'; end if;
  if p_price < 0 or p_price > tm.purse - tm.spent then raise exception 'Team does not have enough purse'; end if;

  update public.players set status = 'sold', team_id = p_team, sold_price = p_price where id = p_player;
  update public.teams set spent = spent + p_price where id = p_team;
end $$;

-- Wipe all auction results of a tournament (players go back to the pool)
create or replace function public.reset_auction(p_tournament uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_organiser(p_tournament) then raise exception 'Only the organiser can do this'; end if;
  update public.players set status = 'available', team_id = null, sold_price = null
   where tournament_id = p_tournament and status in ('sold', 'unsold');
  update public.teams set spent = 0 where tournament_id = p_tournament;
  delete from public.bids where tournament_id = p_tournament;
  update public.auction_state
     set player_id = null, current_bid = null, leading_team_id = null, phase = 'idle', ends_at = null, updated_at = now()
   where tournament_id = p_tournament;
  update public.tournaments set status = 'setup' where id = p_tournament;
end $$;

revoke execute on function public.apply_bid(uuid, uuid, integer) from public, anon, authenticated;
revoke execute on function public.handle_new_user() from public, anon, authenticated;
revoke execute on function public.handle_new_tournament() from public, anon, authenticated;
revoke execute on function public.handle_user_role_change() from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- Row level security
-- ---------------------------------------------------------------------

alter table public.profiles enable row level security;
alter table public.tournaments enable row level security;
alter table public.teams enable row level security;
alter table public.players enable row level security;
alter table public.player_contacts enable row level security;
alter table public.auction_state enable row level security;
alter table public.bids enable row level security;

drop policy if exists "own profile" on public.profiles;
create policy "own profile" on public.profiles for select using (id = auth.uid());

-- Tournaments, teams, approved players, auction state and bids are public (big screen / squads page)
drop policy if exists "tournaments readable" on public.tournaments;
create policy "tournaments readable" on public.tournaments for select using (true);
drop policy if exists "organisers create tournaments" on public.tournaments;
create policy "organisers create tournaments" on public.tournaments for insert to authenticated
  with check (organiser_id = auth.uid()
              and coalesce(auth.jwt()->'app_metadata'->>'role', '') <> 'owner'
              and exists (select 1 from public.profiles where id = auth.uid() and role = 'organiser'));
drop policy if exists "organiser updates tournament" on public.tournaments;
create policy "organiser updates tournament" on public.tournaments for update to authenticated
  using (organiser_id = auth.uid()) with check (organiser_id = auth.uid());
drop policy if exists "organiser deletes tournament" on public.tournaments;
create policy "organiser deletes tournament" on public.tournaments for delete to authenticated
  using (organiser_id = auth.uid());

drop policy if exists "teams readable" on public.teams;
create policy "teams readable" on public.teams for select using (true);
drop policy if exists "organiser manages teams" on public.teams;
create policy "organiser manages teams" on public.teams for all to authenticated
  using (public.is_organiser(tournament_id)) with check (public.is_organiser(tournament_id));

drop policy if exists "players readable" on public.players;
create policy "players readable" on public.players for select
  using (status <> 'pending' or public.is_organiser(tournament_id));
drop policy if exists "organiser manages players" on public.players;
create policy "organiser manages players" on public.players for all to authenticated
  using (public.is_organiser(tournament_id)) with check (public.is_organiser(tournament_id));

drop policy if exists "organiser manages contacts" on public.player_contacts;
create policy "organiser manages contacts" on public.player_contacts for all to authenticated
  using (public.is_organiser(tournament_id)) with check (public.is_organiser(tournament_id));

drop policy if exists "auction state readable" on public.auction_state;
create policy "auction state readable" on public.auction_state for select using (true);

drop policy if exists "bids readable" on public.bids;
create policy "bids readable" on public.bids for select using (true);

grant usage on schema public to anon, authenticated;
grant select on public.tournaments, public.teams, public.players, public.auction_state, public.bids to anon, authenticated;
grant select on public.profiles to authenticated;
grant insert, update, delete on public.tournaments, public.teams, public.players to authenticated;
grant select, insert, update, delete on public.player_contacts to authenticated;
grant execute on function public.server_now(), public.bid_step(jsonb, integer) to anon, authenticated;
grant execute on function
  public.place_bid(uuid, integer), public.admin_bid(uuid, uuid, integer), public.start_player(uuid, uuid),
  public.close_player(uuid), public.cancel_player(uuid), public.reset_timer(uuid),
  public.release_player(uuid), public.assign_player(uuid, uuid, integer), public.reset_auction(uuid)
  to authenticated;

-- ---------------------------------------------------------------------
-- Realtime (live updates on every screen)
-- ---------------------------------------------------------------------
do $$
declare
  tbl text;
begin
  foreach tbl in array array['auction_state', 'teams', 'players', 'bids'] loop
    if not exists (select 1 from pg_publication_tables
                   where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = tbl) then
      execute format('alter publication supabase_realtime add table public.%I', tbl);
    end if;
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- Storage bucket for player photos and team logos (public read, 2 MB max)
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('photos', 'photos', true, 2097152, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;

drop policy if exists "photos public read" on storage.objects;
create policy "photos public read" on storage.objects for select using (bucket_id = 'photos');
drop policy if exists "photos upload" on storage.objects;
create policy "photos upload" on storage.objects for insert to authenticated with check (bucket_id = 'photos');
drop policy if exists "photos update" on storage.objects;
create policy "photos update" on storage.objects for update to authenticated using (bucket_id = 'photos');

-- =====================================================================
-- Automatic timer flow (same as migrations/003_auto_timer.sql)
-- =====================================================================
alter table public.tournaments add column if not exists auto_close boolean not null default true;
alter table public.tournaments add column if not exists auto_next boolean not null default true;
alter table public.tournaments add column if not exists result_pause_seconds integer not null default 6
  check (result_pause_seconds between 2 and 60);

-- Internal: give the player on stage to the highest bidder, or mark unsold. Caller holds the row lock.
create or replace function public.finalize_player(p_tournament uuid)
returns text language plpgsql security definer set search_path = public as $$
declare
  st public.auction_state%rowtype;
begin
  select * into st from public.auction_state where tournament_id = p_tournament;
  if st.phase <> 'bidding' then return st.phase; end if;

  if st.leading_team_id is not null then
    update public.players set status = 'sold', team_id = st.leading_team_id, sold_price = st.current_bid
     where id = st.player_id;
    update public.teams set spent = spent + st.current_bid where id = st.leading_team_id;
    update public.auction_state set phase = 'sold', ends_at = null, updated_at = now()
     where tournament_id = p_tournament;
    return 'sold';
  end if;

  update public.players set status = 'unsold' where id = st.player_id;
  update public.auction_state set phase = 'unsold', ends_at = null, updated_at = now()
   where tournament_id = p_tournament;
  return 'unsold';
end $$;
revoke execute on function public.finalize_player(uuid) from public, anon, authenticated;

create or replace function public.close_player(p_tournament uuid)
returns text language plpgsql security definer set search_path = public as $$
declare
  st public.auction_state%rowtype;
begin
  if not public.is_organiser(p_tournament) then raise exception 'Only the organiser can do this'; end if;
  select * into st from public.auction_state where tournament_id = p_tournament for update;
  if st.phase <> 'bidding' then raise exception 'No player is being auctioned'; end if;
  return public.finalize_player(p_tournament);
end $$;

-- Safe for anyone to call: it only does what the tournament's own rules say is due.
create or replace function public.auction_tick(p_tournament uuid)
returns text language plpgsql security definer set search_path = public as $$
declare
  st public.auction_state%rowtype;
  t public.tournaments%rowtype;
  v_next uuid;
begin
  select * into st from public.auction_state where tournament_id = p_tournament for update skip locked;
  if not found then return 'busy'; end if;
  select * into t from public.tournaments where id = p_tournament;

  -- timer ran out
  if st.phase = 'bidding' and t.auto_close and st.ends_at is not null and now() >= st.ends_at then
    return public.finalize_player(p_tournament);
  end if;

  -- result has been on screen long enough: bring the next random player
  if st.phase in ('sold', 'unsold') and t.auto_next
     and now() >= st.updated_at + make_interval(secs => t.result_pause_seconds) then
    select id into v_next from public.players
     where tournament_id = p_tournament and status = 'available'
     order by random() limit 1;
    if v_next is null then
      update public.auction_state
         set player_id = null, current_bid = null, leading_team_id = null, phase = 'idle', ends_at = null, updated_at = now()
       where tournament_id = p_tournament;
      return 'idle';
    end if;
    update public.auction_state
       set player_id = v_next, current_bid = null, leading_team_id = null, phase = 'bidding',
           ends_at = case when t.bid_timer_seconds > 0 then now() + make_interval(secs => t.bid_timer_seconds) end,
           updated_at = now()
     where tournament_id = p_tournament;
    return 'bidding';
  end if;

  return st.phase;
end $$;
grant execute on function public.auction_tick(uuid) to anon, authenticated;

-- ---------------------------------------------------------------------
-- Site admin and pausing (same as migrations/004_admin.sql)
-- ---------------------------------------------------------------------


alter table public.profiles add column if not exists is_admin boolean not null default false;
alter table public.profiles add column if not exists suspended boolean not null default false;
alter table public.profiles add column if not exists suspended_reason text;
alter table public.profiles add column if not exists access_until date;
alter table public.profiles add column if not exists admin_note text;

alter table public.tournaments add column if not exists suspended boolean not null default false;
alter table public.tournaments add column if not exists suspended_reason text;

-- ---------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select is_admin from public.profiles where id = auth.uid()), false);
$$;

-- Not paused by the admin and access date (if any) not passed. Admins are always active.
create or replace function public.account_active(p_user uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select is_admin or (not suspended and (access_until is null or access_until >= current_date))
                     from public.profiles where id = p_user), false);
$$;

create or replace function public.tournament_active(p_tournament uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.tournaments t
                  where t.id = p_tournament and not t.suspended and public.account_active(t.organiser_id));
$$;

-- Admins manage every tournament; organisers only their own, and only while it is not paused
create or replace function public.is_organiser(p_tournament uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_admin() or exists (
    select 1 from public.tournaments t
     where t.id = p_tournament and t.organiser_id = auth.uid()
       and not t.suspended and public.account_active(t.organiser_id));
$$;

-- Only admins (or the service key) may change pause fields or move a tournament to another organiser
create or replace function public.guard_tournament_admin_fields() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_privileged boolean := public.is_admin() or coalesce(auth.jwt()->>'role', '') = 'service_role' or auth.uid() is null;
begin
  if v_privileged then return new; end if;
  if tg_op = 'INSERT' then
    new.suspended := false;
    new.suspended_reason := null;
  elsif new.suspended is distinct from old.suspended
     or new.suspended_reason is distinct from old.suspended_reason
     or new.organiser_id is distinct from old.organiser_id then
    raise exception 'Only the site admin can change this';
  end if;
  return new;
end $$;

drop trigger if exists guard_tournament_admin_fields on public.tournaments;
create trigger guard_tournament_admin_fields before insert or update on public.tournaments
  for each row execute function public.guard_tournament_admin_fields();

-- ---------------------------------------------------------------------
-- Policies: route tournament edits through is_organiser (admin + pause aware)
-- ---------------------------------------------------------------------

drop policy if exists "organisers create tournaments" on public.tournaments;
create policy "organisers create tournaments" on public.tournaments for insert to authenticated
  with check (organiser_id = auth.uid()
              and coalesce(auth.jwt()->'app_metadata'->>'role', '') <> 'owner'
              and exists (select 1 from public.profiles where id = auth.uid() and role = 'organiser')
              and public.account_active(auth.uid()));
drop policy if exists "organiser updates tournament" on public.tournaments;
create policy "organiser updates tournament" on public.tournaments for update to authenticated
  using (public.is_organiser(id)) with check (public.is_admin() or organiser_id = auth.uid());
drop policy if exists "organiser deletes tournament" on public.tournaments;
create policy "organiser deletes tournament" on public.tournaments for delete to authenticated
  using (public.is_organiser(id));

-- ---------------------------------------------------------------------
-- Bidding and the automatic timer stop while a tournament is paused
-- ---------------------------------------------------------------------

create or replace function public.apply_bid(p_tournament uuid, p_team uuid, p_amount integer)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  st public.auction_state%rowtype;
  t public.tournaments%rowtype;
  tm public.teams%rowtype;
  p public.players%rowtype;
  v_min integer;
  v_squad integer;
  v_max integer;
begin
  if not public.tournament_active(p_tournament) then
    raise exception 'This auction is paused by the site admin';
  end if;

  select * into st from public.auction_state where tournament_id = p_tournament for update;
  if not found or st.phase <> 'bidding' or st.player_id is null then
    raise exception 'Bidding is not open right now';
  end if;
  if st.ends_at is not null and now() > st.ends_at then
    raise exception 'Time is up for this player';
  end if;

  select * into tm from public.teams where id = p_team and tournament_id = p_tournament;
  if not found then raise exception 'Team not found'; end if;
  if st.leading_team_id = tm.id then raise exception 'You already have the highest bid'; end if;

  select * into t from public.tournaments where id = p_tournament;
  select * into p from public.players where id = st.player_id;

  v_min := case when st.current_bid is null then p.base_price
                else st.current_bid + public.bid_step(t.increment_slabs, st.current_bid) end;
  if p_amount < v_min then raise exception 'Minimum bid is Rs %', v_min; end if;

  select count(*) into v_squad from public.players where team_id = tm.id and status = 'sold';
  if v_squad >= t.max_squad then raise exception 'Squad is full (% players)', t.max_squad; end if;

  -- keep enough money to fill the remaining minimum squad at base price
  v_max := (tm.purse - tm.spent) - greatest(t.min_squad - v_squad - 1, 0) * t.base_price;
  if p_amount > v_max then
    raise exception 'Not enough purse. Max bid allowed is Rs %', greatest(v_max, 0);
  end if;

  update public.auction_state
     set current_bid = p_amount,
         leading_team_id = tm.id,
         ends_at = case when t.bid_timer_seconds > 0 then now() + make_interval(secs => t.bid_timer_seconds) end,
         updated_at = now()
   where tournament_id = p_tournament;

  insert into public.bids (tournament_id, player_id, team_id, amount)
  values (p_tournament, st.player_id, tm.id, p_amount);

  return jsonb_build_object('amount', p_amount, 'team_id', tm.id);
end $$;
revoke execute on function public.apply_bid(uuid, uuid, integer) from public, anon, authenticated;

-- Team owner bids for their own team (a paused owner login cannot bid)
create or replace function public.place_bid(p_tournament uuid, p_amount integer)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_team uuid;
begin
  if not public.account_active(auth.uid()) then raise exception 'Your login is paused. Please contact the organiser'; end if;
  select id into v_team from public.teams
   where tournament_id = p_tournament and owner_user_id = auth.uid();
  if v_team is null then raise exception 'You are not a team owner in this tournament'; end if;
  return public.apply_bid(p_tournament, v_team, p_amount);
end $$;

create or replace function public.auction_tick(p_tournament uuid)
returns text language plpgsql security definer set search_path = public as $$
declare
  st public.auction_state%rowtype;
  t public.tournaments%rowtype;
  v_next uuid;
begin
  if not public.tournament_active(p_tournament) then return 'paused'; end if;
  select * into st from public.auction_state where tournament_id = p_tournament for update skip locked;
  if not found then return 'busy'; end if;
  select * into t from public.tournaments where id = p_tournament;

  -- timer ran out
  if st.phase = 'bidding' and t.auto_close and st.ends_at is not null and now() >= st.ends_at then
    return public.finalize_player(p_tournament);
  end if;

  -- result has been on screen long enough: bring the next random player
  if st.phase in ('sold', 'unsold') and t.auto_next
     and now() >= st.updated_at + make_interval(secs => t.result_pause_seconds) then
    select id into v_next from public.players
     where tournament_id = p_tournament and status = 'available'
     order by random() limit 1;
    if v_next is null then
      update public.auction_state
         set player_id = null, current_bid = null, leading_team_id = null, phase = 'idle', ends_at = null, updated_at = now()
       where tournament_id = p_tournament;
      return 'idle';
    end if;
    update public.auction_state
       set player_id = v_next, current_bid = null, leading_team_id = null, phase = 'bidding',
           ends_at = case when t.bid_timer_seconds > 0 then now() + make_interval(secs => t.bid_timer_seconds) end,
           updated_at = now()
     where tournament_id = p_tournament;
    return 'bidding';
  end if;

  return st.phase;
end $$;
grant execute on function public.auction_tick(uuid) to anon, authenticated;

-- ---------------------------------------------------------------------
-- Admin functions
-- ---------------------------------------------------------------------

-- Everything the admin dashboard shows, in one call
create or replace function public.admin_overview() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  return jsonb_build_object(
    'users', (
      select coalesce(jsonb_agg(u order by u.created_at desc), '[]'::jsonb) from (
        select p.id, au.email, p.full_name, p.role, p.is_admin, p.suspended, p.suspended_reason,
               p.access_until, p.admin_note, p.created_at, au.last_sign_in_at,
               public.account_active(p.id) as active,
               (select count(*) from public.tournaments t where t.organiser_id = p.id) as tournament_count,
               (select coalesce(jsonb_agg(jsonb_build_object('team', tm.name, 'tournament_id', tm.tournament_id)), '[]'::jsonb)
                  from public.teams tm where tm.owner_user_id = p.id) as teams
          from public.profiles p join auth.users au on au.id = p.id
      ) u),
    'tournaments', (
      select coalesce(jsonb_agg(x order by x.created_at desc), '[]'::jsonb) from (
        select t.id, t.name, t.venue, t.starts_on, t.status, t.suspended, t.suspended_reason, t.created_at,
               t.organiser_id, t.team_budget, s.phase, s.updated_at as last_activity,
               public.tournament_active(t.id) as active,
               (select count(*) from public.teams where tournament_id = t.id) as team_count,
               (select count(*) from public.players where tournament_id = t.id and status <> 'pending') as player_count,
               (select count(*) from public.players where tournament_id = t.id and status = 'pending') as pending_count,
               (select count(*) from public.players where tournament_id = t.id and status = 'sold') as sold_count
          from public.tournaments t left join public.auction_state s on s.tournament_id = t.id
      ) x)
  );
end $$;

-- p_changes keys (all optional): is_admin, suspended, suspended_reason, access_until, admin_note
create or replace function public.admin_update_user(p_user uuid, p_changes jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  if p_user = auth.uid() and (coalesce((p_changes->>'is_admin')::boolean, true) = false
                              or coalesce((p_changes->>'suspended')::boolean, false)) then
    raise exception 'You cannot pause or remove your own admin access';
  end if;
  update public.profiles set
    is_admin = case when role = 'organiser' then coalesce((p_changes->>'is_admin')::boolean, is_admin) else false end,
    suspended = coalesce((p_changes->>'suspended')::boolean, suspended),
    suspended_reason = case when p_changes ? 'suspended_reason' then nullif(trim(p_changes->>'suspended_reason'), '') else suspended_reason end,
    access_until = case when p_changes ? 'access_until' then nullif(p_changes->>'access_until', '')::date else access_until end,
    admin_note = case when p_changes ? 'admin_note' then nullif(trim(p_changes->>'admin_note'), '') else admin_note end
  where id = p_user;
  if not found then raise exception 'User not found'; end if;
end $$;

-- Lets the website show "paused" to the organiser / team owners
create or replace function public.my_access() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('is_admin', p.is_admin, 'active', public.account_active(p.id),
                            'suspended', p.suspended, 'suspended_reason', p.suspended_reason, 'access_until', p.access_until)
    from public.profiles p where p.id = auth.uid();
$$;

revoke execute on function public.admin_overview(), public.admin_update_user(uuid, jsonb) from public, anon;
grant execute on function public.admin_overview(), public.admin_update_user(uuid, jsonb), public.my_access() to authenticated;
grant execute on function public.tournament_active(uuid), public.is_admin() to anon, authenticated;

-- ---------------------------------------------------------------------
-- First admin
-- ---------------------------------------------------------------------

update public.profiles set is_admin = true
 where id in (select id from auth.users where lower(email) = 'tanmoybhowmik98@gmail.com');

-- ---------------------------------------------------------------------
-- Up next player (same as migrations/005_next_player.sql)
-- ---------------------------------------------------------------------


alter table public.auction_state add column if not exists next_player_id uuid references public.players on delete set null;

-- Internal: a random player still waiting in the pool, never the one on stage
create or replace function public.pick_next_player(p_tournament uuid, p_exclude uuid)
returns uuid language sql volatile security definer set search_path = public as $$
  select id from public.players
   where tournament_id = p_tournament and status = 'available' and id is distinct from p_exclude
   order by random() limit 1;
$$;
revoke execute on function public.pick_next_player(uuid, uuid) from public, anon, authenticated;

-- Internal: keep the chosen next player if they can still be auctioned, otherwise pick a new one
create or replace function public.keep_or_pick_next(p_tournament uuid, p_next uuid, p_exclude uuid)
returns uuid language sql volatile security definer set search_path = public as $$
  select coalesce(
    (select id from public.players
      where id = p_next and tournament_id = p_tournament and status in ('available', 'unsold') and id is distinct from p_exclude),
    public.pick_next_player(p_tournament, p_exclude));
$$;
revoke execute on function public.keep_or_pick_next(uuid, uuid, uuid) from public, anon, authenticated;

create or replace function public.start_player(p_tournament uuid, p_player uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  st public.auction_state%rowtype;
  t public.tournaments%rowtype;
  p public.players%rowtype;
begin
  if not public.is_organiser(p_tournament) then raise exception 'Only the organiser can do this'; end if;
  select * into st from public.auction_state where tournament_id = p_tournament for update;
  if st.phase = 'bidding' then raise exception 'Finish the current player first'; end if;

  select * into p from public.players where id = p_player and tournament_id = p_tournament;
  if not found or p.status not in ('available', 'unsold') then
    raise exception 'This player is not available for auction';
  end if;

  select * into t from public.tournaments where id = p_tournament;
  update public.auction_state
     set player_id = p_player,
         current_bid = null,
         leading_team_id = null,
         phase = 'bidding',
         ends_at = case when t.bid_timer_seconds > 0 then now() + make_interval(secs => t.bid_timer_seconds) end,
         next_player_id = public.keep_or_pick_next(p_tournament, st.next_player_id, p_player),
         updated_at = now()
   where tournament_id = p_tournament;
  update public.tournaments set status = 'live' where id = p_tournament and status = 'setup';
end $$;

-- Organiser chooses who comes up next (null = pick a random one again)
create or replace function public.set_next_player(p_tournament uuid, p_player uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  st public.auction_state%rowtype;
begin
  if not public.is_organiser(p_tournament) then raise exception 'Only the organiser can do this'; end if;
  select * into st from public.auction_state where tournament_id = p_tournament for update;
  if p_player is not null and not exists (
    select 1 from public.players where id = p_player and tournament_id = p_tournament
       and status in ('available', 'unsold') and id is distinct from st.player_id) then
    raise exception 'This player is not available for auction';
  end if;
  update public.auction_state
     set next_player_id = coalesce(p_player, public.pick_next_player(p_tournament, st.player_id))
         -- updated_at stays: it times the pause after SOLD / UNSOLD
   where tournament_id = p_tournament;
end $$;

create or replace function public.auction_tick(p_tournament uuid)
returns text language plpgsql security definer set search_path = public as $$
declare
  st public.auction_state%rowtype;
  t public.tournaments%rowtype;
  v_next uuid;
begin
  if not public.tournament_active(p_tournament) then return 'paused'; end if;
  select * into st from public.auction_state where tournament_id = p_tournament for update skip locked;
  if not found then return 'busy'; end if;
  select * into t from public.tournaments where id = p_tournament;

  -- timer ran out
  if st.phase = 'bidding' and t.auto_close and st.ends_at is not null and now() >= st.ends_at then
    return public.finalize_player(p_tournament);
  end if;

  -- result has been on screen long enough: bring the "up next" player
  if st.phase in ('sold', 'unsold') and t.auto_next
     and now() >= st.updated_at + make_interval(secs => t.result_pause_seconds) then
    v_next := public.keep_or_pick_next(p_tournament, st.next_player_id, st.player_id);
    if v_next is null then
      update public.auction_state
         set player_id = null, current_bid = null, leading_team_id = null, phase = 'idle', ends_at = null,
             next_player_id = null, updated_at = now()
       where tournament_id = p_tournament;
      return 'idle';
    end if;
    update public.auction_state
       set player_id = v_next, current_bid = null, leading_team_id = null, phase = 'bidding',
           ends_at = case when t.bid_timer_seconds > 0 then now() + make_interval(secs => t.bid_timer_seconds) end,
           next_player_id = public.pick_next_player(p_tournament, v_next),
           updated_at = now()
     where tournament_id = p_tournament;
    return 'bidding';
  end if;

  return st.phase;
end $$;

create or replace function public.reset_auction(p_tournament uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_organiser(p_tournament) then raise exception 'Only the organiser can do this'; end if;
  update public.players set status = 'available', team_id = null, sold_price = null
   where tournament_id = p_tournament and status in ('sold', 'unsold');
  update public.teams set spent = 0 where tournament_id = p_tournament;
  delete from public.bids where tournament_id = p_tournament;
  update public.auction_state
     set player_id = null, current_bid = null, leading_team_id = null, phase = 'idle', ends_at = null,
         next_player_id = null, updated_at = now()
   where tournament_id = p_tournament;
  update public.tournaments set status = 'setup' where id = p_tournament;
end $$;

grant execute on function public.auction_tick(uuid) to anon, authenticated;
grant execute on function public.start_player(uuid, uuid), public.set_next_player(uuid, uuid), public.reset_auction(uuid) to authenticated;

-- Tournaments already running get an "up next" straight away
update public.auction_state s
   set next_player_id = public.pick_next_player(s.tournament_id, s.player_id)
 where s.next_player_id is null and s.phase <> 'idle';

-- ---------------------------------------------------------------------
-- Fixtures (same as migrations/006_fixtures.sql)
-- ---------------------------------------------------------------------


-- Format, points rules, overs and schedule the organiser chose
alter table public.tournaments add column if not exists fixture_settings jsonb;

create table if not exists public.matches (
  id uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references public.tournaments on delete cascade,
  match_no integer not null,
  stage text not null check (stage in ('league', 'group', 'knockout')),
  group_name text,
  round integer not null default 1,
  round_name text not null,
  team_a_id uuid references public.teams on delete set null,
  team_b_id uuid references public.teams on delete set null,
  -- where a knockout slot's team comes from: {"type":"winner","match":12}, {"type":"standing","group":"A","position":1} ...
  a_source jsonb,
  b_source jsonb,
  scheduled_at timestamptz,
  venue text,
  status text not null default 'scheduled' check (status in ('scheduled', 'completed')),
  outcome text check (outcome in ('win', 'tie', 'no_result', 'walkover')),
  winner_team_id uuid references public.teams on delete set null,
  batting_first text check (batting_first in ('a', 'b')),
  a_runs integer check (a_runs >= 0),
  a_wickets integer check (a_wickets between 0 and 20),
  a_balls integer check (a_balls >= 0),
  b_runs integer check (b_runs >= 0),
  b_wickets integer check (b_wickets between 0 and 20),
  b_balls integer check (b_balls >= 0),
  result_text text,
  created_at timestamptz not null default now(),
  unique (tournament_id, match_no)
);

create index if not exists matches_tournament_idx on public.matches (tournament_id, match_no);

alter table public.matches enable row level security;

drop policy if exists "matches readable" on public.matches;
create policy "matches readable" on public.matches for select using (true);
drop policy if exists "organiser manages matches" on public.matches;
create policy "organiser manages matches" on public.matches for all to authenticated
  using (public.is_organiser(tournament_id)) with check (public.is_organiser(tournament_id));

grant select on public.matches to anon, authenticated;
grant insert, update, delete on public.matches to authenticated;

do $$
begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'matches') then
    alter publication supabase_realtime add table public.matches;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- Ball-by-ball scoring (same as migrations/007_scoring.sql)
-- ---------------------------------------------------------------------


-- matches can now be in progress
alter table public.matches drop constraint if exists matches_status_check;
alter table public.matches add constraint matches_status_check check (status in ('scheduled', 'live', 'completed'));
-- small summary for lists (fixtures, big screen ticker): {innings, team, runs, wickets, balls, target, overs}
alter table public.matches add column if not exists live_score jsonb;

-- Guests a scorer asks for on match day. Usable in a playing XI only after the organiser approves.
create table if not exists public.guest_players (
  id uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references public.tournaments on delete cascade,
  team_id uuid not null references public.teams on delete cascade,
  match_id uuid references public.matches on delete set null,
  name text not null check (length(trim(name)) between 1 and 80),
  role text,
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  created_at timestamptz not null default now()
);

-- Playing XI per match. Names are copied so scorecards never need the auction tables.
create table if not exists public.match_players (
  id uuid primary key default gen_random_uuid(),
  match_id uuid not null references public.matches on delete cascade,
  tournament_id uuid not null references public.tournaments on delete cascade,
  team_id uuid not null references public.teams on delete cascade,
  player_id uuid references public.players on delete set null,
  guest_id uuid references public.guest_players on delete set null,
  name text not null,
  role text,
  sort integer not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists match_players_match_idx on public.match_players (match_id);

-- Every scoring action in order. The scorecard is rebuilt from this list.
create table if not exists public.match_events (
  id uuid primary key default gen_random_uuid(),
  match_id uuid not null references public.matches on delete cascade,
  tournament_id uuid not null references public.tournaments on delete cascade,
  seq integer not null,
  type text not null,
  data jsonb not null default '{}',
  created_at timestamptz not null default now(),
  unique (match_id, seq)
);

-- Written when a match is finished; tournament stats add these up
create table if not exists public.player_match_stats (
  match_id uuid not null references public.matches on delete cascade,
  match_player_id uuid not null,
  tournament_id uuid not null references public.tournaments on delete cascade,
  team_id uuid not null references public.teams on delete cascade,
  player_id uuid references public.players on delete set null,
  guest_id uuid references public.guest_players on delete set null,
  name text not null,
  did_bat boolean not null default false,
  bat_runs integer not null default 0,
  bat_balls integer not null default 0,
  fours integer not null default 0,
  sixes integer not null default 0,
  out boolean not null default false,
  how_out text,
  bowl_balls integer not null default 0,
  bowl_runs integer not null default 0,
  wickets integer not null default 0,
  maidens integer not null default 0,
  wides integer not null default 0,
  noballs integer not null default 0,
  catches integer not null default 0,
  stumpings integer not null default 0,
  run_outs integer not null default 0,
  primary key (match_id, match_player_id)
);
create index if not exists player_match_stats_tournament_idx on public.player_match_stats (tournament_id);

-- Private: the PIN and which phone is scoring. Only reachable through the functions below.
create table if not exists public.match_scorers (
  match_id uuid primary key references public.matches on delete cascade,
  tournament_id uuid not null references public.tournaments on delete cascade,
  pin text not null,
  device_id text,
  device_name text,
  device_at timestamptz,
  failed integer not null default 0,
  locked_until timestamptz
);

alter table public.guest_players enable row level security;
alter table public.match_players enable row level security;
alter table public.match_events enable row level security;
alter table public.player_match_stats enable row level security;
alter table public.match_scorers enable row level security;

do $$
declare
  tbl text;
begin
  foreach tbl in array array['guest_players', 'match_players', 'match_events', 'player_match_stats'] loop
    execute format('drop policy if exists "%s readable" on public.%I', tbl, tbl);
    execute format('create policy "%s readable" on public.%I for select using (true)', tbl, tbl);
    execute format('drop policy if exists "organiser manages %s" on public.%I', tbl, tbl);
    execute format('create policy "organiser manages %s" on public.%I for all to authenticated using (public.is_organiser(tournament_id)) with check (public.is_organiser(tournament_id))', tbl, tbl);
    execute format('grant select on public.%I to anon, authenticated', tbl);
    execute format('grant insert, update, delete on public.%I to authenticated', tbl);
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = tbl) then
      execute format('alter publication supabase_realtime add table public.%I', tbl);
    end if;
  end loop;
end $$;

-- Removing a result (organiser) also removes the stats it produced
create or replace function public.clear_stats_on_reopen() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if old.status = 'completed' and new.status <> 'completed' then
    delete from public.player_match_stats where match_id = new.id;
  end if;
  return new;
end $$;
drop trigger if exists clear_stats_on_reopen on public.matches;
create trigger clear_stats_on_reopen after update of status on public.matches
  for each row execute function public.clear_stats_on_reopen();

-- ---------------------------------------------------------------------
-- Scorer access
-- ---------------------------------------------------------------------

-- Organiser: get (or make a new) 4-digit PIN for a match
create or replace function public.scorer_pin(p_match uuid, p_new boolean default false) returns text
language plpgsql security definer set search_path = public as $$
declare
  m public.matches%rowtype;
  v_pin text;
begin
  select * into m from public.matches where id = p_match;
  if not found or not public.is_organiser(m.tournament_id) then raise exception 'Only the organiser can do this'; end if;
  v_pin := lpad(floor(random() * 10000)::int::text, 4, '0');
  insert into public.match_scorers (match_id, tournament_id, pin) values (p_match, m.tournament_id, v_pin)
  on conflict (match_id) do update
    set pin = case when p_new then excluded.pin else public.match_scorers.pin end,
        device_id = case when p_new then null else public.match_scorers.device_id end,
        failed = 0, locked_until = null;
  select pin into v_pin from public.match_scorers where match_id = p_match;
  return v_pin;
end $$;

-- Internal: may this caller score this match right now?
create or replace function public.scorer_ok(p_match uuid, p_pin text, p_device text) returns boolean
language plpgsql security definer set search_path = public as $$
declare
  m public.matches%rowtype;
  sc public.match_scorers%rowtype;
begin
  select * into m from public.matches where id = p_match;
  if not found then return false; end if;
  if not public.tournament_active(m.tournament_id) then raise exception 'This tournament is paused by the site admin'; end if;
  select * into sc from public.match_scorers where match_id = p_match;
  -- the organiser needs no PIN, but is still bound by "one phone at a time"
  if public.is_organiser(m.tournament_id) and coalesce(p_pin, '') = '' then
    if found and sc.device_id is distinct from p_device then raise exception 'Another phone took over scoring for this match'; end if;
    return true;
  end if;
  if not found or sc.pin <> coalesce(p_pin, '') then return false; end if;
  if sc.device_id is distinct from p_device then raise exception 'Another phone took over scoring for this match'; end if;
  update public.match_scorers set device_at = now() where match_id = p_match;
  return true;
end $$;
revoke execute on function public.scorer_ok(uuid, text, text) from public, anon, authenticated;

-- Scorer opens the link and enters the PIN. Only one phone scores at a time; p_force takes over.
create or replace function public.scorer_claim(p_match uuid, p_pin text, p_device text, p_name text, p_force boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  m public.matches%rowtype;
  sc public.match_scorers%rowtype;
  v_organiser boolean;
begin
  select * into m from public.matches where id = p_match;
  if not found then raise exception 'Match not found'; end if;
  v_organiser := public.is_organiser(m.tournament_id);
  if v_organiser and (p_pin is null or p_pin = '') then
    perform public.scorer_pin(p_match);
  end if;
  select * into sc from public.match_scorers where match_id = p_match for update;
  if not found then raise exception 'Scoring is not set up for this match yet. Ask the organiser for the scorer link'; end if;
  if not v_organiser or (p_pin is not null and p_pin <> '') then
    if sc.locked_until is not null and sc.locked_until > now() then
      raise exception 'Too many wrong PINs. Try again in a few minutes';
    end if;
    if sc.pin <> coalesce(p_pin, '') then
      update public.match_scorers
         set failed = failed + 1,
             locked_until = case when failed + 1 >= 8 then now() + interval '10 minutes' end
       where match_id = p_match;
      return jsonb_build_object('status', 'wrong_pin');
    end if;
  end if;
  if sc.device_id is not null and sc.device_id <> p_device and not p_force then
    return jsonb_build_object('status', 'taken', 'device_name', sc.device_name, 'since', sc.device_at);
  end if;
  update public.match_scorers
     set device_id = p_device, device_name = left(coalesce(nullif(trim(p_name), ''), 'Scorer'), 40), device_at = now(), failed = 0, locked_until = null
   where match_id = p_match;
  return jsonb_build_object('status', 'ok', 'pin', case when v_organiser then sc.pin end);
end $$;

-- Add one scoring event. p_seq must be the next number, so two taps can't both land.
create or replace function public.scorer_event(p_match uuid, p_pin text, p_device text, p_seq integer, p_type text, p_data jsonb, p_live jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare
  m public.matches%rowtype;
  v_last integer;
begin
  if not public.scorer_ok(p_match, p_pin, p_device) then raise exception 'Wrong PIN'; end if;
  select * into m from public.matches where id = p_match for update;
  if m.status = 'completed' then raise exception 'This match is finished'; end if;
  if p_type not in ('toss', 'innings_start', 'ball', 'new_batter', 'new_bowler', 'swap', 'retire', 'end_innings') then
    raise exception 'Unknown scoring action';
  end if;
  select coalesce(max(seq), 0) into v_last from public.match_events where match_id = p_match;
  if p_seq <> v_last + 1 then raise exception 'Out of sync, reloading the latest score'; end if;
  insert into public.match_events (match_id, tournament_id, seq, type, data) values (p_match, m.tournament_id, p_seq, p_type, p_data);
  update public.matches set status = 'live', live_score = p_live where id = p_match;
end $$;

-- Remove the last event
create or replace function public.scorer_undo(p_match uuid, p_pin text, p_device text, p_seq integer, p_live jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare
  m public.matches%rowtype;
  v_last integer;
begin
  if not public.scorer_ok(p_match, p_pin, p_device) then raise exception 'Wrong PIN'; end if;
  select * into m from public.matches where id = p_match for update;
  if m.status = 'completed' then raise exception 'This match is finished'; end if;
  select coalesce(max(seq), 0) into v_last from public.match_events where match_id = p_match;
  if p_seq <> v_last then raise exception 'Out of sync, reloading the latest score'; end if;
  delete from public.match_events where match_id = p_match and seq = p_seq;
  update public.matches set live_score = p_live, status = case when v_last = 1 then 'scheduled' else 'live' end where id = p_match;
end $$;

-- Save one team's playing XI: [{player_id, guest_id, name, role}]. Before the match starts the list
-- is replaced; once it has started, new names can only be added (late arrivals, substitutes).
create or replace function public.scorer_lineup(p_match uuid, p_pin text, p_device text, p_team uuid, p_players jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare
  m public.matches%rowtype;
  v_started boolean;
  p jsonb;
  i integer := 0;
begin
  if not public.scorer_ok(p_match, p_pin, p_device) then raise exception 'Wrong PIN'; end if;
  select * into m from public.matches where id = p_match;
  if p_team is distinct from m.team_a_id and p_team is distinct from m.team_b_id then raise exception 'That team is not in this match'; end if;
  select exists (select 1 from public.match_events where match_id = p_match and type = 'innings_start') into v_started;
  if not v_started then
    delete from public.match_players where match_id = p_match and team_id = p_team;
  end if;
  for p in select * from jsonb_array_elements(p_players) loop
    i := i + 1;
    -- players must belong to this team (squad) or be an approved guest of this team
    if (p->>'player_id') is not null and not exists (
      select 1 from public.players where id = (p->>'player_id')::uuid and team_id = p_team) then
      raise exception 'A player is not in this team''s squad';
    end if;
    if (p->>'guest_id') is not null and not exists (
      select 1 from public.guest_players where id = (p->>'guest_id')::uuid and team_id = p_team and status = 'approved') then
      raise exception 'Guest players need the organiser''s approval first';
    end if;
    if (p->>'player_id') is null and (p->>'guest_id') is null then raise exception 'Unknown player'; end if;
    if v_started and exists (
      select 1 from public.match_players where match_id = p_match and team_id = p_team
         and (player_id = (p->>'player_id')::uuid or guest_id = (p->>'guest_id')::uuid)) then
      continue;
    end if;
    insert into public.match_players (match_id, tournament_id, team_id, player_id, guest_id, name, role, sort)
    values (p_match, m.tournament_id, p_team, (p->>'player_id')::uuid, (p->>'guest_id')::uuid,
            left(coalesce(p->>'name', 'Player'), 80), p->>'role', i);
  end loop;
end $$;

-- Scorer asks for a guest player; the organiser approves it in the Fixtures tab
create or replace function public.scorer_request_guest(p_match uuid, p_pin text, p_device text, p_team uuid, p_name text, p_role text)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  m public.matches%rowtype;
  v_id uuid;
begin
  if not public.scorer_ok(p_match, p_pin, p_device) then raise exception 'Wrong PIN'; end if;
  select * into m from public.matches where id = p_match;
  if p_team is distinct from m.team_a_id and p_team is distinct from m.team_b_id then raise exception 'That team is not in this match'; end if;
  if (select count(*) from public.guest_players where match_id = p_match and status = 'pending') >= 10 then
    raise exception 'Too many guest requests waiting. Ask the organiser to approve them first';
  end if;
  insert into public.guest_players (tournament_id, team_id, match_id, name, role, status)
  values (m.tournament_id, p_team, p_match, trim(p_name), nullif(trim(coalesce(p_role, '')), ''),
          case when public.is_organiser(m.tournament_id) then 'approved' else 'pending' end)
  returning id into v_id;
  return v_id;
end $$;

-- Finish: save the result, move knockout winners on, store player stats. All in one go.
-- p_changes: [{id, team_a_id, team_b_id}] knockout slots that this result decides
-- p_stats: rows for player_match_stats
create or replace function public.scorer_finish(p_match uuid, p_pin text, p_device text, p_result jsonb, p_changes jsonb, p_stats jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare
  m public.matches%rowtype;
  c jsonb;
begin
  if not public.scorer_ok(p_match, p_pin, p_device) then raise exception 'Wrong PIN'; end if;
  select * into m from public.matches where id = p_match for update;
  if p_result->>'outcome' not in ('win', 'tie', 'no_result', 'walkover') then raise exception 'Invalid result'; end if;
  if (p_result->>'winner_team_id') is not null
     and (p_result->>'winner_team_id')::uuid is distinct from m.team_a_id
     and (p_result->>'winner_team_id')::uuid is distinct from m.team_b_id then
    raise exception 'Winner must be one of the two teams';
  end if;

  update public.matches set
    status = 'completed',
    outcome = p_result->>'outcome',
    winner_team_id = (p_result->>'winner_team_id')::uuid,
    batting_first = p_result->>'batting_first',
    a_runs = (p_result->>'a_runs')::int, a_wickets = (p_result->>'a_wickets')::int, a_balls = (p_result->>'a_balls')::int,
    b_runs = (p_result->>'b_runs')::int, b_wickets = (p_result->>'b_wickets')::int, b_balls = (p_result->>'b_balls')::int,
    result_text = left(p_result->>'result_text', 200),
    live_score = null
  where id = p_match;

  for c in select * from jsonb_array_elements(coalesce(p_changes, '[]'::jsonb)) loop
    update public.matches
       set team_a_id = (c->>'team_a_id')::uuid, team_b_id = (c->>'team_b_id')::uuid
     where id = (c->>'id')::uuid and tournament_id = m.tournament_id and stage = 'knockout' and status <> 'completed';
  end loop;

  delete from public.player_match_stats where match_id = p_match;
  insert into public.player_match_stats
    (match_id, match_player_id, tournament_id, team_id, player_id, guest_id, name, did_bat, bat_runs, bat_balls, fours, sixes, out, how_out,
     bowl_balls, bowl_runs, wickets, maidens, wides, noballs, catches, stumpings, run_outs)
  select p_match, mp.id, m.tournament_id, mp.team_id, mp.player_id, mp.guest_id, mp.name,
         coalesce((s->>'did_bat')::boolean, false), coalesce((s->>'bat_runs')::int, 0), coalesce((s->>'bat_balls')::int, 0),
         coalesce((s->>'fours')::int, 0), coalesce((s->>'sixes')::int, 0), coalesce((s->>'out')::boolean, false), s->>'how_out',
         coalesce((s->>'bowl_balls')::int, 0), coalesce((s->>'bowl_runs')::int, 0), coalesce((s->>'wickets')::int, 0),
         coalesce((s->>'maidens')::int, 0), coalesce((s->>'wides')::int, 0), coalesce((s->>'noballs')::int, 0),
         coalesce((s->>'catches')::int, 0), coalesce((s->>'stumpings')::int, 0), coalesce((s->>'run_outs')::int, 0)
    from jsonb_array_elements(coalesce(p_stats, '[]'::jsonb)) s
    join public.match_players mp on mp.id = (s->>'match_player_id')::uuid and mp.match_id = p_match;
end $$;

revoke execute on function public.scorer_pin(uuid, boolean) from public, anon;
grant execute on function public.scorer_pin(uuid, boolean) to authenticated;
grant execute on function
  public.scorer_claim(uuid, text, text, text, boolean),
  public.scorer_event(uuid, text, text, integer, text, jsonb, jsonb),
  public.scorer_undo(uuid, text, text, integer, jsonb),
  public.scorer_lineup(uuid, text, text, uuid, jsonb),
  public.scorer_request_guest(uuid, text, text, uuid, text, text),
  public.scorer_finish(uuid, text, text, jsonb, jsonb, jsonb)
  to anon, authenticated;

-- ---------------------------------------------------------------------
-- Team owners add their own players (same as migrations/008_team_players.sql)
-- ---------------------------------------------------------------------

-- 'none' -> owner asks -> 'requested' -> organiser approves -> 'approved' (organiser can turn it off again)
alter table public.teams add column if not exists player_access text not null default 'none';
alter table public.teams drop constraint if exists teams_player_access_check;
alter table public.teams add constraint teams_player_access_check check (player_access in ('none', 'requested', 'approved'));

-- Private: the team's join link. Teams are public, so the token can't live there.
-- No policies: only reachable through the functions below and the service key.
create table if not exists public.team_links (
  team_id uuid primary key references public.teams on delete cascade,
  tournament_id uuid not null references public.tournaments on delete cascade,
  token uuid not null default gen_random_uuid() unique
);
alter table public.team_links enable row level security;

-- Turning access off kills the old link, so a later approval hands out a fresh one
create or replace function public.handle_player_access_change() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.player_access = 'none' and old.player_access <> 'none' then
    delete from public.team_links where team_id = new.id;
  end if;
  return new;
end $$;

drop trigger if exists on_player_access_change on public.teams;
create trigger on_player_access_change after update of player_access on public.teams
  for each row execute function public.handle_player_access_change();

-- Owner asks the organiser for permission to add players (only needed once)
create or replace function public.request_player_access(p_team uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.account_active(auth.uid()) then raise exception 'Your login is paused. Please contact the organiser'; end if;
  if not exists (select 1 from public.teams where id = p_team and owner_user_id = auth.uid()) then
    raise exception 'You are not the owner of this team';
  end if;
  update public.teams set player_access = 'requested' where id = p_team and player_access = 'none';
end $$;

-- The team's join link token, for its owner (once approved) or the organiser. p_new makes a new one (old link stops).
create or replace function public.team_link(p_team uuid, p_new boolean default false) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  tm public.teams%rowtype;
  v_token uuid;
begin
  select * into tm from public.teams where id = p_team;
  if not found or not (public.is_organiser(tm.tournament_id)
                       or (tm.owner_user_id = auth.uid() and tm.player_access = 'approved' and public.account_active(auth.uid()))) then
    raise exception 'Ask the organiser to allow adding players first';
  end if;
  insert into public.team_links as l (team_id, tournament_id) values (tm.id, tm.tournament_id)
  on conflict (team_id) do update set token = case when p_new then gen_random_uuid() else l.token end
  returning token into v_token;
  return v_token;
end $$;

-- What the public join page shows (never the token or anything private). Null for an unknown link.
create or replace function public.team_link_info(p_token uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'team', tm.name, 'short_name', tm.short_name, 'color', tm.color, 'logo_url', tm.logo_url,
    'tournament', t.name, 'venue', t.venue,
    'open', tm.player_access = 'approved' and public.tournament_active(t.id),
    'full', (select count(*) from public.players p where p.team_id = tm.id and p.status = 'sold') >= t.max_squad)
    from public.team_links l
    join public.teams tm on tm.id = l.team_id
    join public.tournaments t on t.id = tm.tournament_id
   where l.token = p_token;
$$;

-- Internal (service key only, used by /api/join/[token]): put a new player straight into the team behind a link.
-- Locks the team row so two forms can't both take the last squad place.
create or replace function public.add_team_player(p_token uuid, p_player jsonb, p_phone text, p_source text) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  tm public.teams%rowtype;
  t public.tournaments%rowtype;
  v_id uuid;
  v_digits text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10);
begin
  select x.* into tm from public.team_links l join public.teams x on x.id = l.team_id where l.token = p_token for update of x;
  if not found then raise exception 'Invalid team link'; end if;
  if tm.player_access <> 'approved' then raise exception 'Adding players to this team is closed'; end if;
  if not public.tournament_active(tm.tournament_id) then raise exception 'This tournament is paused'; end if;
  select * into t from public.tournaments where id = tm.tournament_id;

  if (select count(*) from public.players where team_id = tm.id and status = 'sold') >= t.max_squad then
    raise exception 'Squad is full (% players)', t.max_squad;
  end if;
  -- compare the last 10 digits so "+91 98765 43210" and "9876543210" match
  if length(v_digits) = 10 and exists (
    select 1 from public.player_contacts c
     where c.tournament_id = t.id and right(regexp_replace(coalesce(c.phone, ''), '\D', '', 'g'), 10) = v_digits) then
    raise exception 'This mobile number is already registered in this tournament';
  end if;

  insert into public.players (tournament_id, name, role, batting_style, bowling_style, age, city, photo_url,
                              base_price, status, team_id, sold_price, source)
  values (t.id, left(trim(p_player->>'name'), 80), p_player->>'role', p_player->>'batting_style', p_player->>'bowling_style',
          (p_player->>'age')::integer, p_player->>'city', p_player->>'photo_url',
          t.base_price, 'sold', tm.id, 0, p_source)
  returning id into v_id;
  if nullif(trim(coalesce(p_phone, '')), '') is not null then
    insert into public.player_contacts (player_id, tournament_id, phone) values (v_id, t.id, trim(p_phone));
  end if;
  return v_id;
end $$;

-- Owner removes a player their team added (auctioned players stay; only the organiser can release those)
create or replace function public.owner_remove_player(p_player uuid) returns void
language plpgsql security definer set search_path = public as $$
declare
  p public.players%rowtype;
begin
  if not public.account_active(auth.uid()) then raise exception 'Your login is paused. Please contact the organiser'; end if;
  select x.* into p from public.players x join public.teams tm on tm.id = x.team_id
   where x.id = p_player and tm.owner_user_id = auth.uid() and tm.player_access = 'approved'
   for update of x;
  if not found then raise exception 'Player not found in your team'; end if;
  if p.source not in ('team-owner', 'team-link') then raise exception 'Only players your team added can be removed. Ask the organiser'; end if;
  update public.teams set spent = greatest(spent - coalesce(p.sold_price, 0), 0) where id = p.team_id;
  delete from public.players where id = p.id;
end $$;

revoke execute on function public.handle_player_access_change() from public, anon, authenticated;
revoke execute on function public.add_team_player(uuid, jsonb, text, text) from public, anon, authenticated;
revoke execute on function public.request_player_access(uuid), public.team_link(uuid, boolean), public.owner_remove_player(uuid) from public, anon;
grant execute on function public.request_player_access(uuid), public.team_link(uuid, boolean), public.owner_remove_player(uuid) to authenticated;
grant execute on function public.team_link_info(uuid) to anon, authenticated;

-- ---------------------------------------------------------------------
-- Start and finish the auction (same as migrations/009_auction_lifecycle.sql)
-- ---------------------------------------------------------------------

-- p_status: 'live' (start, or reopen a finished auction) or 'completed' (finish)
create or replace function public.set_auction_status(p_tournament uuid, p_status text)
returns void language plpgsql security definer set search_path = public as $$
declare
  st public.auction_state%rowtype;
begin
  if not public.is_organiser(p_tournament) then raise exception 'Only the organiser can do this'; end if;
  if p_status not in ('live', 'completed') then raise exception 'Unknown auction status'; end if;
  select * into st from public.auction_state where tournament_id = p_tournament for update;

  if p_status = 'completed' then
    if st.phase = 'bidding' then raise exception 'Close the player on stage first (SOLD, UNSOLD or Cancel)'; end if;
    update public.auction_state
       set player_id = null, current_bid = null, leading_team_id = null, phase = 'idle', ends_at = null,
           next_player_id = null, updated_at = now()
     where tournament_id = p_tournament;
  end if;
  update public.tournaments set status = p_status where id = p_tournament;
end $$;

-- Same as 005, plus: a finished auction takes no more players
create or replace function public.start_player(p_tournament uuid, p_player uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  st public.auction_state%rowtype;
  t public.tournaments%rowtype;
  p public.players%rowtype;
begin
  if not public.is_organiser(p_tournament) then raise exception 'Only the organiser can do this'; end if;
  select * into st from public.auction_state where tournament_id = p_tournament for update;
  if st.phase = 'bidding' then raise exception 'Finish the current player first'; end if;

  select * into t from public.tournaments where id = p_tournament;
  if t.status = 'completed' then raise exception 'The auction is finished. Reopen it to bring more players'; end if;

  select * into p from public.players where id = p_player and tournament_id = p_tournament;
  if not found or p.status not in ('available', 'unsold') then
    raise exception 'This player is not available for auction';
  end if;

  update public.auction_state
     set player_id = p_player,
         current_bid = null,
         leading_team_id = null,
         phase = 'bidding',
         ends_at = case when t.bid_timer_seconds > 0 then now() + make_interval(secs => t.bid_timer_seconds) end,
         next_player_id = public.keep_or_pick_next(p_tournament, st.next_player_id, p_player),
         updated_at = now()
   where tournament_id = p_tournament;
  update public.tournaments set status = 'live' where id = p_tournament and status = 'setup';
end $$;

revoke execute on function public.set_auction_status(uuid, text) from public, anon;
grant execute on function public.set_auction_status(uuid, text) to authenticated;

-- ---------------------------------------------------------------------
-- Test matches and squad roles (same as migrations/010_tests_and_roles.sql)
-- ---------------------------------------------------------------------

-- ---------------------------------------------------------------------
-- Matches: limited overs (T20, 50 overs ...) or a multi-day Test
-- ---------------------------------------------------------------------

alter table public.matches add column if not exists match_type text not null default 'limited';
alter table public.matches drop constraint if exists matches_match_type_check;
alter table public.matches add constraint matches_match_type_check check (match_type in ('limited', 'test'));
alter table public.matches add column if not exists days integer;
alter table public.matches drop constraint if exists matches_days_check;
alter table public.matches add constraint matches_days_check check (days between 1 and 5);
-- Test scores in batting order: [{team, runs, wickets, balls, declared, follow_on}]
alter table public.matches add column if not exists innings jsonb;
alter table public.matches drop constraint if exists matches_outcome_check;
alter table public.matches add constraint matches_outcome_check check (outcome in ('win', 'tie', 'no_result', 'walkover', 'draw'));

-- A Test player can bat and bowl twice, so stats are kept per innings (1 or 2)
alter table public.player_match_stats add column if not exists innings smallint not null default 1;
do $$
begin
  if not exists (
    select 1 from pg_index i
      join pg_attribute a on a.attrelid = i.indrelid and a.attnum = any (i.indkey)
     where i.indrelid = 'public.player_match_stats'::regclass and i.indisprimary and a.attname = 'innings') then
    alter table public.player_match_stats drop constraint if exists player_match_stats_pkey;
    alter table public.player_match_stats add primary key (match_id, match_player_id, innings);
  end if;
end $$;

-- ---------------------------------------------------------------------
-- Squad roles
-- ---------------------------------------------------------------------

alter table public.players add column if not exists is_captain boolean not null default false;
alter table public.players add column if not exists is_vice_captain boolean not null default false;
alter table public.players add column if not exists is_keeper boolean not null default false;

-- A player who leaves a team (released, auction reset) loses its captain / keeper marks
create or replace function public.clear_squad_roles() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.team_id is distinct from old.team_id then
    new.is_captain := false;
    new.is_vice_captain := false;
    new.is_keeper := false;
  end if;
  return new;
end $$;

drop trigger if exists clear_squad_roles on public.players;
create trigger clear_squad_roles before update of team_id on public.players
  for each row execute function public.clear_squad_roles();

-- Team owner (own squad) or organiser: playing role plus captain / vice-captain / keeper (one each per team)
create or replace function public.set_player_role(p_player uuid, p_role text, p_captain boolean, p_vice boolean, p_keeper boolean)
returns void language plpgsql security definer set search_path = public as $$
declare
  p public.players%rowtype;
  tm public.teams%rowtype;
begin
  select * into p from public.players where id = p_player for update;
  if not found or p.team_id is null or p.status <> 'sold' then raise exception 'Player not found in a squad'; end if;
  select * into tm from public.teams where id = p.team_id;
  if not (public.is_organiser(p.tournament_id) or (tm.owner_user_id = auth.uid() and public.account_active(auth.uid()))) then
    raise exception 'Only the team owner or the organiser can do this';
  end if;
  if p_role is not null and p_role not in ('Batsman', 'Bowler', 'All-rounder', 'Wicket-keeper') then raise exception 'Unknown role'; end if;
  if coalesce(p_captain, false) and coalesce(p_vice, false) then raise exception 'Captain and vice-captain must be different players'; end if;

  if p_captain then update public.players set is_captain = false where team_id = p.team_id and id <> p.id and is_captain; end if;
  if p_vice then update public.players set is_vice_captain = false where team_id = p.team_id and id <> p.id and is_vice_captain; end if;
  if p_keeper then update public.players set is_keeper = false where team_id = p.team_id and id <> p.id and is_keeper; end if;
  update public.players
     set role = p_role, is_captain = coalesce(p_captain, false), is_vice_captain = coalesce(p_vice, false), is_keeper = coalesce(p_keeper, false)
   where id = p.id;
end $$;

-- ---------------------------------------------------------------------
-- Captain and keeper in each playing XI
-- ---------------------------------------------------------------------

alter table public.match_players add column if not exists is_captain boolean not null default false;
alter table public.match_players add column if not exists is_keeper boolean not null default false;

-- Same as 007, plus captain / keeper. Once the match has started, players already in the XI keep
-- their place but their role, captain and keeper marks can still change.
create or replace function public.scorer_lineup(p_match uuid, p_pin text, p_device text, p_team uuid, p_players jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare
  m public.matches%rowtype;
  v_started boolean;
  p jsonb;
  i integer := 0;
begin
  if not public.scorer_ok(p_match, p_pin, p_device) then raise exception 'Wrong PIN'; end if;
  select * into m from public.matches where id = p_match;
  if p_team is distinct from m.team_a_id and p_team is distinct from m.team_b_id then raise exception 'That team is not in this match'; end if;
  if (select count(*) from jsonb_array_elements(p_players) x where coalesce((x->>'is_captain')::boolean, false)) > 1 then
    raise exception 'Pick only one captain';
  end if;
  if (select count(*) from jsonb_array_elements(p_players) x where coalesce((x->>'is_keeper')::boolean, false)) > 1 then
    raise exception 'Pick only one wicket-keeper';
  end if;
  select exists (select 1 from public.match_events where match_id = p_match and type = 'innings_start') into v_started;
  if not v_started then
    delete from public.match_players where match_id = p_match and team_id = p_team;
  else
    update public.match_players set is_captain = false, is_keeper = false where match_id = p_match and team_id = p_team;
  end if;
  for p in select * from jsonb_array_elements(p_players) loop
    i := i + 1;
    -- players must belong to this team (squad) or be an approved guest of this team
    if (p->>'player_id') is not null and not exists (
      select 1 from public.players where id = (p->>'player_id')::uuid and team_id = p_team) then
      raise exception 'A player is not in this team''s squad';
    end if;
    if (p->>'guest_id') is not null and not exists (
      select 1 from public.guest_players where id = (p->>'guest_id')::uuid and team_id = p_team and status = 'approved') then
      raise exception 'Guest players need the organiser''s approval first';
    end if;
    if (p->>'player_id') is null and (p->>'guest_id') is null then raise exception 'Unknown player'; end if;
    if v_started then
      update public.match_players
         set role = p->>'role', is_captain = coalesce((p->>'is_captain')::boolean, false), is_keeper = coalesce((p->>'is_keeper')::boolean, false)
       where match_id = p_match and team_id = p_team
         and (player_id = (p->>'player_id')::uuid or guest_id = (p->>'guest_id')::uuid);
      if found then continue; end if;
    end if;
    insert into public.match_players (match_id, tournament_id, team_id, player_id, guest_id, name, role, sort, is_captain, is_keeper)
    values (p_match, m.tournament_id, p_team, (p->>'player_id')::uuid, (p->>'guest_id')::uuid,
            left(coalesce(p->>'name', 'Player'), 80), p->>'role', i,
            coalesce((p->>'is_captain')::boolean, false), coalesce((p->>'is_keeper')::boolean, false));
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- Scoring: Test match actions (stumps, breaks, end as a draw) and results
-- ---------------------------------------------------------------------

create or replace function public.scorer_event(p_match uuid, p_pin text, p_device text, p_seq integer, p_type text, p_data jsonb, p_live jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare
  m public.matches%rowtype;
  v_last integer;
begin
  if not public.scorer_ok(p_match, p_pin, p_device) then raise exception 'Wrong PIN'; end if;
  select * into m from public.matches where id = p_match for update;
  if m.status = 'completed' then raise exception 'This match is finished'; end if;
  if p_type not in ('toss', 'innings_start', 'ball', 'new_batter', 'new_bowler', 'swap', 'retire', 'end_innings', 'stumps', 'break', 'end_match') then
    raise exception 'Unknown scoring action';
  end if;
  if p_type in ('stumps', 'break', 'end_match') and m.match_type <> 'test' then raise exception 'Only for Test matches'; end if;
  select coalesce(max(seq), 0) into v_last from public.match_events where match_id = p_match;
  if p_seq <> v_last + 1 then raise exception 'Out of sync, reloading the latest score'; end if;
  insert into public.match_events (match_id, tournament_id, seq, type, data) values (p_match, m.tournament_id, p_seq, p_type, p_data);
  update public.matches set status = 'live', live_score = p_live where id = p_match;
end $$;

-- Same as 007, plus draws, Test innings scores and per-innings stats
create or replace function public.scorer_finish(p_match uuid, p_pin text, p_device text, p_result jsonb, p_changes jsonb, p_stats jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare
  m public.matches%rowtype;
  c jsonb;
begin
  if not public.scorer_ok(p_match, p_pin, p_device) then raise exception 'Wrong PIN'; end if;
  select * into m from public.matches where id = p_match for update;
  if p_result->>'outcome' not in ('win', 'tie', 'no_result', 'walkover', 'draw') then raise exception 'Invalid result'; end if;
  if p_result->>'outcome' = 'draw' and m.match_type <> 'test' then raise exception 'Only a Test match can be drawn'; end if;
  if (p_result->>'winner_team_id') is not null
     and (p_result->>'winner_team_id')::uuid is distinct from m.team_a_id
     and (p_result->>'winner_team_id')::uuid is distinct from m.team_b_id then
    raise exception 'Winner must be one of the two teams';
  end if;

  update public.matches set
    status = 'completed',
    outcome = p_result->>'outcome',
    winner_team_id = (p_result->>'winner_team_id')::uuid,
    batting_first = p_result->>'batting_first',
    a_runs = (p_result->>'a_runs')::int, a_wickets = (p_result->>'a_wickets')::int, a_balls = (p_result->>'a_balls')::int,
    b_runs = (p_result->>'b_runs')::int, b_wickets = (p_result->>'b_wickets')::int, b_balls = (p_result->>'b_balls')::int,
    innings = case when jsonb_typeof(p_result->'innings') = 'array' then p_result->'innings' end,
    result_text = left(p_result->>'result_text', 200),
    live_score = null
  where id = p_match;

  for c in select * from jsonb_array_elements(coalesce(p_changes, '[]'::jsonb)) loop
    update public.matches
       set team_a_id = (c->>'team_a_id')::uuid, team_b_id = (c->>'team_b_id')::uuid
     where id = (c->>'id')::uuid and tournament_id = m.tournament_id and stage = 'knockout' and status <> 'completed';
  end loop;

  delete from public.player_match_stats where match_id = p_match;
  insert into public.player_match_stats
    (match_id, match_player_id, innings, tournament_id, team_id, player_id, guest_id, name, did_bat, bat_runs, bat_balls, fours, sixes, out, how_out,
     bowl_balls, bowl_runs, wickets, maidens, wides, noballs, catches, stumpings, run_outs)
  select p_match, mp.id, coalesce((s->>'innings')::smallint, 1), m.tournament_id, mp.team_id, mp.player_id, mp.guest_id, mp.name,
         coalesce((s->>'did_bat')::boolean, false), coalesce((s->>'bat_runs')::int, 0), coalesce((s->>'bat_balls')::int, 0),
         coalesce((s->>'fours')::int, 0), coalesce((s->>'sixes')::int, 0), coalesce((s->>'out')::boolean, false), s->>'how_out',
         coalesce((s->>'bowl_balls')::int, 0), coalesce((s->>'bowl_runs')::int, 0), coalesce((s->>'wickets')::int, 0),
         coalesce((s->>'maidens')::int, 0), coalesce((s->>'wides')::int, 0), coalesce((s->>'noballs')::int, 0),
         coalesce((s->>'catches')::int, 0), coalesce((s->>'stumpings')::int, 0), coalesce((s->>'run_outs')::int, 0)
    from jsonb_array_elements(coalesce(p_stats, '[]'::jsonb)) s
    join public.match_players mp on mp.id = (s->>'match_player_id')::uuid and mp.match_id = p_match;
end $$;

revoke execute on function public.clear_squad_roles() from public, anon, authenticated;
revoke execute on function public.set_player_role(uuid, text, boolean, boolean, boolean) from public, anon;
grant execute on function public.set_player_role(uuid, text, boolean, boolean, boolean) to authenticated;
grant execute on function
  public.scorer_event(uuid, text, text, integer, text, jsonb, jsonb),
  public.scorer_lineup(uuid, text, text, uuid, jsonb),
  public.scorer_finish(uuid, text, text, jsonb, jsonb, jsonb)
  to anon, authenticated;

-- CRICMATE HARDENING MIGRATIONS 011+
-- Apply in a transaction. Existing duplicates stop this migration without deleting data.
begin;

create or replace function public.mobile_key(phone text) returns text
language sql immutable set search_path = public as $$
  select case
    when d ~ '^[6-9][0-9]{9}$' then d
    when d ~ '^91[6-9][0-9]{9}$' then substring(d from 3)
    when d ~ '^0[6-9][0-9]{9}$' then substring(d from 2)
  end from (select regexp_replace(coalesce(phone,''), '[^0-9]', '', 'g') d) s;
$$;

do $$ begin
  if exists (select 1 from public.player_contacts
    where public.mobile_key(phone) is not null
    group by tournament_id, public.mobile_key(phone) having count(*) > 1) then
    raise exception 'Duplicate mobile numbers exist. Review player_contacts grouped by tournament_id and mobile_key(phone), resolve explicitly, then rerun 011. No records have been deleted.';
  end if;
end $$;
create unique index if not exists contacts_tournament_mobile_unique
  on public.player_contacts(tournament_id, public.mobile_key(phone))
  where public.mobile_key(phone) is not null;

create or replace function public.guard_contact() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not exists(select 1 from public.players where id = new.player_id and tournament_id = new.tournament_id) then
    raise exception 'Contact must belong to the player tournament';
  end if;
  if nullif(trim(new.phone),'') is not null then
    if public.mobile_key(new.phone) is null or new.phone !~ '^[+0-9 ().-]+$' then raise exception 'Invalid Indian mobile number'; end if;
    new.phone := '+91' || public.mobile_key(new.phone);
  end if;
  return new;
end $$;
drop trigger if exists guard_contact on public.player_contacts;
create trigger guard_contact before insert or update on public.player_contacts for each row execute function public.guard_contact();
revoke all on function public.guard_contact() from public, anon, authenticated;

create or replace function public.photo_path_allowed(path text) returns boolean
language plpgsql stable security definer set search_path = public as $$
begin
  if path !~ '^[0-9a-fA-F-]{36}/[^/]+$' then return false; end if;
  return public.is_organiser(split_part(path, '/', 1)::uuid);
exception when invalid_text_representation then return false;
end $$;
revoke all on function public.photo_path_allowed(text) from public, anon;
grant execute on function public.photo_path_allowed(text) to authenticated;
drop policy if exists "photos upload" on storage.objects;
drop policy if exists "photos update" on storage.objects;
drop policy if exists "photos delete" on storage.objects;
create policy "photos upload" on storage.objects for insert to authenticated
  with check(bucket_id = 'photos' and public.photo_path_allowed(name));
create policy "photos update" on storage.objects for update to authenticated
  using(bucket_id = 'photos' and public.photo_path_allowed(name))
  with check(bucket_id = 'photos' and public.photo_path_allowed(name));
create policy "photos delete" on storage.objects for delete to authenticated
  using(bucket_id = 'photos' and public.photo_path_allowed(name));

-- Service-only, shared across server instances. Keys are hashes, never raw addresses.
create table if not exists public.registration_limits (
  key text primary key, window_at timestamptz not null, requests integer not null
);
alter table public.registration_limits enable row level security;
revoke all on public.registration_limits from anon, authenticated;
create or replace function public.registration_allow(p_key text, p_limit integer default 20) returns boolean
language plpgsql security definer set search_path = public as $$
declare n integer;
begin
  insert into public.registration_limits as r values (p_key, now(), 1)
  on conflict(key) do update set
    requests = case when r.window_at < now() - interval '1 minute' then 1 else r.requests + 1 end,
    window_at = case when r.window_at < now() - interval '1 minute' then now() else r.window_at end
  returning requests into n;
  delete from public.registration_limits where window_at < now() - interval '1 day';
  return n <= p_limit;
end $$;
revoke all on function public.registration_allow(text, integer) from public, anon, authenticated;
grant execute on function public.registration_allow(text, integer) to service_role;

create or replace function public.register_player(p_token uuid, p_player jsonb, p_source text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare t public.tournaments%rowtype; v_id uuid; mobile text;
begin
  select * into t from public.tournaments where registration_token = p_token for share;
  if not found then raise exception 'Invalid registration link'; end if;
  if not t.registration_open or not public.tournament_active(t.id) then raise exception 'Registration is closed'; end if;
  mobile := public.mobile_key(p_player->>'phone');
  if mobile is null then raise exception 'Invalid Indian mobile number'; end if;
  if length(trim(coalesce(p_player->>'name',''))) not between 1 and 80 then raise exception 'Invalid player name'; end if;
  -- The unique contact index arbitrates concurrent requests. This block rolls BOTH inserts back.
  begin
    insert into public.players(tournament_id,name,role,batting_style,bowling_style,age,city,photo_url,base_price,status,source)
    values(t.id,trim(p_player->>'name'),p_player->>'role',p_player->>'batting_style',p_player->>'bowling_style',
      (p_player->>'age')::integer,p_player->>'city',p_player->>'photo_url',t.base_price,'pending',p_source)
    returning id into v_id;
    insert into public.player_contacts values(v_id,t.id,'+91' || mobile);
  exception when unique_violation then
    if exists(select 1 from public.player_contacts where tournament_id=t.id and public.mobile_key(phone)=mobile) then
      return jsonb_build_object('duplicate',true);
    end if;
    raise;
  end;
  return jsonb_build_object('id',v_id,'duplicate',false);
end $$;
revoke all on function public.register_player(uuid,jsonb,text) from public, anon, authenticated;
grant execute on function public.register_player(uuid,jsonb,text) to service_role;
commit;


begin;
-- Explicit allowlists; newly added columns never become public by accident.
create or replace view public.tournament_display as
select id, name, venue, starts_on, team_budget, base_price, min_squad, max_squad,
  bid_timer_seconds, increment_slabs, auto_close, auto_next, result_pause_seconds,
  registration_open, status, suspended, fixture_settings, created_at,
  case when organiser_id = auth.uid() or public.is_admin() then organiser_id end as organiser_id,
  case when organiser_id = auth.uid() or public.is_admin() then registration_token end as registration_token,
  case when organiser_id = auth.uid() or public.is_admin() then suspended_reason end as suspended_reason
from public.tournaments;
create or replace view public.team_display as
select id, tournament_id, name, short_name, color, logo_url, purse, spent, created_at,
  case when owner_user_id = auth.uid() or public.is_organiser(tournament_id) then owner_name end as owner_name,
  case when owner_user_id = auth.uid() or public.is_organiser(tournament_id) then owner_user_id end as owner_user_id,
  case when owner_user_id = auth.uid() or public.is_organiser(tournament_id) then owner_login end as owner_login,
  case when owner_user_id = auth.uid() or public.is_organiser(tournament_id) then player_access else 'none' end as player_access
from public.teams;
revoke all on public.tournament_display, public.team_display from anon, authenticated;
grant select on public.tournament_display, public.team_display to anon, authenticated;

create or replace function public.registration_info(p_token uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('name', name, 'venue', venue,
    'registration_open', registration_open and public.tournament_active(id))
  from public.tournaments where registration_token = p_token;
$$;
revoke all on function public.registration_info(uuid) from public;
grant execute on function public.registration_info(uuid) to anon, authenticated;

create or replace function public.owner_teams() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(to_jsonb(tm) || jsonb_build_object('tournaments',
    jsonb_build_object('id',t.id,'name',t.name,'status',t.status))), '[]'::jsonb)
  from public.teams tm join public.tournaments t on t.id = tm.tournament_id
  where tm.owner_user_id = auth.uid();
$$;
revoke all on function public.owner_teams() from public, anon;
grant execute on function public.owner_teams() to authenticated;
commit;


begin;
alter table public.matches add column if not exists score_revision bigint not null default 0;
create table if not exists public.scoring_actions (
  match_id uuid not null references public.matches on delete cascade,
  action_id uuid not null,
  device text not null,
  payload jsonb not null,
  revision bigint not null,
  created_at timestamptz not null default now(),
  primary key(match_id,action_id)
);
alter table public.scoring_actions enable row level security;
revoke all on public.scoring_actions from anon, authenticated;

create or replace function public.bump_score_revision() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update public.matches set score_revision = score_revision + 1
    where id = case when tg_op = 'DELETE' then old.match_id else new.match_id end;
  return null;
end $$;
drop trigger if exists score_event_revision on public.match_events;
create trigger score_event_revision after insert or update or delete on public.match_events
  for each row execute function public.bump_score_revision();
drop trigger if exists score_lineup_revision on public.match_players;
create trigger score_lineup_revision after insert or update or delete on public.match_players
  for each row execute function public.bump_score_revision();
drop trigger if exists score_device_revision on public.match_scorers;
create trigger score_device_revision after update of device_id, pin on public.match_scorers
  for each row when (new.device_id is distinct from old.device_id or new.pin is distinct from old.pin)
  execute function public.bump_score_revision();

create or replace function public.score_config_revision() returns trigger
language plpgsql set search_path = public as $$
begin
  if (to_jsonb(new) - array['score_revision','live_score','status']) is distinct from
     (to_jsonb(old) - array['score_revision','live_score','status'])
     or (new.status is distinct from old.status and (new.status = 'completed' or old.status = 'completed')) then
    new.score_revision := old.score_revision + 1;
  end if;
  return new;
end $$;
drop trigger if exists score_config_revision on public.matches;
create trigger score_config_revision before update on public.matches for each row execute function public.score_config_revision();

create or replace function public.scorer_action(p_match uuid, p_pin text, p_device text,
  p_action uuid, p_revision bigint, p_kind text, p_seq integer, p_data jsonb, p_live jsonb)
returns bigint language plpgsql security definer set search_path = public as $$
declare m public.matches%rowtype; previous public.scoring_actions%rowtype; payload jsonb; revision bigint;
begin
  -- Same lock order as legacy scorer_ok -> matches. Claims and writes cannot race.
  perform 1 from public.match_scorers where match_id = p_match for update;
  if not public.scorer_ok(p_match,p_pin,p_device) then raise exception 'Wrong PIN'; end if;
  select * into m from public.matches where id = p_match for update;
  payload := jsonb_build_object('revision',p_revision,'kind',p_kind,'seq',p_seq,'data',p_data,'live',p_live);
  select * into previous from public.scoring_actions where match_id=p_match and action_id=p_action;
  if found then
    if previous.device <> p_device or previous.payload <> payload then raise exception 'Action identifier reused with different input'; end if;
    return previous.revision;
  end if;
  if m.status = 'completed' then raise exception 'This match is finished'; end if;
  if m.score_revision <> p_revision then raise exception 'Score changed. Review pending actions before continuing'; end if;
  if p_kind = 'undo' then
    perform public.scorer_undo(p_match,p_pin,p_device,p_seq,p_live);
  elsif p_kind = 'event' then
    perform public.scorer_event(p_match,p_pin,p_device,p_seq,p_data->>'type',p_data,p_live);
  else raise exception 'Unknown scoring action'; end if;
  select score_revision into revision from public.matches where id=p_match;
  insert into public.scoring_actions values(p_match,p_action,p_device,payload,revision,now());
  return revision;
end $$;
revoke all on function public.bump_score_revision(), public.score_config_revision() from public,anon,authenticated;
revoke all on function public.scorer_action(uuid,text,text,uuid,bigint,text,integer,jsonb,jsonb) from public;
grant execute on function public.scorer_action(uuid,text,text,uuid,bigint,text,integer,jsonb,jsonb) to anon,authenticated;
commit;


begin;
-- Called by an explicitly installed one-second pg_cron job, never a minute-level Vercel cron.
create or replace function public.tick_due_auctions() returns integer
language plpgsql security definer set search_path = public as $$
declare r record; n integer := 0;
begin
  for r in select s.tournament_id from public.auction_state s join public.tournaments t on t.id=s.tournament_id
    where t.status='live' and not t.suspended and (
      (s.phase='bidding' and t.auto_close and s.ends_at <= now()) or
      (s.phase in ('sold','unsold') and t.auto_next and s.updated_at + make_interval(secs=>t.result_pause_seconds) <= now()))
    order by s.updated_at limit 100
  loop
    perform public.auction_tick(r.tournament_id); n := n+1;
  end loop;
  return n;
end $$;
revoke all on function public.tick_due_auctions() from public,anon,authenticated;
grant execute on function public.tick_due_auctions() to service_role;

create table if not exists public.audit_history (
  id bigint generated always as identity primary key,
  tournament_id uuid not null references public.tournaments on delete cascade,
  actor uuid, actor_kind text not null, at timestamptz not null default now(),
  action text not null, entity_id uuid, before_value jsonb, after_value jsonb
);
alter table public.audit_history enable row level security;
revoke all on public.audit_history from anon,authenticated;
grant select on public.audit_history to authenticated;
drop policy if exists "organiser reads audit" on public.audit_history;
create policy "organiser reads audit" on public.audit_history for select to authenticated using(public.is_organiser(tournament_id));
create or replace function public.record_audit_change() returns trigger
language plpgsql security definer set search_path = public as $$
declare tid uuid; eid uuid; old_value jsonb; new_value jsonb;
begin
  if tg_table_name='players' then
    tid:=new.tournament_id; eid:=new.id;
    old_value:=jsonb_build_object('team_id',old.team_id,'status',old.status,'sold_price',old.sold_price);
    new_value:=jsonb_build_object('team_id',new.team_id,'status',new.status,'sold_price',new.sold_price);
  elsif tg_table_name='matches' then
    tid:=new.tournament_id; eid:=new.id;
    old_value:=jsonb_build_object('status',old.status,'result',old.result_text,'winner',old.winner_team_id,'a_runs',old.a_runs,'b_runs',old.b_runs,'innings',old.innings);
    new_value:=jsonb_build_object('status',new.status,'result',new.result_text,'winner',new.winner_team_id,'a_runs',new.a_runs,'b_runs',new.b_runs,'innings',new.innings);
  elsif tg_table_name='match_scorers' then
    tid:=new.tournament_id; eid:=new.match_id;
    old_value:=jsonb_build_object('device_name',old.device_name);
    new_value:=jsonb_build_object('device_name',new.device_name);
  else
    tid:=new.id; eid:=new.id;
    old_value:=jsonb_build_object('status',old.status);
    new_value:=jsonb_build_object('status',new.status);
  end if;
  if old_value is distinct from new_value or tg_table_name='match_scorers' then
    insert into public.audit_history(tournament_id,actor,actor_kind,action,entity_id,before_value,after_value)
      values(tid,auth.uid(),case when auth.uid() is null then 'database or PIN scorer' else 'account' end,
        tg_table_name || '.changed',eid,old_value,new_value);
  end if;
  return null;
end $$;
revoke all on function public.record_audit_change() from public,anon,authenticated;
drop trigger if exists audit_player on public.players;
create trigger audit_player after update of team_id,status,sold_price on public.players for each row execute function public.record_audit_change();
drop trigger if exists audit_match on public.matches;
create trigger audit_match after update of result_text,winner_team_id,a_runs,b_runs,innings on public.matches for each row execute function public.record_audit_change();
drop trigger if exists audit_takeover on public.match_scorers;
create trigger audit_takeover after update of device_id on public.match_scorers for each row when (old.device_id is distinct from new.device_id) execute function public.record_audit_change();
drop trigger if exists audit_auction on public.tournaments;
create trigger audit_auction after update of status on public.tournaments for each row execute function public.record_audit_change();

create table if not exists public.sponsors (
  id uuid primary key default gen_random_uuid(), tournament_id uuid not null references public.tournaments on delete cascade,
  name text not null check(length(trim(name)) between 1 and 80), logo_url text,
  created_at timestamptz not null default now(),
  check(logo_url is null or logo_url like 'https://%')
);
alter table public.sponsors enable row level security;
drop policy if exists "sponsors public read" on public.sponsors;
create policy "sponsors public read" on public.sponsors for select using(true);
drop policy if exists "organiser manages sponsors" on public.sponsors;
create policy "organiser manages sponsors" on public.sponsors for all to authenticated
  using(public.is_organiser(tournament_id)) with check(public.is_organiser(tournament_id));
grant select on public.sponsors to anon,authenticated;
grant insert,update,delete on public.sponsors to authenticated;
commit;


begin;
create table if not exists public.registration_uploads (
  path text primary key, url text not null unique,
  state text not null default 'pending' check(state in ('pending','referenced','deleting')),
  created_at timestamptz not null default now()
);
alter table public.registration_uploads enable row level security;
revoke all on public.registration_uploads from anon,authenticated;
grant all on public.registration_uploads to service_role;
create or replace function public.reference_registration_upload() returns trigger
language plpgsql security definer set search_path=public as $$
declare current_state text;
begin
  select state into current_state from public.registration_uploads where url=new.photo_url for update;
  if found then
    if current_state='deleting' then raise exception 'Photo expired. Upload it again'; end if;
    update public.registration_uploads set state='referenced' where url=new.photo_url;
  end if;
  return new;
end $$;
drop trigger if exists reference_registration_upload on public.players;
create trigger reference_registration_upload before insert or update of photo_url on public.players
  for each row execute function public.reference_registration_upload();
create or replace function public.claim_abandoned_uploads() returns table(path text)
language sql security definer set search_path=public as $$
  update public.registration_uploads j set state='deleting'
  where j.path in (select x.path from public.registration_uploads x
    where x.created_at < now()-interval '24 hours' and x.state in ('pending','deleting')
      and not exists(select 1 from public.players p where p.photo_url=x.url)
    order by x.created_at limit 100 for update skip locked)
  returning j.path;
$$;
revoke all on function public.reference_registration_upload(),public.claim_abandoned_uploads() from public,anon,authenticated;
grant execute on function public.claim_abandoned_uploads() to service_role;
commit;


begin;
create or replace function public.save_player_contact(p_tournament uuid,p_player uuid,p_data jsonb,p_phone text)
returns uuid language plpgsql security definer set search_path=public as $$
declare v_id uuid;
begin
  if not public.is_organiser(p_tournament) then raise exception 'Only the organiser can do this'; end if;
  if length(trim(coalesce(p_data->>'name',''))) not between 1 and 80 then raise exception 'Player name must contain 1–80 characters'; end if;
  if p_data->>'role' is not null and p_data->>'role' not in ('Batsman','Bowler','All-rounder','Wicket-keeper') then raise exception 'Unknown player role'; end if;
  if p_data->>'age' is not null and (p_data->>'age')::integer not between 5 and 100 then raise exception 'Age must be between 5 and 100'; end if;
  if greatest(length(p_data->>'city'),length(p_data->>'batting_style'),length(p_data->>'bowling_style')) > 120 then raise exception 'Player fields are too long'; end if;
  if p_player is null then
    insert into public.players(tournament_id,name,role,batting_style,bowling_style,age,city,photo_url,category,base_price,source)
    values(p_tournament,trim(p_data->>'name'),p_data->>'role',p_data->>'batting_style',p_data->>'bowling_style',
      (p_data->>'age')::integer,p_data->>'city',p_data->>'photo_url',p_data->>'category',(p_data->>'base_price')::integer,
      coalesce(p_data->>'source','manual')) returning id into v_id;
  else
    update public.players set name=trim(p_data->>'name'),role=p_data->>'role',batting_style=p_data->>'batting_style',
      bowling_style=p_data->>'bowling_style',age=(p_data->>'age')::integer,city=p_data->>'city',photo_url=p_data->>'photo_url',
      category=p_data->>'category',base_price=(p_data->>'base_price')::integer
    where id=p_player and tournament_id=p_tournament returning id into v_id;
    if not found then raise exception 'Player not found'; end if;
  end if;
  insert into public.player_contacts(player_id,tournament_id,phone) values(v_id,p_tournament,p_phone)
    on conflict(player_id) do update set phone=excluded.phone;
  return v_id;
end $$;
create or replace function public.import_players(p_tournament uuid,p_players jsonb) returns integer
language plpgsql security definer set search_path=public as $$
declare p jsonb; n integer:=0;
begin
  if not public.is_organiser(p_tournament) then raise exception 'Only the organiser can import'; end if;
  if jsonb_typeof(p_players)<>'array' or jsonb_array_length(p_players)>2000 then raise exception 'Import up to 2000 players at a time'; end if;
  for p in select * from jsonb_array_elements(p_players) loop
    perform public.save_player_contact(p_tournament,null,p,p->>'phone'); n:=n+1;
  end loop;
  return n;
end $$;
create or replace function public.reserve_photo(p_path text,p_url text) returns void
language plpgsql security definer set search_path=public as $$
begin
  if not public.photo_path_allowed(p_path) or p_url not like 'https://%/storage/v1/object/public/photos/' || p_path then
    raise exception 'Invalid tournament photo path';
  end if;
  insert into public.registration_uploads(path,url) values(p_path,p_url);
end $$;
create or replace function public.reference_registration_upload() returns trigger
language plpgsql security definer set search_path=public as $$
declare current_state text; photo text := coalesce(to_jsonb(new)->>'photo_url',to_jsonb(new)->>'logo_url');
begin
  select state into current_state from public.registration_uploads where url=photo for update;
  if found then
    if current_state='deleting' then raise exception 'Photo expired. Upload it again'; end if;
    update public.registration_uploads set state='referenced' where url=photo;
  end if;
  return new;
end $$;
drop trigger if exists reference_sponsor_upload on public.sponsors;
create trigger reference_sponsor_upload before insert or update of logo_url on public.sponsors
  for each row execute function public.reference_registration_upload();
drop trigger if exists reference_team_upload on public.teams;
create trigger reference_team_upload before insert or update of logo_url on public.teams
  for each row execute function public.reference_registration_upload();
revoke all on function public.save_player_contact(uuid,uuid,jsonb,text),public.import_players(uuid,jsonb),public.reserve_photo(text,text) from public,anon;
grant execute on function public.save_player_contact(uuid,uuid,jsonb,text),public.import_players(uuid,jsonb),public.reserve_photo(text,text) to authenticated;
create or replace function public.scorer_readiness(p_tournament uuid) returns integer
language plpgsql stable security definer set search_path=public as $$
begin
  if not public.is_organiser(p_tournament) then raise exception 'Only the organiser can do this'; end if;
  return (select count(*)::integer from public.matches m where m.tournament_id=p_tournament
    and m.status<>'completed' and m.team_a_id is not null and m.team_b_id is not null
    and not exists(select 1 from public.match_scorers sc where sc.match_id=m.id));
end $$;
revoke all on function public.scorer_readiness(uuid) from public,anon;
grant execute on function public.scorer_readiness(uuid) to authenticated;
commit;


begin;

create or replace function public.reset_auction(p_tournament uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_organiser(p_tournament) then raise exception 'Only the organiser can do this'; end if;
  perform 1 from public.auction_state where tournament_id=p_tournament for update;
  update public.players set status = 'available', team_id = null, sold_price = null
   where tournament_id = p_tournament and status in ('sold', 'unsold');
  update public.teams set spent = 0 where tournament_id = p_tournament;
  delete from public.bids where tournament_id = p_tournament;
  update public.auction_state
     set player_id = null, current_bid = null, leading_team_id = null, phase = 'idle', ends_at = null,
         next_player_id = null, updated_at = now()
   where tournament_id = p_tournament;
  update public.tournaments set status = 'setup' where id = p_tournament;
end $$;

create or replace function public.release_player(p_player uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  p public.players%rowtype;
begin
  select * into p from public.players where id = p_player;
  if not found or not public.is_organiser(p.tournament_id) then raise exception 'Only the organiser can do this'; end if;
  perform 1 from public.auction_state where tournament_id=p.tournament_id for update;
  select * into p from public.players where id=p_player for update;
  if not found or not public.is_organiser(p.tournament_id) then raise exception 'Only the organiser can do this'; end if;
  if exists (select 1 from public.auction_state where player_id = p_player and phase = 'bidding') then
    raise exception 'This player is being auctioned right now';
  end if;
  if p.status = 'sold' and p.team_id is not null then
    update public.teams set spent = greatest(spent - coalesce(p.sold_price, 0), 0) where id = p.team_id;
  end if;
  update public.players set status = 'available', team_id = null, sold_price = null where id = p_player;
end $$;

create or replace function public.assign_player(p_player uuid, p_team uuid, p_price integer)
returns void language plpgsql security definer set search_path = public as $$
declare
  p public.players%rowtype;
  tm public.teams%rowtype;
begin
  select * into p from public.players where id = p_player;
  if not found or not public.is_organiser(p.tournament_id) then raise exception 'Only the organiser can do this'; end if;
  perform 1 from public.auction_state where tournament_id=p.tournament_id for update;
  select * into p from public.players where id=p_player for update;
  if not found or not public.is_organiser(p.tournament_id) then raise exception 'Only the organiser can do this'; end if;
  if p.status = 'sold' then raise exception 'Release this player first'; end if;
  if exists (select 1 from public.auction_state where player_id = p_player and phase = 'bidding') then
    raise exception 'This player is being auctioned right now';
  end if;
  select * into tm from public.teams where id = p_team and tournament_id = p.tournament_id for update;
  if not found then raise exception 'Team not found'; end if;
  if (select count(*) from public.players where team_id=p_team and status='sold') >= (select max_squad from public.tournaments where id=p.tournament_id) then raise exception 'Squad is full'; end if;
  if p_price < 0 or p_price > tm.purse - tm.spent then raise exception 'Team does not have enough purse'; end if;

  update public.players set status = 'sold', team_id = p_team, sold_price = p_price where id = p_player;
  update public.teams set spent = spent + p_price where id = p_team;
end $$;

create or replace function public.apply_bid(p_tournament uuid, p_team uuid, p_amount integer)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  st public.auction_state%rowtype;
  t public.tournaments%rowtype;
  tm public.teams%rowtype;
  p public.players%rowtype;
  v_min integer;
  v_squad integer;
  v_max integer;
begin
  if not public.tournament_active(p_tournament) then
    raise exception 'This auction is paused by the site admin';
  end if;

  select * into st from public.auction_state where tournament_id = p_tournament for update;
  if not found or st.phase <> 'bidding' or st.player_id is null then
    raise exception 'Bidding is not open right now';
  end if;
  if st.ends_at is not null and clock_timestamp() >= st.ends_at then
    raise exception 'Time is up for this player';
  end if;

  select * into tm from public.teams where id = p_team and tournament_id = p_tournament;
  if not found then raise exception 'Team not found'; end if;
  if st.leading_team_id = tm.id then raise exception 'You already have the highest bid'; end if;

  select * into t from public.tournaments where id = p_tournament;
  if t.status <> 'live' then raise exception 'Auction is not running'; end if;
  select * into p from public.players where id = st.player_id;

  v_min := case when st.current_bid is null then p.base_price
                else st.current_bid + public.bid_step(t.increment_slabs, st.current_bid) end;
  if p_amount < v_min then raise exception 'Minimum bid is Rs %', v_min; end if;

  select count(*) into v_squad from public.players where team_id = tm.id and status = 'sold';
  if v_squad >= t.max_squad then raise exception 'Squad is full (% players)', t.max_squad; end if;

  -- keep enough money to fill the remaining minimum squad at base price
  v_max := (tm.purse - tm.spent) - greatest(t.min_squad - v_squad - 1, 0) * t.base_price;
  if p_amount > v_max then
    raise exception 'Not enough purse. Max bid allowed is Rs %', greatest(v_max, 0);
  end if;

  update public.auction_state
     set current_bid = p_amount,
         leading_team_id = tm.id,
         ends_at = case when t.bid_timer_seconds > 0 then clock_timestamp() + make_interval(secs => t.bid_timer_seconds) end,
         updated_at = clock_timestamp()
   where tournament_id = p_tournament;

  insert into public.bids (tournament_id, player_id, team_id, amount)
  values (p_tournament, st.player_id, tm.id, p_amount);

  return jsonb_build_object('amount', p_amount, 'team_id', tm.id);
end $$;

create or replace function public.invalidate_match_rules() returns trigger
language plpgsql security definer set search_path=public as $$
begin
  update public.matches set score_revision=score_revision+1 where tournament_id=new.id;
  return null;
end $$;
drop trigger if exists invalidate_match_rules on public.tournaments;
create trigger invalidate_match_rules after update of fixture_settings on public.tournaments
  for each row when (new.fixture_settings is distinct from old.fixture_settings) execute function public.invalidate_match_rules();
revoke all on function public.invalidate_match_rules() from public,anon,authenticated;
commit;


-- Apply AFTER the new client rollout and after old tabs have reloaded. See docs/LOCAL-REVIEW.md.
begin;
-- Base tables remain writable through existing policies, but full rows are private.
drop policy if exists "tournaments readable" on public.tournaments;
create policy "tournaments readable" on public.tournaments for select to authenticated
  using(organiser_id = auth.uid() or public.is_admin());
drop policy if exists "teams readable" on public.teams;
create policy "teams readable" on public.teams for select to authenticated
  using(owner_user_id = auth.uid() or public.is_organiser(tournament_id));

commit;

-- 019: public player profile across tournaments (read-only, additive).
-- A player's entries in different tournaments are linked inside the database when the registered mobile
-- number AND the first name match (a family sharing one phone stays separate). The number is never returned.
-- Pending (unapproved) players and suspended tournaments are left out, the same as the public pages.
begin;

create or replace function public.player_career(p_player uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  with me as (
    select p.id, p.name, public.mobile_key(c.phone) as mobile
    from public.players p
    left join public.player_contacts c on c.player_id = p.id
    where p.id = p_player and p.status <> 'pending' and public.tournament_active(p.tournament_id)
  ),
  linked as (
    select distinct p.*
    from public.players p
    left join public.player_contacts c on c.player_id = p.id
    join me on p.id = me.id
      or (me.mobile is not null
          and public.mobile_key(c.phone) = me.mobile
          and lower(split_part(trim(p.name), ' ', 1)) = lower(split_part(trim(me.name), ' ', 1)))
    where p.status <> 'pending' and public.tournament_active(p.tournament_id)
  )
  select case when not exists (select 1 from me) then null else jsonb_build_object(
    'profile', (
      select jsonb_build_object('id', p.id, 'name', p.name, 'role', p.role, 'batting_style', p.batting_style,
        'bowling_style', p.bowling_style, 'city', p.city, 'photo_url', p.photo_url)
      from public.players p where p.id = p_player),
    'entries', coalesce((
      select jsonb_agg(jsonb_build_object('player_id', l.id, 'tournament_id', t.id, 'tournament', t.name,
          'starts_on', t.starts_on, 'team_id', tm.id, 'team', tm.name, 'team_color', tm.color,
          'sold_price', l.sold_price, 'status', l.status, 'photo_url', l.photo_url)
        order by t.starts_on desc nulls last, t.created_at desc)
      from linked l
      join public.tournaments t on t.id = l.tournament_id
      left join public.teams tm on tm.id = l.team_id), '[]'::jsonb),
    'stats', coalesce((
      select jsonb_agg(to_jsonb(s) || jsonb_build_object('match_no', m.match_no, 'round_name', m.round_name,
          'scheduled_at', m.scheduled_at, 'result_text', m.result_text, 'winner_team_id', m.winner_team_id,
          'opponent', (select o.name from public.teams o
                        where o.id = case when s.team_id = m.team_a_id then m.team_b_id else m.team_a_id end))
        order by m.scheduled_at desc nulls last, m.match_no desc)
      from public.player_match_stats s
      join linked l on l.id = s.player_id
      join public.matches m on m.id = s.match_id), '[]'::jsonb)
  ) end;
$$;

revoke all on function public.player_career(uuid) from public;
grant execute on function public.player_career(uuid) to anon, authenticated;

commit;

-- 020: player logins (additive). Approved players get a one-time link from the organiser on WhatsApp,
-- set a password, and log in with their mobile number to see their own stats ("My CricMitra").
-- A player account can never organise: profiles.role = 'player', which every organiser rule already excludes.
begin;

-- 1. A third kind of account. New sign-ups that are not owners or players stay organisers, exactly as before.
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check check (role in ('organiser', 'owner', 'player'));

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, role, full_name)
  values (
    new.id,
    case new.raw_app_meta_data->>'role' when 'owner' then 'owner' when 'player' then 'player' else 'organiser' end,
    new.raw_user_meta_data->>'full_name'
  )
  on conflict (id) do nothing;
  return new;
end $$;

-- Supabase sets app_metadata just after the insert, so keep the profile in sync on update too
create or replace function public.handle_user_role_change() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.raw_app_meta_data->>'role' in ('owner', 'player') then
    update public.profiles set role = new.raw_app_meta_data->>'role'
     where id = new.id and role <> new.raw_app_meta_data->>'role';
  end if;
  return new;
end $$;

-- the organiser rule for creating tournaments also refuses player accounts by their token
drop policy if exists "organisers create tournaments" on public.tournaments;
create policy "organisers create tournaments" on public.tournaments for insert to authenticated
  with check (organiser_id = auth.uid()
              and coalesce(auth.jwt()->'app_metadata'->>'role', '') not in ('owner', 'player')
              and exists (select 1 from public.profiles where id = auth.uid() and role = 'organiser')
              and public.account_active(auth.uid()));

-- 2. One player login per mobile number. Private: only reachable through the functions below and the server.
create table if not exists public.player_accounts (
  user_id uuid primary key references auth.users on delete cascade,
  mobile text not null unique, -- mobile_key() form, 10 digits
  first_name text not null, -- lower case; matched with the mobile number like the public profile
  created_at timestamptz not null default now()
);
alter table public.player_accounts enable row level security;
revoke all on public.player_accounts from anon, authenticated;

-- 3. One-time links the organiser sends on WhatsApp (valid 7 days)
create table if not exists public.player_invites (
  token uuid primary key default gen_random_uuid(),
  player_id uuid not null references public.players on delete cascade,
  created_by uuid not null,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '7 days',
  used_at timestamptz
);
create index if not exists player_invites_player_idx on public.player_invites (player_id);
alter table public.player_invites enable row level security;
revoke all on public.player_invites from anon, authenticated;

-- Organiser: make a login link for an approved player who has a mobile number
create or replace function public.player_invite(p_player uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  p public.players%rowtype;
  v_mobile text;
  v_token uuid;
begin
  select * into p from public.players where id = p_player;
  if not found or not public.is_organiser(p.tournament_id) then raise exception 'Player not found'; end if;
  if not public.tournament_active(p.tournament_id) then raise exception 'This tournament is paused'; end if;
  if p.status = 'pending' then raise exception 'Approve the player first'; end if;
  select public.mobile_key(phone) into v_mobile from public.player_contacts where player_id = p.id;
  if v_mobile is null then raise exception 'Add the player''s mobile number first'; end if;
  insert into public.player_invites (player_id, created_by) values (p.id, auth.uid()) returning token into v_token;
  return v_token;
end $$;
revoke all on function public.player_invite(uuid) from public;
grant execute on function public.player_invite(uuid) to authenticated;

-- Logged-in player: their career (same data as the public profile) plus their teams' next matches
create or replace function public.my_player_career() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  acc public.player_accounts%rowtype;
  v_player uuid;
  v_career jsonb;
begin
  select * into acc from public.player_accounts where user_id = auth.uid();
  if not found then return null; end if;
  select p.id into v_player
    from public.players p
    join public.player_contacts c on c.player_id = p.id
    join public.tournaments t on t.id = p.tournament_id
   where public.mobile_key(c.phone) = acc.mobile
     and lower(split_part(trim(p.name), ' ', 1)) = acc.first_name
     and p.status <> 'pending' and public.tournament_active(p.tournament_id)
   order by t.starts_on desc nulls last, t.created_at desc
   limit 1;
  if v_player is null then return null; end if;
  v_career := public.player_career(v_player);
  return v_career || jsonb_build_object('upcoming', coalesce((
    select jsonb_agg(to_jsonb(x) order by x.live desc, x.scheduled_at nulls last, x.match_no)
    from (
      select m.id as match_id, t.name as tournament, m.match_no, m.round_name, m.scheduled_at, m.venue, m.status,
             m.status = 'live' as live, a.name as team_a, b.name as team_b
      from public.matches m
      join public.tournaments t on t.id = m.tournament_id
      left join public.teams a on a.id = m.team_a_id
      left join public.teams b on b.id = m.team_b_id
      where m.status in ('scheduled', 'live')
        and (m.team_a_id in (select (e->>'team_id')::uuid from jsonb_array_elements(v_career->'entries') e where e->>'team_id' is not null)
          or m.team_b_id in (select (e->>'team_id')::uuid from jsonb_array_elements(v_career->'entries') e where e->>'team_id' is not null))
      order by m.status = 'live' desc, m.scheduled_at nulls last, m.match_no
      limit 10) x), '[]'::jsonb));
end $$;
revoke all on function public.my_player_career() from public;
grant execute on function public.my_player_career() to authenticated;

commit;

-- 021: organiser can restart one match (additive). The toss, every ball and the result are removed and the
-- match goes back to "not started"; the playing XIs are kept. Later knockout matches that took a team from
-- this result are emptied again, unless one of them has already started (then nothing changes).
begin;

create or replace function public.restart_match(p_match uuid) returns void
language plpgsql security definer set search_path = public as $$
declare
  m public.matches%rowtype;
  blocker integer;
begin
  select * into m from public.matches where id = p_match for update;
  if not found or not public.is_organiser(m.tournament_id) then raise exception 'Match not found'; end if;
  if not public.tournament_active(m.tournament_id) then raise exception 'This tournament is paused'; end if;

  -- a later match already playing with this match's winner / loser
  select d.match_no into blocker from public.matches d
   where d.tournament_id = m.tournament_id and d.id <> m.id and d.status <> 'scheduled'
     and ((d.a_source->>'type' in ('winner', 'loser') and (d.a_source->>'match')::integer = m.match_no)
       or (d.b_source->>'type' in ('winner', 'loser') and (d.b_source->>'match')::integer = m.match_no))
   order by d.match_no limit 1;
  -- or a knockout already playing with a team taken from this league / group table
  if blocker is null and m.stage in ('league', 'group') and m.match_type <> 'test' then
    select d.match_no into blocker from public.matches d
     where d.tournament_id = m.tournament_id and d.status <> 'scheduled'
       and ((d.a_source->>'type' = 'standing' and (d.a_source->>'group') is not distinct from m.group_name)
         or (d.b_source->>'type' = 'standing' and (d.b_source->>'group') is not distinct from m.group_name))
     order by d.match_no limit 1;
  end if;
  if blocker is not null then
    raise exception 'Match % has already started with a team from this result. Restart match % first', blocker, blocker;
  end if;

  delete from public.match_events where match_id = m.id;
  delete from public.scoring_actions where match_id = m.id;
  delete from public.player_match_stats where match_id = m.id;
  update public.matches set
    status = 'scheduled', live_score = null, innings = null, outcome = null, winner_team_id = null, batting_first = null,
    a_runs = null, a_wickets = null, a_balls = null, b_runs = null, b_wickets = null, b_balls = null, result_text = null
   where id = m.id;
  -- later knockout slots filled from this result go back to "winner of match N"
  update public.matches d set team_a_id = null
   where d.tournament_id = m.tournament_id and d.a_source->>'type' in ('winner', 'loser') and (d.a_source->>'match')::integer = m.match_no;
  update public.matches d set team_b_id = null
   where d.tournament_id = m.tournament_id and d.b_source->>'type' in ('winner', 'loser') and (d.b_source->>'match')::integer = m.match_no;
end $$;

revoke all on function public.restart_match(uuid) from public;
grant execute on function public.restart_match(uuid) to authenticated;

commit;

-- 022: auction rounds (additive). The organiser can limit the auction to some player categories
-- (e.g. "A", "Icon") and/or some playing roles (Batsman, Bowler, ...). Random picks and the automatic
-- "up next" only come from that round. Empty / null = everyone, which is how every tournament stays
-- until the organiser picks a round. No rows are deleted or rewritten; two nullable columns are added.
begin;

alter table public.auction_state add column if not exists pool_categories text[];
alter table public.auction_state add column if not exists pool_roles text[];

-- Does a player belong to the current round? Case and spaces don't matter.
create or replace function public.in_auction_pool(p_category text, p_role text, p_categories text[], p_roles text[])
returns boolean language sql immutable set search_path = public as $$
  select (coalesce(cardinality(p_categories), 0) = 0
          or lower(btrim(coalesce(p_category, ''))) in (select lower(btrim(x)) from unnest(p_categories) x))
     and (coalesce(cardinality(p_roles), 0) = 0
          or lower(btrim(coalesce(p_role, ''))) in (select lower(btrim(x)) from unnest(p_roles) x));
$$;
revoke execute on function public.in_auction_pool(text, text, text[], text[]) from public, anon, authenticated;

-- Internal: a random player still waiting in the pool (and in the current round), never the one on stage
create or replace function public.pick_next_player(p_tournament uuid, p_exclude uuid)
returns uuid language sql volatile security definer set search_path = public as $$
  select p.id from public.players p
    left join public.auction_state s on s.tournament_id = p.tournament_id
   where p.tournament_id = p_tournament and p.status = 'available' and p.id is distinct from p_exclude
     and public.in_auction_pool(p.category, p.role, s.pool_categories, s.pool_roles)
   order by random() limit 1;
$$;
revoke execute on function public.pick_next_player(uuid, uuid) from public, anon, authenticated;

-- Organiser picks the round. The "up next" player is re-picked if they are not in the new round.
create or replace function public.set_auction_pool(p_tournament uuid, p_categories text[], p_roles text[])
returns void language plpgsql security definer set search_path = public as $$
declare
  st public.auction_state%rowtype;
  v_categories text[];
  v_roles text[];
begin
  if not public.is_organiser(p_tournament) then raise exception 'Only the organiser can do this'; end if;
  if not public.tournament_active(p_tournament) then raise exception 'This tournament is paused'; end if;
  select array_agg(distinct left(btrim(x), 60)) into v_categories from unnest(p_categories) x where btrim(coalesce(x, '')) <> '';
  select array_agg(distinct left(btrim(x), 60)) into v_roles from unnest(p_roles) x where btrim(coalesce(x, '')) <> '';
  if coalesce(cardinality(v_categories), 0) > 50 or coalesce(cardinality(v_roles), 0) > 20 then raise exception 'Too many choices'; end if;

  select * into st from public.auction_state where tournament_id = p_tournament for update;
  if not found then raise exception 'Tournament not found'; end if;
  update public.auction_state set pool_categories = v_categories, pool_roles = v_roles
   where tournament_id = p_tournament;
  -- updated_at stays: it times the pause after SOLD / UNSOLD
  if not exists (select 1 from public.players p
                  where p.id = st.next_player_id and p.status = 'available' and p.id is distinct from st.player_id
                    and public.in_auction_pool(p.category, p.role, v_categories, v_roles)) then
    update public.auction_state set next_player_id = public.pick_next_player(p_tournament, st.player_id)
     where tournament_id = p_tournament;
  end if;
end $$;
revoke execute on function public.set_auction_pool(uuid, text[], text[]) from public, anon;
grant execute on function public.set_auction_pool(uuid, text[], text[]) to authenticated;

commit;

-- 023: players choose their category when they register (additive). Same as 011's register_player, plus
-- category: only the 4 standard categories are stored (any spelling/case is mapped to the standard name);
-- anything else, or nothing, is stored as no category, so older forms (e.g. Google Form) keep working.
-- No table is changed and no row is touched; only this function is replaced.
begin;

create or replace function public.register_player(p_token uuid, p_player jsonb, p_source text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare t public.tournaments%rowtype; v_id uuid; mobile text; v_category text;
begin
  select * into t from public.tournaments where registration_token = p_token for share;
  if not found then raise exception 'Invalid registration link'; end if;
  if not t.registration_open or not public.tournament_active(t.id) then raise exception 'Registration is closed'; end if;
  mobile := public.mobile_key(p_player->>'phone');
  if mobile is null then raise exception 'Invalid Indian mobile number'; end if;
  if length(trim(coalesce(p_player->>'name',''))) not between 1 and 80 then raise exception 'Invalid player name'; end if;
  select c into v_category from unnest(array['Special player','Local player','Ranji player','Under 19 player']) c
   where lower(c) = lower(btrim(coalesce(p_player->>'category', '')));
  -- The unique contact index arbitrates concurrent requests. This block rolls BOTH inserts back.
  begin
    insert into public.players(tournament_id,name,role,batting_style,bowling_style,age,city,photo_url,category,base_price,status,source)
    values(t.id,trim(p_player->>'name'),p_player->>'role',p_player->>'batting_style',p_player->>'bowling_style',
      (p_player->>'age')::integer,p_player->>'city',p_player->>'photo_url',v_category,t.base_price,'pending',p_source)
    returning id into v_id;
    insert into public.player_contacts values(v_id,t.id,'+91' || mobile);
  exception when unique_violation then
    if exists(select 1 from public.player_contacts where tournament_id=t.id and public.mobile_key(phone)=mobile) then
      return jsonb_build_object('duplicate',true);
    end if;
    raise;
  end;
  return jsonb_build_object('id',v_id,'duplicate',false);
end $$;
revoke all on function public.register_player(uuid,jsonb,text) from public, anon, authenticated;
grant execute on function public.register_player(uuid,jsonb,text) to service_role;

commit;

-- 024: new list of categories players can choose when they register (additive; replaces 023's list).
-- Same register_player as 023. Players pick one of: Local, Outside, Under 19, Ranji / State, Amateur, Professional.
-- "Special player" is set by the organiser only. Only these 6 are stored (case does not matter);
-- anything else, or nothing, is stored as no category, so older forms (e.g. Google Form) keep working.
-- No table is changed and no row is touched; only this function is replaced.
begin;

create or replace function public.register_player(p_token uuid, p_player jsonb, p_source text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare t public.tournaments%rowtype; v_id uuid; mobile text; v_category text;
begin
  select * into t from public.tournaments where registration_token = p_token for share;
  if not found then raise exception 'Invalid registration link'; end if;
  if not t.registration_open or not public.tournament_active(t.id) then raise exception 'Registration is closed'; end if;
  mobile := public.mobile_key(p_player->>'phone');
  if mobile is null then raise exception 'Invalid Indian mobile number'; end if;
  if length(trim(coalesce(p_player->>'name',''))) not between 1 and 80 then raise exception 'Invalid player name'; end if;
  select c into v_category from unnest(array['Local player','Outside player','Under 19 player','Ranji / State player','Amateur player','Professional player']) c
   where lower(c) = lower(btrim(coalesce(p_player->>'category', '')));
  -- The unique contact index arbitrates concurrent requests. This block rolls BOTH inserts back.
  begin
    insert into public.players(tournament_id,name,role,batting_style,bowling_style,age,city,photo_url,category,base_price,status,source)
    values(t.id,trim(p_player->>'name'),p_player->>'role',p_player->>'batting_style',p_player->>'bowling_style',
      (p_player->>'age')::integer,p_player->>'city',p_player->>'photo_url',v_category,t.base_price,'pending',p_source)
    returning id into v_id;
    insert into public.player_contacts values(v_id,t.id,'+91' || mobile);
  exception when unique_violation then
    if exists(select 1 from public.player_contacts where tournament_id=t.id and public.mobile_key(phone)=mobile) then
      return jsonb_build_object('duplicate',true);
    end if;
    raise;
  end;
  return jsonb_build_object('id',v_id,'duplicate',false);
end $$;
revoke all on function public.register_player(uuid,jsonb,text) from public, anon, authenticated;
grant execute on function public.register_player(uuid,jsonb,text) to service_role;

commit;

-- 026: site visit counter for the admin Tracker tab (additive: two new tables and one function; no existing row
-- or function is changed). Each browser gets a random id kept in its own storage; one row per browser per day
-- (India time) says how many pages it opened and, if signed in, which account it was. Page counts are kept per
-- page *type* (ids in links are replaced by [id] in the browser), so private links are never stored.
-- Nobody can read these tables through the site API; only the admin stats route (service role) reads them.
begin;

create table if not exists public.site_visits (
  day date not null,
  visitor_id uuid not null,
  user_id uuid references auth.users on delete set null,
  first_page text,
  pages integer not null default 1,
  device text check (device in ('mobile', 'desktop')),
  referrer text,
  first_seen timestamptz not null default now(),
  last_seen timestamptz not null default now(),
  primary key (day, visitor_id)
);
create index if not exists site_visits_user_idx on public.site_visits (user_id, day) where user_id is not null;

create table if not exists public.page_views_daily (
  day date not null,
  page text not null,
  views integer not null default 0,
  primary key (day, page)
);

alter table public.site_visits enable row level security;
alter table public.page_views_daily enable row level security;
revoke all on public.site_visits, public.page_views_daily from anon, authenticated;

-- Called by every browser on each page change. Bad input is cut down, never an error; counts are capped so a
-- misbehaving client can't blow them up.
create or replace function public.track_visit(p_visitor uuid, p_page text, p_device text default null, p_referrer text default null)
returns void
language plpgsql security definer set search_path = public as $$
declare
  d date := (now() at time zone 'Asia/Kolkata')::date;
  pg text := lower(coalesce(p_page, ''));
  ref text := lower(nullif(trim(coalesce(p_referrer, '')), ''));
begin
  if p_visitor is null then return; end if;
  if pg !~ '^/[a-z0-9/_.\[\]-]{0,79}$' then pg := 'other'; end if;
  if ref is not null and ref !~ '^[a-z0-9.-]{1,80}$' then ref := null; end if;

  insert into public.site_visits as v (day, visitor_id, user_id, first_page, device, referrer)
  values (d, p_visitor, auth.uid(), pg, case when p_device in ('mobile', 'desktop') then p_device end, ref)
  on conflict (day, visitor_id) do update
    set pages = least(v.pages + 1, 100000),
        last_seen = now(),
        user_id = coalesce(auth.uid(), v.user_id),
        referrer = coalesce(v.referrer, excluded.referrer);

  -- at most 300 different page types a day; anything beyond counts as 'other'
  if not exists (select 1 from public.page_views_daily where day = d and page = pg)
     and (select count(*) from public.page_views_daily where day = d) >= 300 then
    pg := 'other';
  end if;
  insert into public.page_views_daily as p (day, page, views) values (d, pg, 1)
  on conflict (day, page) do update set views = least(p.views + 1, 100000000);
end $$;

revoke all on function public.track_visit(uuid, text, text, text) from public;
grant execute on function public.track_visit(uuid, text, text, text) to anon, authenticated;

commit;
