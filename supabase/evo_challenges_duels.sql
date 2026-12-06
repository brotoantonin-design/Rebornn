-- Evo : défis « duel » entre amis, avec exercice au choix (remplace Séances / Volume / XP).
-- À coller dans Supabase > SQL Editor, puis Run, APRÈS evo_challenges.sql. Sans danger si on le relance.
--
--   rep1   = la charge la plus lourde sur une seule rep (kg)
--   reps   = le plus de reps en une seule série
--   cardio = le plus de minutes cumulées sur un exercice de cardio (ou sur tout le cardio)
--   libre  = défi aux règles libres : les deux joueurs votent pour le gagnant, il faut être d'accord.
--            Sans accord 7 jours après la fin, c'est une égalité.
-- Un joueur peut abandonner un défi en cours (evo_ch_forfeit) : l'autre gagne.
-- L'appli calcule le score depuis les séances et l'envoie avec evo_ch_score ; le serveur ne garde
-- que le maximum, et seulement pendant la durée du défi. Le plus grand score gagne.
-- Les anciens défis déjà en cours se terminent normalement ; on ne peut plus en créer de nouveaux.

alter table public.challenges add column if not exists ex text;
alter table public.challenges add column if not exists va text;  -- vote de a (défi libre) : a, b ou draw
alter table public.challenges add column if not exists vb text;  -- vote de b
alter table public.challenges add column if not exists ff uuid;  -- joueur qui a abandonné
alter table public.challenges drop constraint if exists challenges_kind_check;
alter table public.challenges add constraint challenges_kind_check check (kind in ('sessions', 'volume', 'xp', 'rep1', 'reps', 'cardio', 'libre'));
alter table public.challenges drop constraint if exists challenges_ex_check;
alter table public.challenges add constraint challenges_ex_check check ((kind not in ('rep1', 'reps', 'cardio') or (ex is not null and length(ex) between 1 and 60)) and (kind <> 'libre' or (ex is not null and length(ex) between 1 and 140)));

-- Score actuel d'un joueur dans un défi.
create or replace function public.evo_ch_cur(c public.challenges, u uuid)
returns numeric language sql stable security definer set search_path = public as $$
  select case
    when c.kind = 'libre' then 0
    when c.kind in ('rep1', 'reps', 'cardio') then coalesce(case when u = c.a then c.a1 else c.b1 end, 0)
    else greatest(0, coalesce(evo_ch_metric(u, c.kind), 0) - coalesce(case when u = c.a then c.a0 else c.b0 end, 0))
  end;
$$;
revoke all on function public.evo_ch_cur(public.challenges, uuid) from public, anon, authenticated;

-- Clôture des défis terminés.
create or replace function public.evo_ch_close()
returns void language plpgsql security definer set search_path = public as $$
declare c public.challenges; sa numeric; sb numeric;
begin
  for c in select * from public.challenges
           where status = 'active' and (select auth.uid()) in (a, b)
             and ((kind <> 'libre' and end_at <= now()) or (kind = 'libre' and end_at + interval '7 days' <= now()))
           for update loop
    sa := evo_ch_cur(c, c.a);
    sb := evo_ch_cur(c, c.b);
    update public.challenges set status = 'done', a1 = sa, b1 = sb,
      winner = case when sa > sb then c.a when sb > sa then c.b else null end
    where id = c.id;
  end loop;
  update public.challenges set status = 'cancelled'
  where status = 'pending' and created_at < now() - interval '3 days' and (select auth.uid()) in (a, b);
end;
$$;

