-- =========================================================
-- Evo Social (étape 1) : profil public, abonnements, publications,
-- likes, stories 24 h, blocage et signalements.
-- À coller dans Supabase > SQL Editor, puis Run.
-- Se relance sans danger. Nécessite evo_supabase.sql et evo_admin.sql déjà exécutés.
-- =========================================================

-- 1) Profil public : bio et compte privé
alter table public.profiles add column if not exists bio text not null default '';
alter table public.profiles add column if not exists is_private boolean not null default false;
do $$ begin
  alter table public.profiles add constraint profiles_bio_len check (char_length(bio) <= 150);
exception when duplicate_object then null; end $$;

-- 2) Tables
create table if not exists public.soc_follows (
  follower   uuid not null references auth.users(id) on delete cascade,
  followee   uuid not null references auth.users(id) on delete cascade,
  status     text not null default 'accepted' check (status in ('pending','accepted')),
  created_at timestamptz not null default now(),
  primary key (follower, followee),
  check (follower <> followee)
);
create index if not exists soc_follows_followee_idx on public.soc_follows (followee, status);

create table if not exists public.soc_blocks (
  blocker    uuid not null references auth.users(id) on delete cascade,
  blocked    uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker, blocked),
  check (blocker <> blocked)
);

create table if not exists public.soc_posts (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  kind       text not null check (kind in ('photo','seance')),
  img        text check (img is null or (img ~ '^[0-9a-f-]{36}/[A-Za-z0-9_-]{8,40}\.jpg$' and split_part(img,'/',1) = user_id::text)),
  caption    text not null default '' check (char_length(caption) <= 500),
  workout    jsonb check (workout is null or pg_column_size(workout) <= 4000),
  created_at timestamptz not null default now(),
  check (img is not null or workout is not null)
);
create index if not exists soc_posts_user_idx on public.soc_posts (user_id, created_at desc);

create table if not exists public.soc_likes (
  post_id    uuid not null references public.soc_posts(id) on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (post_id, user_id)
);

create table if not exists public.soc_stories (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  img        text check (img is null or (img ~ '^[0-9a-f-]{36}/[A-Za-z0-9_-]{8,40}\.jpg$' and split_part(img,'/',1) = user_id::text)),
  txt        text not null default '' check (char_length(txt) <= 200),
  bg         int  not null default 0 check (bg between 0 and 7),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '24 hours',
  check (img is not null or char_length(trim(txt)) > 0)
);
create index if not exists soc_stories_user_idx on public.soc_stories (user_id, expires_at desc);

create table if not exists public.soc_story_views (
  story_id   uuid not null references public.soc_stories(id) on delete cascade,
  viewer     uuid not null default auth.uid() references auth.users(id) on delete cascade,
  seen_at    timestamptz not null default now(),
  primary key (story_id, viewer)
);

create table if not exists public.soc_reports (
  id          bigint generated always as identity primary key,
  reporter    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  target_user uuid not null references auth.users(id) on delete cascade,
  post_id     uuid references public.soc_posts(id) on delete set null,
  story_id    uuid references public.soc_stories(id) on delete set null,
  reason      text not null check (reason in ('inapproprie','harcelement','spam','mineur','autre')),
  note        text not null default '' check (char_length(note) <= 300),
  status      text not null default 'nouveau' check (status in ('nouveau','traite','rejete')),
  created_at  timestamptz not null default now()
);
create index if not exists soc_reports_created_idx on public.soc_reports (created_at desc);
alter table public.soc_follows alter column follower set default auth.uid();
alter table public.soc_blocks  alter column blocker  set default auth.uid();

-- 3) Qui voit quoi
create or replace function public.evo_blocked(a uuid, b uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.soc_blocks
    where (blocker = a and blocked = b) or (blocker = b and blocked = a));
$$;

