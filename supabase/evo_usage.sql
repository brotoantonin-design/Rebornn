-- =========================================================
-- Evo Admin : compteurs « photos Gemini restantes » et « avant la pause Supabase »
-- À coller dans Supabase > SQL Editor, puis Run. Se relance sans danger.
-- =========================================================

-- 1) Journal des analyses photo (rempli par la fonction food-scan)
create table if not exists public.scan_log (
  id         bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  status     int,
  model      text check (model is null or char_length(model) <= 60)
);
create index if not exists scan_log_created_idx on public.scan_log (created_at desc);
alter table public.scan_log enable row level security;
revoke all on public.scan_log from anon, authenticated;
grant insert, select on public.scan_log to service_role; -- la fonction food-scan écrit ici

-- 2) Dernière visite de l'espace admin (compte aussi comme activité de la base)
create table if not exists public.admin_ping (
  id   int primary key default 1 check (id = 1),
  at   timestamptz not null default now()
);
alter table public.admin_ping enable row level security;
revoke all on public.admin_ping from anon, authenticated;

-- 3) Chiffres pour les deux compteurs (réservé aux admins)
create or replace function public.evo_admin_usage()
returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  day0 timestamptz := (date_trunc('day', now() at time zone 'America/Los_Angeles')) at time zone 'America/Los_Angeles';
  prev timestamptz;
  r jsonb;
begin
  if not public.evo_is_admin() then raise exception 'Accès réservé aux administrateurs' using errcode = '42501'; end if;
  select at into prev from public.admin_ping where id = 1;
  select jsonb_build_object(
    'scans_today',    (select count(*) from public.scan_log where created_at >= day0),
    'photos_today',   (select count(*) from public.scan_log where created_at >= day0 and status = 200),
    'scans_7d',       (select count(*) from public.scan_log where created_at > now() - interval '7 days' and status = 200),
    'quota_hit',      (select max(created_at) from public.scan_log where created_at >= day0 and status = 429),
    'reset_at',       day0 + interval '1 day',
    'last_user',      greatest(
                        (select max(updated_at) from public.profiles),
                        (select max(updated_at) from public.saves),
                        (select max(created_at) from public.feedback),
                        (select max(last_sign_in_at) from auth.users),
                        (select max(created_at) from public.scan_log)),
    'last_admin',     prev,
    'now',            now()
  ) into r;
  insert into public.admin_ping (id, at) values (1, now()) on conflict (id) do update set at = excluded.at;
  return r;
end $$;
revoke all on function public.evo_admin_usage() from public, anon;
grant execute on function public.evo_admin_usage() to authenticated;