-- Lancer un duel contre un ami, sur l'exercice choisi.
drop function if exists public.evo_ch_create(uuid, text, int);
create or replace function public.evo_ch_create(opp uuid, k text, d int, ex text default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); nid uuid; e text := btrim(coalesce(ex, ''));
begin
  if me is null then raise exception 'Connexion requise'; end if;
  if k not in ('rep1', 'reps', 'cardio', 'libre') or d not in (3, 7, 14) then raise exception 'Défi invalide'; end if;
  if k = 'libre' and length(e) not between 3 and 140 then raise exception 'Décris le défi (3 à 140 caractères)'; end if;
  if k <> 'libre' and length(e) not between 1 and 60 then raise exception 'Choisis un exercice'; end if;
  if not exists (select 1 from public.friendships f where f.status = 'accepted'
                 and ((f.requester = me and f.addressee = opp) or (f.requester = opp and f.addressee = me))) then
    raise exception 'Vous devez être amis';
  end if;
  if exists (select 1 from public.challenges c where c.status in ('pending', 'active')
             and ((c.a = me and c.b = opp) or (c.a = opp and c.b = me))) then
    raise exception 'Un défi est déjà en cours avec cet ami';
  end if;
  if (select count(*) from public.challenges c where c.status in ('pending', 'active') and me in (c.a, c.b)) >= 5 then
    raise exception 'Maximum 5 défis en même temps';
  end if;
  insert into public.challenges (a, b, kind, days, ex) values (me, opp, k, d, e) returning id into nid;
  return nid;
end;
$$;

-- Accepter ou refuser (l'ami défié), ou annuler (celui qui a lancé le défi).
create or replace function public.evo_ch_respond(cid uuid, ok boolean)
returns text language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); c record;
begin
  select * into c from public.challenges where id = cid and status = 'pending' for update;
  if not found then raise exception 'Défi introuvable ou déjà commencé'; end if;
  if me = c.b and ok then
    update public.challenges set status = 'active', start_at = now(), end_at = now() + make_interval(days => c.days),
      a0 = case when c.kind in ('rep1', 'reps', 'cardio', 'libre') then 0 else evo_ch_metric(c.a, c.kind) end,
      b0 = case when c.kind in ('rep1', 'reps', 'cardio', 'libre') then 0 else evo_ch_metric(c.b, c.kind) end,
      a1 = case when c.kind in ('rep1', 'reps', 'cardio', 'libre') then 0 end, b1 = case when c.kind in ('rep1', 'reps', 'cardio', 'libre') then 0 end,
      seen_b = true
    where id = cid;
    return 'active';
  elsif me = c.b then
    update public.challenges set status = 'declined' where id = cid; return 'declined';
  elsif me = c.a and not ok then
    update public.challenges set status = 'cancelled' where id = cid; return 'cancelled';
  end if;
  raise exception 'Action non autorisée';
end;
$$;

-- Envoyer son score (on garde le maximum, seulement pendant le défi).
create or replace function public.evo_ch_score(cid uuid, v numeric)
returns numeric language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); c record;
begin
  select * into c from public.challenges
  where id = cid and kind in ('rep1', 'reps', 'cardio') and status = 'active' and now() < end_at and me in (a, b) for update;
  if not found then return null; end if;
  if v is null or v <= 0 or v > (case when c.kind = 'cardio' then 20000 else 1000 end) then raise exception 'Score invalide'; end if;
  if me = c.a then
    update public.challenges set a1 = greatest(coalesce(a1, 0), round(v, 2)) where id = cid;
    return greatest(coalesce(c.a1, 0), round(v, 2));
  end if;
  update public.challenges set b1 = greatest(coalesce(b1, 0), round(v, 2)) where id = cid;
  return greatest(coalesce(c.b1, 0), round(v, 2));
end;
$$;

-- Vote vu par un joueur : me, opp, draw ou null.
create or replace function public.evo_ch_vv(v text, i_am_a boolean)
returns text language sql immutable as $$
  select case when v is null then null when v = 'draw' then 'draw'
              when (v = 'a') = i_am_a then 'me' else 'opp' end;
$$;

-- Défi libre : voter pour le gagnant (me = moi, opp = l'autre, draw = égalité).
-- Quand les deux votes concordent, le défi est terminé.
create or replace function public.evo_ch_vote(cid uuid, w text)
returns text language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); c record; v text; na text; nb text;
begin
  if w not in ('me', 'opp', 'draw') then raise exception 'Vote invalide'; end if;
  select * into c from public.challenges where id = cid and kind = 'libre' and status = 'active' and me in (a, b) for update;
  if not found then raise exception 'Défi introuvable ou déjà terminé'; end if;
  v := case when w = 'draw' then 'draw' when (w = 'me') = (me = c.a) then 'a' else 'b' end;
  na := case when me = c.a then v else c.va end;
  nb := case when me = c.b then v else c.vb end;
  if na is not null and na = nb then
    update public.challenges set va = na, vb = nb, status = 'done', a1 = 1, b1 = 1,
      winner = case na when 'a' then c.a when 'b' then c.b else null end
    where id = cid;
    return 'done';
  end if;
  update public.challenges set va = na, vb = nb where id = cid;
  return 'waiting';
