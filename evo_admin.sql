-- =========================================================
-- Evo Admin : espace d'administration + avis des utilisateurs
-- À coller dans Supabase > SQL Editor, puis Run.
-- Se relance sans danger. Nécessite evo_supabase.sql déjà exécuté.
-- =========================================================

-- 1) Liste des administrateurs (personne ne peut la lire ni la modifier depuis l'appli)
create table if not exists public.admins (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);
alter table public.admins enable row level security;
revoke all on public.admins from anon, authenticated;

create or replace function public.evo_is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admins where user_id = (select auth.uid()));
$$;
revoke all on function public.evo_is_admin() from public, anon;
grant execute on function public.evo_is_admin() to authenticated;

-- 2) Avis, bugs et idées envoyés depuis l'appli
create table if not exists public.feedback (
  id          bigint generated always as identity primary key,
  user_id     uuid references auth.users(id) on delete set null,
  pseudo      text check (pseudo is null or char_length(pseudo) <= 20),
  kind        text not null default 'avis' check (kind in ('avis','bug','idee')),
  rating      int  check (rating between 1 and 5),
  message     text not null check (char_length(trim(message)) between 3 and 2000),
  device      text check (device is null or char_length(device) <= 300),
  status      text not null default 'nouveau' check (status in ('nouveau','lu','traite')),
  admin_note  text check (admin_note is null or char_length(admin_note) <= 2000),
  created_at  timestamptz not null default now()
);
create index if not exists feedback_created_idx on public.feedback (created_at desc);
alter table public.feedback enable row level security;

-- Tout le monde peut envoyer un avis (avec ou sans compte), jamais au nom d'un autre
drop policy if exists "avis: envoi" on public.feedback;
create policy "avis: envoi" on public.feedback for insert to anon, authenticated
  with check (
    status = 'nouveau' and admin_note is null
    and (user_id is null or user_id = (select auth.uid()))
  );
-- Seuls les admins lisent, traitent et suppriment les avis
drop policy if exists "avis: admin lecture" on public.feedback;
create policy "avis: admin lecture" on public.feedback for select to authenticated
  using (public.evo_is_admin());
drop policy if exists "avis: admin traitement" on public.feedback;
create policy "avis: admin traitement" on public.feedback for update to authenticated
  using (public.evo_is_admin()) with check (public.evo_is_admin());
drop policy if exists "avis: admin suppression" on public.feedback;
create policy "avis: admin suppression" on public.feedback for delete to authenticated
  using (public.evo_is_admin());
grant insert on public.feedback to anon, authenticated;
grant select, update, delete on public.feedback to authenticated;

-- 3) Droits admin sur les tables existantes (en plus des règles déjà en place)
drop policy if exists "profil: admin lecture" on public.profiles;
create policy "profil: admin lecture" on public.profiles for select to authenticated
  using (public.evo_is_admin());
drop policy if exists "profil: admin modification" on public.profiles;
create policy "profil: admin modification" on public.profiles for update to authenticated
  using (public.evo_is_admin()) with check (public.evo_is_admin());
drop policy if exists "sauvegarde: admin lecture" on public.saves;
create policy "sauvegarde: admin lecture" on public.saves for select to authenticated
  using (public.evo_is_admin());
drop policy if exists "amis: admin lecture" on public.friendships;
create policy "amis: admin lecture" on public.friendships for select to authenticated
  using (public.evo_is_admin());
drop policy if exists "amis: admin suppression" on public.friendships;
create policy "amis: admin suppression" on public.friendships for delete to authenticated
  using (public.evo_is_admin());

-- 4) Liste de tous les comptes (avec email et dates de connexion)
create or replace function public.evo_admin_users()
returns table (
  id uuid, pseudo text, email text, level int, xp int, title text,
  sessions int, week_sessions int, streak int, records int,
  created_at timestamptz, last_sign_in_at timestamptz, updated_at timestamptz,
  save_at timestamptz, friends int, is_admin boolean
)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.evo_is_admin() then raise exception 'Accès réservé aux administrateurs' using errcode = '42501'; end if;
  return query
  select u.id, p.pseudo, u.email::text, coalesce(p.level,1), coalesce(p.xp,0), p.title,
         coalesce(p.sessions,0), coalesce(p.week_sessions,0), coalesce(p.streak,0), coalesce(p.records,0),
         u.created_at, u.last_sign_in_at, p.updated_at, s.updated_at,
         (select count(*)::int from public.friendships f
           where f.status = 'accepted' and u.id in (f.requester, f.addressee)),
         exists (select 1 from public.admins a where a.user_id = u.id)
  from auth.users u
  left join public.profiles p on p.id = u.id
  left join public.saves s on s.user_id = u.id
  order by u.created_at desc;
end $$;
revoke all on function public.evo_admin_users() from public, anon;
grant execute on function public.evo_admin_users() to authenticated;