-- v peut voir le contenu de o : c'est lui-même, ou pas de blocage et (compte public ou abonné accepté)
create or replace function public.evo_can_see(v uuid, o uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select v is not null and o is not null and (v = o or (
    not public.evo_blocked(v, o) and (
      not coalesce((select p.is_private from public.profiles p where p.id = o), false)
      or exists (select 1 from public.soc_follows f where f.follower = v and f.followee = o and f.status = 'accepted')
    )));
$$;

create or replace function public.evo_post_owner(p uuid)
returns uuid language sql stable security definer set search_path = public as $$
  select user_id from public.soc_posts where id = p;
$$;
create or replace function public.evo_story_owner(s uuid)
returns uuid language sql stable security definer set search_path = public as $$
  select user_id from public.soc_stories where id = s;
$$;

-- 4) Règles automatiques
-- Abonnement : accepté tout de suite si le compte est public, en attente s'il est privé ; impossible si blocage
create or replace function public.evo_soc_follow_trg()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if public.evo_blocked(new.follower, new.followee) then
    raise exception 'blocked';
  end if;
  new.status := case when coalesce((select is_private from public.profiles where id = new.followee), false)
                     then 'pending' else 'accepted' end;
  new.created_at := now();
  return new;
end $$;
drop trigger if exists soc_follow_trg on public.soc_follows;
create trigger soc_follow_trg before insert on public.soc_follows
  for each row execute function public.evo_soc_follow_trg();

-- Blocage : supprime les abonnements dans les deux sens
create or replace function public.evo_soc_block_trg()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  delete from public.soc_follows
   where (follower = new.blocker and followee = new.blocked) or (follower = new.blocked and followee = new.blocker);
  return new;
end $$;
drop trigger if exists soc_block_trg on public.soc_blocks;
create trigger soc_block_trg after insert on public.soc_blocks
  for each row execute function public.evo_soc_block_trg();

-- Compte repassé en public : les demandes en attente sont acceptées
create or replace function public.evo_soc_public_trg()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.is_private and not new.is_private then
    update public.soc_follows set status = 'accepted' where followee = new.id and status = 'pending';
  end if;
  return new;
end $$;
drop trigger if exists soc_public_trg on public.profiles;
create trigger soc_public_trg after update of is_private on public.profiles
  for each row execute function public.evo_soc_public_trg();

-- Anti-spam : 15 publications et 30 stories par 24 h au maximum
create or replace function public.evo_soc_rate_trg()
returns trigger language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if tg_table_name = 'soc_posts' then
    select count(*) into n from public.soc_posts where user_id = new.user_id and created_at > now() - interval '24 hours';
    if n >= 15 then raise exception 'rate_limit'; end if;
  else
    select count(*) into n from public.soc_stories where user_id = new.user_id and created_at > now() - interval '24 hours';
    if n >= 30 then raise exception 'rate_limit'; end if;
    new.expires_at := now() + interval '24 hours';
  end if;
  new.created_at := now();
  return new;
end $$;
drop trigger if exists soc_posts_rate on public.soc_posts;
create trigger soc_posts_rate before insert on public.soc_posts for each row execute function public.evo_soc_rate_trg();
drop trigger if exists soc_stories_rate on public.soc_stories;
create trigger soc_stories_rate before insert on public.soc_stories for each row execute function public.evo_soc_rate_trg();

-- 5) Sécurité des tables (RLS)
alter table public.soc_follows     enable row level security;
alter table public.soc_blocks      enable row level security;
alter table public.soc_posts       enable row level security;
alter table public.soc_likes       enable row level security;
alter table public.soc_stories     enable row level security;
alter table public.soc_story_views enable row level security;
alter table public.soc_reports     enable row level security;

drop policy if exists "abos: lecture" on public.soc_follows;
create policy "abos: lecture" on public.soc_follows for select to authenticated
  using ((select auth.uid()) in (follower, followee));
drop policy if exists "abos: suivre" on public.soc_follows;
create policy "abos: suivre" on public.soc_follows for insert to authenticated
  with check (follower = (select auth.uid()));
drop policy if exists "abos: accepter" on public.soc_follows;
create policy "abos: accepter" on public.soc_follows for update to authenticated
  using (followee = (select auth.uid())) with check (followee = (select auth.uid()) and status = 'accepted');
drop policy if exists "abos: retirer" on public.soc_follows;
create policy "abos: retirer" on public.soc_follows for delete to authenticated
  using ((select auth.uid()) in (follower, followee));

drop policy if exists "blocages: soi" on public.soc_blocks;
create policy "blocages: soi" on public.soc_blocks for all to authenticated
  using (blocker = (select auth.uid())) with check (blocker = (select auth.uid()));

