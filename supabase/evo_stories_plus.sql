-- =========================================================
-- Evo : stories « À la une » et « Amis proches ».
-- À coller dans Supabase > SQL Editor, puis Run. Se relance sans danger.
-- Nécessite evo_social.sql déjà exécuté.
-- =========================================================

-- 1) Deux colonnes sur les stories
alter table public.soc_stories add column if not exists pinned boolean not null default false;  -- gardée « À la une » sur le profil
alter table public.soc_stories add column if not exists close  boolean not null default false;  -- visible seulement par les amis proches

-- 2) Liste d'amis proches (chacun gère la sienne, personne d'autre ne la voit)
create table if not exists public.soc_close (
  owner      uuid not null default auth.uid() references auth.users(id) on delete cascade,
  friend     uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (owner, friend),
  check (owner <> friend)
);
alter table public.soc_close enable row level security;
drop policy if exists "amis proches: lecture" on public.soc_close;
create policy "amis proches: lecture" on public.soc_close for select to authenticated using (owner = (select auth.uid()));
drop policy if exists "amis proches: ajout" on public.soc_close;
create policy "amis proches: ajout" on public.soc_close for insert to authenticated with check (owner = (select auth.uid()));
drop policy if exists "amis proches: retrait" on public.soc_close;
create policy "amis proches: retrait" on public.soc_close for delete to authenticated using (owner = (select auth.uid()));
grant select, insert, delete on public.soc_close to authenticated;
revoke all on public.soc_close from anon;

create or replace function public.evo_close_ok(v uuid, o uuid, c boolean)
returns boolean language sql stable security definer set search_path = public as $$
  select not c or v = o or exists (select 1 from public.soc_close x where x.owner = o and x.friend = v);
$$;

-- 3) Lecture : une story « amis proches » n'est visible que par eux ; une story à la une reste après 24 h
drop policy if exists "stories: lecture" on public.soc_stories;
create policy "stories: lecture" on public.soc_stories for select to authenticated
  using (user_id = (select auth.uid())
         or ((expires_at > now() or pinned) and public.evo_can_see((select auth.uid()), user_id)
             and public.evo_close_ok((select auth.uid()), user_id, close))
         or public.evo_is_admin());

-- 4) Stories en cours (moi + mes abonnements), avec les nouvelles colonnes
drop function if exists public.evo_soc_stories();
create function public.evo_soc_stories()
returns table (id uuid, user_id uuid, pseudo text, ph text, img text, txt text, bg int, created_at timestamptz, seen boolean, pinned boolean, close boolean)
language sql stable security definer set search_path = public as $$
  select s.id, s.user_id, pr.pseudo, coalesce(pr.stats->>'ph', ''), s.img, s.txt, s.bg, s.created_at,
         exists (select 1 from public.soc_story_views v where v.story_id = s.id and v.viewer = (select auth.uid())),
         s.pinned, s.close
  from public.soc_stories s join public.profiles pr on pr.id = s.user_id
  where s.expires_at > now()
    and public.evo_can_see((select auth.uid()), s.user_id)
    and public.evo_close_ok((select auth.uid()), s.user_id, s.close)
    and (s.user_id = (select auth.uid())
         or exists (select 1 from public.soc_follows f where f.follower = (select auth.uid()) and f.followee = s.user_id and f.status = 'accepted'))
  order by s.created_at asc limit 300;
$$;

-- 5) Stories à la une d'un profil
create or replace function public.evo_soc_highlights(p uuid)
returns table (id uuid, user_id uuid, pseudo text, ph text, img text, txt text, bg int, created_at timestamptz, seen boolean, pinned boolean, close boolean)
language sql stable security definer set search_path = public as $$
  select s.id, s.user_id, pr.pseudo, coalesce(pr.stats->>'ph', ''), s.img, s.txt, s.bg, s.created_at, true, s.pinned, s.close
  from public.soc_stories s join public.profiles pr on pr.id = s.user_id
  where s.user_id = p and s.pinned
    and public.evo_can_see((select auth.uid()), p)
    and public.evo_close_ok((select auth.uid()), p, s.close)
  order by s.created_at desc limit 30;
$$;

-- 6) Mettre / retirer une de mes stories à la une (30 au maximum)
create or replace function public.evo_soc_pin(s uuid, on_ boolean)
returns void language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'Connexion requise'; end if;
  if on_ and (select count(*) from public.soc_stories where user_id = me and pinned) >= 30 then raise exception 'pin_full'; end if;
  update public.soc_stories set pinned = on_ where id = s and user_id = me;
end;
$$;

-- 7) Ma liste d'amis proches (avec pseudo et photo)
create or replace function public.evo_soc_close_list()
returns table (id uuid, pseudo text, level int, ph text)
language sql stable security definer set search_path = public as $$
  select pr.id, pr.pseudo, pr.level, coalesce(pr.stats->>'ph', '')
  from public.soc_close c join public.profiles pr on pr.id = c.friend
  where c.owner = (select auth.uid())
  order by pr.pseudo;
$$;

do $$ declare f text; begin
  foreach f in array array['evo_close_ok(uuid,uuid,boolean)','evo_soc_stories()','evo_soc_highlights(uuid)','evo_soc_pin(uuid,boolean)','evo_soc_close_list()'] loop
    execute 'revoke all on function public.' || f || ' from public, anon';
    execute 'grant execute on function public.' || f || ' to authenticated';
  end loop;
end $$;