end;
$$;

-- Abandonner un défi en cours : il se termine tout de suite et l'autre joueur gagne.
create or replace function public.evo_ch_forfeit(cid uuid)
returns text language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); c public.challenges;
begin
  select * into c from public.challenges where id = cid and status = 'active' and me in (a, b) for update;
  if not found then raise exception 'Défi introuvable ou déjà terminé'; end if;
  update public.challenges set status = 'done', ff = me,
    a1 = case when c.kind = 'libre' then 1 else evo_ch_cur(c, c.a) end,
    b1 = case when c.kind = 'libre' then 1 else evo_ch_cur(c, c.b) end,
    winner = case when me = c.a then c.b else c.a end
  where id = cid;
  return 'done';
end;
$$;

-- Liste de mes défis, avec l'exercice.
create or replace function public.evo_ch_list()
returns jsonb language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then return '[]'::jsonb; end if;
  perform evo_ch_close();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', c.id, 'kind', c.kind, 'ex', c.ex, 'days', c.days, 'status', c.status, 'mine', c.a = me,
      'opp', case when c.a = me then c.b else c.a end,
      'pseudo', o.pseudo, 'level', o.level, 'stats_ph', o.stats->'ph',
      'created_at', c.created_at, 'start_at', c.start_at, 'end_at', c.end_at,
      'me_score', case when c.status = 'done' then (case when c.a = me then c.a1 else c.b1 end)
                       when c.status = 'active' then evo_ch_cur(c, me) end,
      'op_score', case when c.status = 'done' then (case when c.a = me then c.b1 else c.a1 end)
                       when c.status = 'active' then evo_ch_cur(c, case when c.a = me then c.b else c.a end) end,
      'result', case when c.status <> 'done' then null when c.winner is null then 'draw' when c.winner = me then 'win' else 'lose' end,
      'seen', case when c.a = me then c.seen_a else c.seen_b end,
      'claimed', case when c.a = me then c.claim_a else c.claim_b end,
      'my_vote', evo_ch_vv(case when c.a = me then c.va else c.vb end, c.a = me),
      'ff', case when c.ff is null then null when c.ff = me then 'me' else 'opp' end,
      'op_vote', evo_ch_vv(case when c.a = me then c.vb else c.va end, c.a = me)
    ) order by c.created_at desc)
    from public.challenges c
    join public.profiles o on o.id = case when c.a = me then c.b else c.a end
    where me in (c.a, c.b)
      and (c.status in ('pending', 'active') or (c.status = 'done' and (c.end_at > now() - interval '30 days'
           or not (case when c.a = me then c.claim_a else c.claim_b end))))
  ), '[]'::jsonb);
end;
$$;

revoke all on function public.evo_ch_close() from public, anon;
revoke all on function public.evo_ch_create(uuid, text, int, text) from public, anon;
revoke all on function public.evo_ch_respond(uuid, boolean) from public, anon;
revoke all on function public.evo_ch_score(uuid, numeric) from public, anon;
revoke all on function public.evo_ch_list() from public, anon;
revoke all on function public.evo_ch_vote(uuid, text) from public, anon;
revoke all on function public.evo_ch_forfeit(uuid) from public, anon;
grant execute on function public.evo_ch_forfeit(uuid) to authenticated;
grant execute on function public.evo_ch_vote(uuid, text) to authenticated;
grant execute on function public.evo_ch_create(uuid, text, int, text) to authenticated;
grant execute on function public.evo_ch_respond(uuid, boolean) to authenticated;
grant execute on function public.evo_ch_score(uuid, numeric) to authenticated;
grant execute on function public.evo_ch_list() to authenticated;