drop policy if exists "posts: lecture" on public.soc_posts;
create policy "posts: lecture" on public.soc_posts for select to authenticated
  using (public.evo_can_see((select auth.uid()), user_id) or public.evo_is_admin());
drop policy if exists "posts: création" on public.soc_posts;
create policy "posts: création" on public.soc_posts for insert to authenticated
  with check (user_id = (select auth.uid()));
drop policy if exists "posts: suppression" on public.soc_posts;
create policy "posts: suppression" on public.soc_posts for delete to authenticated
  using (user_id = (select auth.uid()) or public.evo_is_admin());

drop policy if exists "likes: lecture" on public.soc_likes;
create policy "likes: lecture" on public.soc_likes for select to authenticated
  using (public.evo_can_see((select auth.uid()), public.evo_post_owner(post_id)));
drop policy if exists "likes: aimer" on public.soc_likes;
create policy "likes: aimer" on public.soc_likes for insert to authenticated
  with check (user_id = (select auth.uid()) and public.evo_can_see((select auth.uid()), public.evo_post_owner(post_id)));
drop policy if exists "likes: retirer" on public.soc_likes;
create policy "likes: retirer" on public.soc_likes for delete to authenticated
  using (user_id = (select auth.uid()));

drop policy if exists "stories: lecture" on public.soc_stories;
create policy "stories: lecture" on public.soc_stories for select to authenticated
  using (user_id = (select auth.uid())
         or (expires_at > now() and public.evo_can_see((select auth.uid()), user_id))
         or public.evo_is_admin());
drop policy if exists "stories: création" on public.soc_stories;
create policy "stories: création" on public.soc_stories for insert to authenticated
  with check (user_id = (select auth.uid()));
drop policy if exists "stories: suppression" on public.soc_stories;
create policy "stories: suppression" on public.soc_stories for delete to authenticated
  using (user_id = (select auth.uid()) or public.evo_is_admin());

drop policy if exists "vues: lecture" on public.soc_story_views;
create policy "vues: lecture" on public.soc_story_views for select to authenticated
  using (viewer = (select auth.uid()) or public.evo_story_owner(story_id) = (select auth.uid()));
drop policy if exists "vues: marquer" on public.soc_story_views;
create policy "vues: marquer" on public.soc_story_views for insert to authenticated
  with check (viewer = (select auth.uid()) and public.evo_can_see((select auth.uid()), public.evo_story_owner(story_id)));

drop policy if exists "signalements: envoi" on public.soc_reports;
create policy "signalements: envoi" on public.soc_reports for insert to authenticated
  with check (reporter = (select auth.uid()) and status = 'nouveau' and target_user <> reporter);
drop policy if exists "signalements: admin" on public.soc_reports;
create policy "signalements: admin" on public.soc_reports for select to authenticated
  using (public.evo_is_admin());
drop policy if exists "signalements: admin traitement" on public.soc_reports;
create policy "signalements: admin traitement" on public.soc_reports for update to authenticated
  using (public.evo_is_admin()) with check (public.evo_is_admin());

grant select, insert, update, delete on public.soc_follows to authenticated;
grant select, insert, delete on public.soc_blocks, public.soc_posts, public.soc_likes, public.soc_stories to authenticated;
grant select, insert on public.soc_story_views to authenticated;
grant select, insert, update on public.soc_reports to authenticated;
revoke all on public.soc_follows, public.soc_blocks, public.soc_posts, public.soc_likes,
  public.soc_stories, public.soc_story_views, public.soc_reports from anon;

-- 6) Fonctions appelées par l'appli (ne renvoient que ce qui est public)
-- Petite carte d'un utilisateur : pseudo, niveau, photo
create or replace function public.evo_soc_cards(ids uuid[])
returns table (id uuid, pseudo text, level int, ph text)
language sql stable security definer set search_path = public as $$
  select p.id, p.pseudo, p.level, coalesce(p.stats->>'ph', '')
  from public.profiles p
  where p.id = any(ids[1:200]) and not public.evo_blocked((select auth.uid()), p.id);
$$;

