-- =========================================================
-- Evo : notifications push sur le téléphone.
-- Messages privés, demandes d'amis et d'abonnement, j'aime, défis, rappel d'hydratation (facultatif).
-- À coller dans Supabase > SQL Editor, puis Run. Se relance sans danger.
-- Nécessite evo_supabase.sql, evo_challenges*.sql, evo_social.sql et evo_messages.sql déjà exécutés.
--
-- Principe : chaque événement ajoute une ligne dans push_queue (destinataire + texte), puis
-- « réveille » la fonction Edge `push` (extension pg_net). La fonction lit la file avec la clé
-- serveur, envoie les notifications et vide la file. Aucun secret n'est stocké dans ce fichier.
-- =========================================================

create extension if not exists pg_net;

-- 1) Abonnements (un par téléphone / navigateur) et préférences (une ligne par compte)
create table if not exists public.push_subs (
  endpoint   text primary key check (char_length(endpoint) between 20 and 800),
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  p256dh     text not null check (char_length(p256dh) <= 200),
  auth       text not null check (char_length(auth) <= 100),
  ua         text not null default '' check (char_length(ua) <= 120),
  created_at timestamptz not null default now()
);
create index if not exists push_subs_user_idx on public.push_subs (user_id);

create table if not exists public.push_prefs (
  user_id uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  msg     boolean not null default true,   -- messages privés et demandes de message
  ami     boolean not null default true,   -- demandes d'amis, abonnés, j'aime
  ch      boolean not null default true,   -- défis
  eau     boolean not null default false   -- rappel d'hydratation (3 fois par jour)
);

create table if not exists public.push_queue (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references auth.users(id) on delete cascade,
  title      text not null,
  body       text not null default '',
  url        text not null default '',
  tag        text not null default '',
  created_at timestamptz not null default now()
);

alter table public.push_subs  enable row level security;
alter table public.push_prefs enable row level security;
alter table public.push_queue enable row level security;  -- aucun accès direct : seule la fonction (clé serveur) la lit
grant select, insert, update, delete on public.push_queue, public.push_subs, public.push_prefs to service_role;  -- la fonction push les lit avec la clé serveur

drop policy if exists push_subs_own on public.push_subs;
create policy push_subs_own on public.push_subs for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
drop policy if exists push_prefs_own on public.push_prefs;
create policy push_prefs_own on public.push_prefs for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

-- Enregistrer / retirer l'abonnement du téléphone (un endpoint déjà pris par un autre compte lui est réattribué)
create or replace function public.evo_push_save(ep text, k text, a text, agent text default '')
returns void language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'Connexion requise'; end if;
  insert into public.push_subs (endpoint, user_id, p256dh, auth, ua) values (ep, me, k, a, left(coalesce(agent, ''), 120))
  on conflict (endpoint) do update set user_id = me, p256dh = excluded.p256dh, auth = excluded.auth, ua = excluded.ua, created_at = now();
  insert into public.push_prefs (user_id) values (me) on conflict do nothing;
end;
$$;
create or replace function public.evo_push_del(ep text)
returns void language sql security definer set search_path = public as $$
  delete from public.push_subs where endpoint = ep and user_id = (select auth.uid());
$$;
create or replace function public.evo_push_get()
returns jsonb language sql security definer set search_path = public as $$
  select coalesce((select jsonb_build_object('msg', msg, 'ami', ami, 'ch', ch, 'eau', eau) from public.push_prefs where user_id = (select auth.uid())),
    '{"msg":true,"ami":true,"ch":true,"eau":false}'::jsonb);
$$;
create or replace function public.evo_push_prefs(p jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'Connexion requise'; end if;
  insert into public.push_prefs (user_id, msg, ami, ch, eau)
  values (me, coalesce((p->>'msg')::boolean, true), coalesce((p->>'ami')::boolean, true), coalesce((p->>'ch')::boolean, true), coalesce((p->>'eau')::boolean, false))
  on conflict (user_id) do update set msg = excluded.msg, ami = excluded.ami, ch = excluded.ch, eau = excluded.eau;
end;
$$;
revoke all on function public.evo_push_get() from public, anon;
revoke all on function public.evo_push_prefs(jsonb) from public, anon;
grant execute on function public.evo_push_get() to authenticated;
grant execute on function public.evo_push_prefs(jsonb) to authenticated;
revoke all on function public.evo_push_save(text, text, text, text) from public, anon;
revoke all on function public.evo_push_del(text) from public, anon;
grant execute on function public.evo_push_save(text, text, text, text) to authenticated;
grant execute on function public.evo_push_del(text) to authenticated;

-- 2) Mise en file + réveil de la fonction Edge
create or replace function public.evo_push_poke()
returns void language plpgsql security definer set search_path = public as $$
begin
  perform net.http_post(
    url := 'https://qxwraieqxequuqhujqdi.supabase.co/functions/v1/push',
    body := '{}'::jsonb,
    headers := '{"Content-Type":"application/json"}'::jsonb);  -- fonction déployée sans « Verify JWT »