-- 5) Fiche détaillée d'un compte
create or replace function public.evo_admin_user(uid uuid)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare r jsonb;
begin
  if not public.evo_is_admin() then raise exception 'Accès réservé aux administrateurs' using errcode = '42501'; end if;
  select jsonb_build_object(
    'id', u.id, 'email', u.email, 'created_at', u.created_at, 'last_sign_in_at', u.last_sign_in_at,
    'profile', to_jsonb(p) - 'stats',
    'stats', coalesce(p.stats, '{}'::jsonb) - 'ph',
    'photo', p.stats->>'ph',
    'save_at', s.updated_at,
    'save_kb', round(octet_length(s.data::text) / 1024.0),
    'hist_count', case when jsonb_typeof(s.data->'hist') = 'array'
                       then (select count(*) from jsonb_array_elements(s.data->'hist') h where coalesce((h->>'n')::numeric,0) > 0) end,
    'last_session', case when jsonb_typeof(s.data->'hist') = 'array'
                       then (select max((h->>'t')::numeric) from jsonb_array_elements(s.data->'hist') h where coalesce((h->>'n')::numeric,0) > 0) end,
    'body', case when s.data is not null then jsonb_build_object(
              'nm', s.data->'nm', 'g', s.data->'g', 'age', s.data->'age',
              'weight', s.data->'weight', 'height', s.data->'height',
              'lvl', s.data->'lvl', 'goals', s.data->'goals') end,
    'friends', coalesce((
       select jsonb_agg(jsonb_build_object(
                'id', o.id, 'pseudo', o.pseudo, 'level', o.level, 'status', f.status,
                'out', f.requester = u.id, 'since', f.created_at) order by f.created_at desc)
       from public.friendships f
       left join public.profiles o on o.id = case when f.requester = u.id then f.addressee else f.requester end
       where u.id in (f.requester, f.addressee)), '[]'::jsonb),
    'feedback', coalesce((
       select jsonb_agg(jsonb_build_object('id', fb.id, 'kind', fb.kind, 'rating', fb.rating,
                'message', fb.message, 'status', fb.status, 'created_at', fb.created_at) order by fb.created_at desc)
       from public.feedback fb where fb.user_id = u.id), '[]'::jsonb),
    'is_admin', exists (select 1 from public.admins a where a.user_id = u.id)
  ) into r
  from auth.users u
  left join public.profiles p on p.id = u.id
  left join public.saves s on s.user_id = u.id
  where u.id = uid;
  return r;
end $$;
revoke all on function public.evo_admin_user(uuid) from public, anon;
grant execute on function public.evo_admin_user(uuid) to authenticated;

-- 6) Chiffres du tableau de bord
create or replace function public.evo_admin_stats()
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare r jsonb;
begin
  if not public.evo_is_admin() then raise exception 'Accès réservé aux administrateurs' using errcode = '42501'; end if;
  with h as (
    select to_timestamp((e->>'t')::numeric / 1000) as t
    from public.saves s, jsonb_array_elements(case when jsonb_typeof(s.data->'hist') = 'array' then s.data->'hist' else '[]'::jsonb end) e
    where coalesce((e->>'n')::numeric, 0) > 0 and (e->>'t') ~ '^[0-9]+(\.[0-9]+)?$'
  ), days as (
    select generate_series(current_date - 29, current_date, interval '1 day')::date as d
  )
  select jsonb_build_object(
    'users',        (select count(*) from auth.users),
    'profiles',     (select count(*) from public.profiles),
    'new_7d',       (select count(*) from auth.users where created_at > now() - interval '7 days'),
    'active_7d',    (select count(*) from public.profiles where updated_at > now() - interval '7 days'),
    'active_30d',   (select count(*) from public.profiles where updated_at > now() - interval '30 days'),
    'sessions',     (select count(*) from h),
    'sessions_7d',  (select count(*) from h where t > now() - interval '7 days'),
    'friendships',  (select count(*) from public.friendships where status = 'accepted'),
    'fb_total',     (select count(*) from public.feedback),
    'fb_new',       (select count(*) from public.feedback where status = 'nouveau'),
    'fb_avg',       (select round(avg(rating)::numeric, 2) from public.feedback where rating is not null),
    'fb_ratings',   (select jsonb_object_agg(n, (select count(*) from public.feedback where rating = n)) from generate_series(1,5) n),
    'top_level',    (select coalesce(jsonb_agg(x), '[]'::jsonb) from (select pseudo, level, xp from public.profiles order by xp desc limit 5) x),
    'signups_30d',  (select jsonb_agg(jsonb_build_object('d', d, 'n',
                       (select count(*) from auth.users u where u.created_at::date = days.d)) order by d) from days),
    'sessions_30d', (select jsonb_agg(jsonb_build_object('d', d, 'n',
                       (select count(*) from h where h.t::date = days.d)) order by d) from days)
  ) into r;
  return r;
end $$;
revoke all on function public.evo_admin_stats() from public, anon;
grant execute on function public.evo_admin_stats() to authenticated;

-- 7) Supprimer définitivement un compte (profil, sauvegarde et amitiés partent avec)
create or replace function public.evo_admin_delete_user(uid uuid)
returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  if not public.evo_is_admin() then raise exception 'Accès réservé aux administrateurs' using errcode = '42501'; end if;
  if uid = (select auth.uid()) then raise exception 'Tu ne peux pas supprimer ton propre compte ici'; end if;
  if exists (select 1 from public.admins where user_id = uid) then raise exception 'Retire d''abord ce compte des administrateurs'; end if;
  delete from auth.users where id = uid;
end $$;
revoke all on function public.evo_admin_delete_user(uuid) from public, anon;
grant execute on function public.evo_admin_delete_user(uuid) to authenticated;

-- 8) Te nommer administrateur : remplace l'email par celui de TON compte Evo, puis Run
-- insert into public.admins (user_id) select id from auth.users where email = 'ton.email@exemple.com' on conflict do nothing;
