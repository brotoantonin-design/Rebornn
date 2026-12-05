-- =========================================================
-- Evo : sauvegarde en ligne, amis et classement
-- À coller une seule fois dans Supabase > SQL Editor, puis Run
-- =========================================================

-- 1) Profils publics (pseudo + stats affichées aux amis)
create table if not exists public.profiles (
  id            uuid primary key references auth.users(id) on delete cascade,
  pseudo        text not null check (pseudo ~ '^[A-Za-z0-9_.-]{3,20}$'),
  level         int  not null default 1,
  xp            int  not null default 0,
  title         text,
  sessions      int  not null default 0,
  week_sessions int  not null default 0,
  streak        int  not null default 0,
  records       int  not null default 0,
  stats         jsonb not null default '{}'::jsonb,
  updated_at    timestamptz not null default now()
);
create unique index if not exists profiles_pseudo_unique on public.profiles (lower(pseudo));

-- 2) Sauvegarde complète de l'appli (privée)
create table if not exists public.saves (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  data       jsonb not null,
  updated_at timestamptz not null default now()
);

-- 3) Amitiés (demande puis acceptation)
create table if not exists public.friendships (
  requester  uuid not null references auth.users(id) on delete cascade,
  addressee  uuid not null references auth.users(id) on delete cascade,
  status     text not null default 'pending' check (status in ('pending','accepted')),
  created_at timestamptz not null default now(),
  primary key (requester, addressee),
  check (requester <> addressee)
);

-- Lien entre deux personnes (demande en cours ou amis)
create or replace function public.evo_linked(a uuid, b uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.friendships f
    where (f.requester = a and f.addressee = b) or (f.requester = b and f.addressee = a)
  );
$$;

-- 4) Sécurité : chacun ne voit et ne modifie que ce qui le concerne
alter table public.profiles    enable row level security;
alter table public.saves       enable row level security;
alter table public.friendships enable row level security;

drop policy if exists "profil: lecture soi et amis" on public.profiles;
create policy "profil: lecture soi et amis" on public.profiles for select to authenticated
  using (id = (select auth.uid()) or public.evo_linked((select auth.uid()), id));
drop policy if exists "profil: création" on public.profiles;
create policy "profil: création" on public.profiles for insert to authenticated
  with check (id = (select auth.uid()));
drop policy if exists "profil: modification" on public.profiles;
create policy "profil: modification" on public.profiles for update to authenticated
  using (id = (select auth.uid())) with check (id = (select auth.uid()));

drop policy if exists "sauvegarde: propriétaire" on public.saves;
create policy "sauvegarde: propriétaire" on public.saves for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

drop policy if exists "amis: lecture" on public.friendships;
create policy "amis: lecture" on public.friendships for select to authenticated
  using ((select auth.uid()) in (requester, addressee));
drop policy if exists "amis: demande" on public.friendships;
create policy "amis: demande" on public.friendships for insert to authenticated
  with check (requester = (select auth.uid()) and status = 'pending');
drop policy if exists "amis: accepter" on public.friendships;
create policy "amis: accepter" on public.friendships for update to authenticated
  using (addressee = (select auth.uid())) with check (addressee = (select auth.uid()) and status = 'accepted');
drop policy if exists "amis: retirer" on public.friendships;
create policy "amis: retirer" on public.friendships for delete to authenticated
  using ((select auth.uid()) in (requester, addressee));

-- 5) Rechercher quelqu'un par son pseudo exact (sans exposer tous les profils)
create or replace function public.evo_find_user(p text)
returns table (id uuid, pseudo text, level int)
language sql stable security definer set search_path = public as $$
  select pr.id, pr.pseudo, pr.level from public.profiles pr
  where lower(pr.pseudo) = lower(trim(p)) limit 1;
$$;
revoke all on function public.evo_find_user(text) from public, anon;
grant execute on function public.evo_find_user(text) to authenticated;
revoke all on function public.evo_linked(uuid, uuid) from public, anon;
grant execute on function public.evo_linked(uuid, uuid) to authenticated;

-- 6) Vérifier qu'un pseudo est libre avant l'inscription
create or replace function public.evo_pseudo_free(p text)
returns boolean language sql stable security definer set search_path = public as $$
  select not exists (select 1 from public.profiles where lower(pseudo) = lower(trim(p)));
$$;
grant execute on function public.evo_pseudo_free(text) to anon, authenticated;

-- 7) Duel entre amis (ajout du 3 déc.)
alter table public.profiles add column if not exists stats jsonb not null default '{}'::jsonb;