exception when others then null;  -- une notification ratée ne doit jamais bloquer l'action de l'utilisateur
end;
$$;

-- kind : msg | ami | ch | eau (préférence à respecter)
create or replace function public.evo_push_add(uid uuid, kind text, t text, b text, u text default '', g text default '')
returns void language plpgsql security definer set search_path = public as $$
begin
  if uid is null or uid = auth.uid() then return; end if;
  if not exists (select 1 from public.push_subs where user_id = uid) then return; end if;
  if exists (select 1 from public.push_prefs p where p.user_id = uid and not (case kind when 'msg' then p.msg when 'ami' then p.ami when 'ch' then p.ch when 'eau' then p.eau else true end)) then return; end if;
  insert into public.push_queue (user_id, title, body, url, tag) values (uid, left(t, 80), left(coalesce(b, ''), 180), coalesce(u, ''), coalesce(g, ''));
  perform public.evo_push_poke();
end;
$$;
revoke all on function public.evo_push_poke() from public, anon, authenticated;
revoke all on function public.evo_push_add(uuid, text, text, text, text, text) from public, anon, authenticated;

create or replace function public.evo_ps(u uuid)
returns text language sql stable security definer set search_path = public as $$
  select coalesce((select pseudo from public.profiles where id = u), 'Quelqu''un');
$$;
revoke all on function public.evo_ps(uuid) from public, anon, authenticated;

-- 3) Déclencheurs

-- Messages privés (et de groupe)
create or replace function public.evo_push_t_msg()
returns trigger language plpgsql security definer set search_path = public as $$
declare cv record; r record; who text := evo_ps(new.sender); txt text;
begin
  if new.kind = 'sys' then return new; end if;
  select * into cv from public.soc_convs where id = new.conv_id;
  txt := case new.kind when 'heart' then '❤️' when 'post' then 'a partagé une publication' else new.body end;
  for r in select user_id, status from public.soc_conv_users where conv_id = new.conv_id and user_id <> new.sender loop
    if r.status = 'request' then
      perform evo_push_add(r.user_id, 'msg', 'Demande de message', who || ' veut t''écrire', '?n=dm', 'dmreq-' || new.conv_id);
    elsif coalesce(cv.is_group, false) then
      perform evo_push_add(r.user_id, 'msg', coalesce(nullif(cv.name, ''), 'Groupe'), who || ' : ' || txt, '?n=dm&c=' || new.conv_id, 'dm-' || new.conv_id);
    else
      perform evo_push_add(r.user_id, 'msg', who, txt, '?n=dm&c=' || new.conv_id, 'dm-' || new.conv_id);
    end if;
  end loop;
  return new;
end;
$$;
drop trigger if exists evo_push_msg on public.soc_msgs;
create trigger evo_push_msg after insert on public.soc_msgs for each row execute function public.evo_push_t_msg();

-- Demandes d'amis
create or replace function public.evo_push_t_friend()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' and new.status = 'pending' then
    perform evo_push_add(new.addressee, 'ami', 'Demande d''ami', evo_ps(new.requester) || ' veut être ton ami sur Evo', '?n=amis', 'fr-' || new.requester);
  elsif tg_op = 'UPDATE' and old.status = 'pending' and new.status = 'accepted' then
    perform evo_push_add(new.requester, 'ami', 'Nouvel ami', evo_ps(new.addressee) || ' a accepté ta demande d''ami', '?n=amis', 'fr-' || new.addressee);
  end if;
  return new;
end;
$$;
drop trigger if exists evo_push_friend on public.friendships;
create trigger evo_push_friend after insert or update on public.friendships for each row execute function public.evo_push_t_friend();

-- Abonnements Evo Social
create or replace function public.evo_push_t_follow()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    perform evo_push_add(new.followee, 'ami', case when new.status = 'pending' then 'Demande d''abonnement' else 'Nouvel abonné' end,
      evo_ps(new.follower) || case when new.status = 'pending' then ' veut s''abonner à toi' else ' s''est abonné à toi' end, '?n=soc', 'fo-' || new.follower);
  elsif old.status = 'pending' and new.status = 'accepted' then
    perform evo_push_add(new.follower, 'ami', 'Demande acceptée', evo_ps(new.followee) || ' a accepté ta demande d''abonnement', '?n=soc', 'fo-' || new.followee);
  end if;
  return new;
end;
$$;
drop trigger if exists evo_push_follow on public.soc_follows;
create trigger evo_push_follow after insert or update on public.soc_follows for each row execute function public.evo_push_t_follow();