-- Recherche par début de pseudo
create or replace function public.evo_soc_search(q text)
returns table (id uuid, pseudo text, level int, ph text)
language sql stable security definer set search_path = public as $$
  select p.id, p.pseudo, p.level, coalesce(p.stats->>'ph', '')
  from public.profiles p
  where char_length(trim(q)) >= 2
    and lower(p.pseudo) like replace(replace(replace(lower(trim(q)), '\', '\\'), '%', '\%'), '_', '\_') || '%'
    and p.id <> (select auth.uid())
    and not public.evo_blocked((select auth.uid()), p.id)
  order by char_length(p.pseudo), p.pseudo
  limit 20;
$$;

-- Profil public complet
create or replace function public.evo_soc_profile(p uuid)
returns json language sql stable security definer set search_path = public as $$
  with me as (select (select auth.uid()) as uid)
  select case when exists (select 1 from public.soc_blocks b, me where b.blocker = p and b.blocked = me.uid) then null else
  json_build_object(
    'id', pr.id, 'pseudo', pr.pseudo, 'level', pr.level, 'title', pr.title,
    'sessions', pr.sessions, 'streak', pr.streak, 'week', pr.week_sessions,
    'ph', coalesce(pr.stats->>'ph', ''), 'bio', pr.bio, 'private', pr.is_private,
    'posts', (select count(*) from public.soc_posts x where x.user_id = pr.id),
    'followers', (select count(*) from public.soc_follows f where f.followee = pr.id and f.status = 'accepted'),
    'following', (select count(*) from public.soc_follows f where f.follower = pr.id and f.status = 'accepted'),
    'me_status', (select f.status from public.soc_follows f where f.follower = me.uid and f.followee = pr.id),
    'follows_me', exists (select 1 from public.soc_follows f where f.follower = pr.id and f.followee = me.uid and f.status = 'accepted'),
    'i_blocked', exists (select 1 from public.soc_blocks b where b.blocker = me.uid and b.blocked = pr.id),
    'can_see', public.evo_can_see(me.uid, pr.id)
  ) end
  from public.profiles pr, me where pr.id = p;
$$;

-- Liste des abonnés / abonnements (si le contenu est visible)
create or replace function public.evo_soc_list(p uuid, k text)
returns table (id uuid, pseudo text, level int, ph text)
language sql stable security definer set search_path = public as $$
  select pr.id, pr.pseudo, pr.level, coalesce(pr.stats->>'ph', '')
  from public.soc_follows f
  join public.profiles pr on pr.id = case when k = 'followers' then f.follower else f.followee end
  where public.evo_can_see((select auth.uid()), p)
    and f.status = 'accepted'
    and (case when k = 'followers' then f.followee else f.follower end) = p
    and not public.evo_blocked((select auth.uid()), pr.id)
  order by f.created_at desc limit 300;
$$;

-- Demandes d'abonnement reçues (compte privé)
create or replace function public.evo_soc_requests()
returns table (id uuid, pseudo text, level int, ph text)
language sql stable security definer set search_path = public as $$
  select pr.id, pr.pseudo, pr.level, coalesce(pr.stats->>'ph', '')
  from public.soc_follows f join public.profiles pr on pr.id = f.follower
  where f.followee = (select auth.uid()) and f.status = 'pending'
  order by f.created_at desc limit 100;
$$;

-- Publications : fil (moi + abonnements) si p est nul, sinon celles d'un profil
create or replace function public.evo_soc_posts(p uuid default null, before timestamptz default null)
returns table (id uuid, user_id uuid, pseudo text, level int, ph text, kind text, img text, caption text,
               workout jsonb, created_at timestamptz, likes bigint, liked boolean)
language sql stable security definer set search_path = public as $$
  select x.id, x.user_id, pr.pseudo, pr.level, coalesce(pr.stats->>'ph', ''), x.kind, x.img, x.caption, x.workout, x.created_at,
         (select count(*) from public.soc_likes l where l.post_id = x.id),
         exists (select 1 from public.soc_likes l where l.post_id = x.id and l.user_id = (select auth.uid()))
  from public.soc_posts x join public.profiles pr on pr.id = x.user_id
  where (before is null or x.created_at < before)
    and public.evo_can_see((select auth.uid()), x.user_id)
    and (case when p is null then
           x.user_id = (select auth.uid())
           or exists (select 1 from public.soc_follows f where f.follower = (select auth.uid()) and f.followee = x.user_id and f.status = 'accepted')
         else x.user_id = p end)
  order by x.created_at desc limit 24;
$$;

-- Stories en cours : moi + mes abonnements
create or replace function public.evo_soc_stories()
returns table (id uuid, user_id uuid, pseudo text, ph text, img text, txt text, bg int, created_at timestamptz, seen boolean)
language sql stable security definer set search_path = public as $$
  select s.id, s.user_id, pr.pseudo, coalesce(pr.stats->>'ph', ''), s.img, s.txt, s.bg, s.created_at,
         exists (select 1 from public.soc_story_views v where v.story_id = s.id and v.viewer = (select auth.uid()))
  from public.soc_stories s join public.profiles pr on pr.id = s.user_id
  where s.expires_at > now()
    and public.evo_can_see((select auth.uid()), s.user_id)
    and (s.user_id = (select auth.uid())
         or exists (select 1 from public.soc_follows f where f.follower = (select auth.uid()) and f.followee = s.user_id and f.status = 'accepted'))
  order by s.created_at asc limit 300;
$$;

-- Qui a vu ma story
create or replace function public.evo_soc_viewers(s uuid)
returns table (id uuid, pseudo text, level int, ph text)
language sql stable security definer set search_path = public as $$
  select pr.id, pr.pseudo, pr.level, coalesce(pr.stats->>'ph', '')
  from public.soc_story_views v join public.profiles pr on pr.id = v.viewer
  where v.story_id = s and public.evo_story_owner(s) = (select auth.uid())
  order by v.seen_at desc limit 500;
$$;

do $$ declare f text; begin
  foreach f in array array['evo_blocked(uuid,uuid)','evo_can_see(uuid,uuid)','evo_post_owner(uuid)','evo_story_owner(uuid)',
    'evo_soc_cards(uuid[])','evo_soc_search(text)','evo_soc_profile(uuid)','evo_soc_list(uuid,text)','evo_soc_requests()',
    'evo_soc_posts(uuid,timestamptz)','evo_soc_stories()','evo_soc_viewers(uuid)'] loop
    execute 'revoke all on function public.' || f || ' from public, anon';
    execute 'grant execute on function public.' || f || ' to authenticated';
  end loop;
end $$;

-- 7) Stockage des photos (dossier privé « evo-social », 600 Ko max par photo)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('evo-social', 'evo-social', false, 614400, array['image/jpeg'])
on conflict (id) do update set public = false, file_size_limit = 614400, allowed_mime_types = array['image/jpeg'];

create or replace function public.evo_soc_path_ok(n text)
returns boolean language sql stable security definer set search_path = public as $$
  select n ~ '^[0-9a-f-]{36}/' and public.evo_can_see((select auth.uid()), split_part(n, '/', 1)::uuid);
$$;
revoke all on function public.evo_soc_path_ok(text) from public, anon;
grant execute on function public.evo_soc_path_ok(text) to authenticated;

drop policy if exists "evo-social: envoi" on storage.objects;
create policy "evo-social: envoi" on storage.objects for insert to authenticated
  with check (bucket_id = 'evo-social' and split_part(name, '/', 1) = (select auth.uid())::text);
drop policy if exists "evo-social: suppression" on storage.objects;
create policy "evo-social: suppression" on storage.objects for delete to authenticated
  using (bucket_id = 'evo-social' and (split_part(name, '/', 1) = (select auth.uid())::text or public.evo_is_admin()));
drop policy if exists "evo-social: lecture" on storage.objects;
create policy "evo-social: lecture" on storage.objects for select to authenticated
  using (bucket_id = 'evo-social' and (public.evo_soc_path_ok(name) or public.evo_is_admin()));

-- 8) Au premier lancement : les amis actuels s'abonnent les uns aux autres
insert into public.soc_follows (follower, followee)
select requester, addressee from public.friendships where status = 'accepted'
  and not exists (select 1 from public.soc_follows)
union
select addressee, requester from public.friendships where status = 'accepted'
  and not exists (select 1 from public.soc_follows)
on conflict do nothing;
