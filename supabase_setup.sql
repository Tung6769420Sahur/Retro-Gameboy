-- Pixel Handheld / FC 09 – Server-Setup für Supabase
-- Einfügen im Supabase-Dashboard: SQL Editor -> New query -> alles einfügen -> Run

-- 1) Tabellen
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text not null check (username ~ '^[A-Za-z0-9_.-]{3,16}$'),
  is_admin boolean not null default false,
  created_at timestamptz not null default now()
);
create unique index if not exists profiles_username_lower on public.profiles (lower(username));

create table if not exists public.highscores (
  user_id uuid not null references public.profiles(id) on delete cascade,
  game text not null check (game in ('dk','pl','te','tt','sn','pm','bb','po','zb','fb')),
  score integer not null check (score between 0 and 10000000),
  updated_at timestamptz not null default now(),
  primary key (user_id, game)
);
create index if not exists highscores_game_score on public.highscores (game, score desc);

-- 2) Sicherheit (Row Level Security): lesen darf jeder, schreiben nur über die Funktionen unten
alter table public.profiles enable row level security;
alter table public.highscores enable row level security;
drop policy if exists "profiles lesen" on public.profiles;
drop policy if exists "highscores lesen" on public.highscores;
create policy "profiles lesen" on public.profiles for select using (true);
create policy "highscores lesen" on public.highscores for select using (true);

-- 3) Profil automatisch bei der Registrierung anlegen
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, username)
  values (new.id, coalesce(new.raw_user_meta_data->>'name', split_part(new.email, '@', 1)));
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- 4) Highscore eintragen (nur eingeloggt, behält immer den besseren Wert)
create or replace function public.submit_score(p_game text, p_score integer) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'nicht angemeldet'; end if;
  if p_score < 0 or p_score > 10000000 then raise exception 'ungültiger Score'; end if;
  insert into public.highscores (user_id, game, score) values (auth.uid(), p_game, p_score)
  on conflict (user_id, game) do update
    set score = excluded.score, updated_at = now()
    where excluded.score > public.highscores.score;
end $$;
revoke all on function public.submit_score(text, integer) from public, anon;
grant execute on function public.submit_score(text, integer) to authenticated;

-- 5) Rangliste (öffentlich lesbar)
create or replace view public.leaderboard as
  select h.game, p.username, h.score, h.updated_at
  from public.highscores h join public.profiles p on p.id = h.user_id;
grant select on public.leaderboard to anon, authenticated;

-- 6) Admin-Funktionen (nur für Profile mit is_admin = true)
create or replace function public.is_admin() returns boolean
language sql security definer stable set search_path = public as $$
  select coalesce((select is_admin from public.profiles where id = auth.uid()), false)
$$;

create or replace function public.admin_reset_scores(p_name text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'keine Berechtigung'; end if;
  delete from public.highscores
   where user_id = (select id from public.profiles where lower(username) = lower(p_name));
end $$;

create or replace function public.admin_delete_user(p_name text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'keine Berechtigung'; end if;
  if lower(p_name) = 'benjamin' then raise exception 'Admin kann nicht gelöscht werden'; end if;
  delete from auth.users where id = (select id from public.profiles where lower(username) = lower(p_name));
end $$;

revoke all on function public.is_admin() from public, anon;
revoke all on function public.admin_reset_scores(text) from public, anon;
revoke all on function public.admin_delete_user(text) from public, anon;
grant execute on function public.is_admin() to authenticated;
grant execute on function public.admin_reset_scores(text) to authenticated;
grant execute on function public.admin_delete_user(text) to authenticated;

-- 7) NACH deiner ersten Registrierung im Spiel als "benjamin" einmal ausführen:
-- update public.profiles set is_admin = true where lower(username) = 'benjamin';

-- 8) Cloud-Spielstand (Skins, Erfolge, Münzen) – damit alles auf jedem Gerät da ist
create table if not exists public.saves (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  data jsonb not null,
  updated_at timestamptz not null default now()
);
alter table public.saves enable row level security;
drop policy if exists "eigenen save lesen" on public.saves;
create policy "eigenen save lesen" on public.saves for select using (user_id = auth.uid());
create or replace function public.put_save(p_data jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'nicht angemeldet'; end if;
  if pg_column_size(p_data) > 200000 then raise exception 'zu groß'; end if;
  insert into public.saves (user_id, data) values (auth.uid(), p_data)
  on conflict (user_id) do update set data = excluded.data, updated_at = now();
end $$;
revoke all on function public.put_save(jsonb) from public, anon;
grant execute on function public.put_save(jsonb) to authenticated;

-- 9) Online-Duelle (asynchron: du spielst gegen den Score eines anderen Spielers)
create table if not exists public.duels (
  id uuid primary key default gen_random_uuid(),
  game text not null check (game in ('dk','pl','te','tt','sn','pm','bb','po','zb','fb')),
  p1 uuid not null references public.profiles(id) on delete cascade,
  p1_name text not null,
  p1_score integer not null check (p1_score between 0 and 10000000),
  p2 uuid references public.profiles(id) on delete cascade,
  p2_name text,
  p2_score integer check (p2_score between 0 and 10000000),
  created_at timestamptz not null default now(),
  finished_at timestamptz
);
create index if not exists duels_open on public.duels (game, created_at) where p2 is null;
alter table public.duels enable row level security;
drop policy if exists "eigene duelle lesen" on public.duels;
create policy "eigene duelle lesen" on public.duels for select using (p1 = auth.uid() or p2 = auth.uid());

create or replace function public.duel_post(p_game text, p_score integer) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'nicht angemeldet'; end if;
  if p_score < 0 or p_score > 10000000 then raise exception 'ungültiger Score'; end if;
  insert into public.duels (game, p1, p1_name, p1_score)
  values (p_game, auth.uid(), (select username from public.profiles where id = auth.uid()), p_score);
end $$;

create or replace function public.duel_join(p_game text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d public.duels; me text;
begin
  if auth.uid() is null then raise exception 'nicht angemeldet'; end if;
  select * into d from public.duels
   where game = p_game and p2 is null and p1 <> auth.uid() and created_at > now() - interval '7 days'
   order by created_at limit 1 for update skip locked;
  if not found then return null; end if;
  select username into me from public.profiles where id = auth.uid();
  update public.duels set p2 = auth.uid(), p2_name = me where id = d.id;
  return jsonb_build_object('id', d.id, 'opp', d.p1_name, 'opp_score', d.p1_score);
end $$;

create or replace function public.duel_finish(p_id uuid, p_score integer) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d public.duels;
begin
  if auth.uid() is null then raise exception 'nicht angemeldet'; end if;
  if p_score < 0 or p_score > 10000000 then raise exception 'ungültiger Score'; end if;
  update public.duels set p2_score = p_score, finished_at = now()
   where id = p_id and p2 = auth.uid() and p2_score is null returning * into d;
  if not found then raise exception 'Duell nicht gefunden'; end if;
  return jsonb_build_object('opp', d.p1_name, 'opp_score', d.p1_score);
end $$;

revoke all on function public.duel_post(text, integer) from public, anon;
revoke all on function public.duel_join(text) from public, anon;
revoke all on function public.duel_finish(uuid, integer) from public, anon;
grant execute on function public.duel_post(text, integer) to authenticated;
grant execute on function public.duel_join(text) to authenticated;
grant execute on function public.duel_finish(uuid, integer) to authenticated;