-- J'aime sur une publication
create or replace function public.evo_push_t_like()
returns trigger language plpgsql security definer set search_path = public as $$
declare ow uuid;
begin
  select user_id into ow from public.soc_posts where id = new.post_id;
  perform evo_push_add(ow, 'ami', 'J''aime', evo_ps(new.user_id) || ' a aimé ta publication', '?n=soc', 'lk-' || new.post_id);
  return new;
end;
$$;
drop trigger if exists evo_push_like on public.soc_likes;
create trigger evo_push_like after insert on public.soc_likes for each row execute function public.evo_push_t_like();

-- Défis : reçu, accepté, refusé, terminé (y compris par abandon)
create or replace function public.evo_push_t_ch()
returns trigger language plpgsql security definer set search_path = public as $$
declare nm text := case new.kind when 'rep1' then 'duel 1 rep' when 'reps' then 'max de reps' when 'cardio' then 'défi cardio' when 'libre' then 'défi libre' else 'défi' end
  || case when new.ex is not null and new.ex <> '' and new.kind <> 'libre' then ' (' || new.ex || ')' else '' end;
begin
  if tg_op = 'INSERT' then
    perform evo_push_add(new.b, 'ch', '⚔️ Nouveau défi', evo_ps(new.a) || ' te lance un ' || nm, '?n=ch&u=' || new.a, 'ch-' || new.id);
  elsif old.status = 'pending' and new.status = 'active' then
    perform evo_push_add(new.a, 'ch', '⚔️ Défi accepté', evo_ps(new.b) || ' a accepté ton ' || nm || '. C''est parti !', '?n=ch&u=' || new.b, 'ch-' || new.id);
  elsif old.status = 'pending' and new.status = 'declined' then
    perform evo_push_add(new.a, 'ch', 'Défi refusé', evo_ps(new.b) || ' a refusé ton ' || nm, '?n=ch&u=' || new.b, 'ch-' || new.id);
  elsif old.status = 'active' and new.status = 'done' then
    perform evo_push_add(new.a, 'ch', case when new.winner = new.a then '🏆 Victoire !' when new.winner is null then 'Égalité' else 'Défi terminé' end,
      case when new.ff = new.b then evo_ps(new.b) || ' a abandonné. ' else '' end || 'Ton ' || nm || ' contre ' || evo_ps(new.b) || ' est terminé : ouvre Evo pour ta récompense.', '?n=ch&u=' || new.b, 'ch-' || new.id);
    perform evo_push_add(new.b, 'ch', case when new.winner = new.b then '🏆 Victoire !' when new.winner is null then 'Égalité' else 'Défi terminé' end,
      case when new.ff = new.a then evo_ps(new.a) || ' a abandonné. ' else '' end || 'Ton ' || nm || ' contre ' || evo_ps(new.a) || ' est terminé : ouvre Evo pour ta récompense.', '?n=ch&u=' || new.a, 'ch-' || new.id);
  end if;
  return new;
end;
$$;
drop trigger if exists evo_push_ch on public.challenges;
create trigger evo_push_ch after insert or update on public.challenges for each row execute function public.evo_push_t_ch();

-- Les défis arrivés à échéance ne se clôturent que quand quelqu'un ouvre l'appli : on les clôture chaque heure,
-- pour que la notification « Défi terminé » parte à l'heure.
create or replace function public.evo_ch_close_all()
returns void language plpgsql security definer set search_path = public as $$
declare c public.challenges; sa numeric; sb numeric;
begin
  for c in select * from public.challenges where status = 'active' and kind <> 'libre' and end_at <= now() for update loop
    sa := evo_ch_cur(c, c.a); sb := evo_ch_cur(c, c.b);
    update public.challenges set status = 'done', a1 = sa, b1 = sb,
      winner = case when sa > sb then c.a when sb > sa then c.b else null end where id = c.id;
  end loop;
end;
$$;
revoke all on function public.evo_ch_close_all() from public, anon, authenticated;

-- 4) Tâches planifiées (pg_cron) : clôture des défis chaque heure, rappel d'eau à 10 h, 14 h et 18 h (heure de Paris en hiver)
create extension if not exists pg_cron;
select cron.unschedule(jobid) from cron.job where jobname in ('evo-ch-close', 'evo-eau');
select cron.schedule('evo-ch-close', '5 * * * *', $$select public.evo_ch_close_all()$$);
select cron.schedule('evo-eau', '0 9,13,17 * * *', $$
  insert into public.push_queue (user_id, title, body, url, tag)
  select distinct s.user_id, '💧 Pense à boire', 'Un verre d''eau maintenant, et note-le dans Nutrition.', '?n=eau', 'eau'
  from public.push_subs s join public.push_prefs p on p.user_id = s.user_id where p.eau;
  select public.evo_push_poke();
$$);
