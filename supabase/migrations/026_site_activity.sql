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
