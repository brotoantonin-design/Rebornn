-- Evo : défis entre amis.
-- À coller dans Supabase > SQL Editor, puis Run. Sans danger si on le relance.
--
-- Un défi oppose deux amis sur 3, 7 ou 14 jours :
--   sessions = le plus de séances, volume = le plus de kg soulevés, xp = le plus d'XP gagnée.
-- Au moment où l'ami accepte, on note les compteurs de départ des deux joueurs (profil public).
-- La progression = compteur actuel − compteur de départ. À la fin, le défi est clos et le gagnant désigné.
-- Toutes les actions passent par les fonctions ci-dessous : la table n'est pas modifiable directement.

create table if not exists public.challenges (
  id         uuid primary key default gen_random_uuid(),
  a          uuid not null references auth.users(id) on delete cascade,  -- celui qui lance le défi
  b          uuid not null references auth.users(id) on delete cascade,  -- l'ami défié
  kind       text not null check (kind in ('sessions', 'volume', 'xp')),
  days       int  not null check (days in (3, 7, 14)),
  status     text not null default 'pending' check (status in ('pending', 'active', 'done', 'declined', 'cancelled')),
  created_at timestamptz not null default now(),
  start_at   timestamptz,
  end_at     timestamptz,
  a0         numeric, b0 numeric,            -- compteurs au départ
  a1         numeric, b1 numeric,            -- scores finaux
  winner     uuid,                           -- null = égalité
  seen_a     boolean not null default false, -- animation « défi lancé » vue
  seen_b     boolean not null default false,
  claim_a    boolean not null default false, -- récompense récupérée
  claim_b    boolean not null default false,
  check (a <> b)
);
create index if not exists challenges_a on public.challenges (a, status);
create index if not exists challenges_b on public.challenges (b, status);

alter table public.challenges enable row level security;
drop policy if exists "défis: lecture participants" on public.challenges;
create policy "défis: lecture participants" on public.challenges for select to authenticated
  using ((select auth.uid()) in (a, b));
grant select on public.challenges to authenticated;

-- Compteur actuel d'un joueur pour un type de défi.
create or replace function public.evo_ch_metric(u uuid, k text)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(case k
    when 'sessions' then p.sessions::numeric
    when 'xp'       then p.xp::numeric
    else case when (p.stats->>'vt') ~ '^[0-9]+(\.[0-9]+)?$' then (p.stats->>'vt')::numeric end
  end, 0)
  from public.profiles p where p.id = u;
$$;
revoke all on function public.evo_ch_metric(uuid, text) from public, anon, authenticated;

-- Clôture des défis terminés (appelée par la liste).
create or replace function public.evo_ch_close()
returns void language plpgsql security definer set search_path = public as $$
declare c record; sa numeric; sb numeric;
begin
  for c in select * from public.challenges
           where status = 'active' and end_at <= now() and (select auth.uid()) in (a, b)
           for update loop
    sa := greatest(0, coalesce(evo_ch_metric(c.a, c.kind), 0) - coalesce(c.a0, 0));
    sb := greatest(0, coalesce(evo_ch_metric(c.b, c.kind), 0) - coalesce(c.b0, 0));
    update public.challenges set status = 'done', a1 = sa, b1 = sb,
      winner = case when sa > sb then c.a when sb > sa then c.b else null end
    where id = c.id;
  end loop;
  -- Les invitations sans réponse expirent au bout de 3 jours.
  update public.challenges set status = 'cancelled'
  where status = 'pending' and created_at < now() - interval '3 days' and (select auth.uid()) in (a, b);
end;
$$;

-- Lancer un défi contre un ami.
create or replace function public.evo_ch_create(opp uuid, k text, d int)
returns uuid language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); nid uuid;
begin
  if me is null then raise exception 'Connexion requise'; end if;
  if k not in ('sessions', 'volume', 'xp') or d not in (3, 7, 14) then raise exception 'Défi invalide'; end if;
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
  insert into public.challenges (a, b, kind, days) values (me, opp, k, d) returning id into nid;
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
      a0 = evo_ch_metric(c.a, c.kind), b0 = evo_ch_metric(c.b, c.kind), seen_b = true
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

-- Liste de mes défis (en cours, en attente, et terminés depuis moins de 30 jours) avec la progression.
create or replace function public.evo_ch_list()
returns jsonb language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then return '[]'::jsonb; end if;
  perform evo_ch_close();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', c.id, 'kind', c.kind, 'days', c.days, 'status', c.status, 'mine', c.a = me,
      'opp', case when c.a = me then c.b else c.a end,
      'pseudo', o.pseudo, 'level', o.level, 'stats_ph', o.stats->'ph',
      'created_at', c.created_at, 'start_at', c.start_at, 'end_at', c.end_at,
      'me_score', case when c.status = 'done' then (case when c.a = me then c.a1 else c.b1 end)
                       when c.status = 'active' then greatest(0, evo_ch_metric(me, c.kind) - (case when c.a = me then c.a0 else c.b0 end)) end,
      'op_score', case when c.status = 'done' then (case when c.a = me then c.b1 else c.a1 end)
                       when c.status = 'active' then greatest(0, evo_ch_metric(case when c.a = me then c.b else c.a end, c.kind) - (case when c.a = me then c.b0 else c.a0 end)) end,
      'result', case when c.status <> 'done' then null when c.winner is null then 'draw' when c.winner = me then 'win' else 'lose' end,
      'seen', case when c.a = me then c.seen_a else c.seen_b end,
      'claimed', case when c.a = me then c.claim_a else c.claim_b end
    ) order by c.created_at desc)
    from public.challenges c
    join public.profiles o on o.id = case when c.a = me then c.b else c.a end
    where me in (c.a, c.b)
      and (c.status in ('pending', 'active') or (c.status = 'done' and (c.end_at > now() - interval '30 days'
           or not (case when c.a = me then c.claim_a else c.claim_b end))))
  ), '[]'::jsonb);
end;
$$;

-- Animation « défi lancé » vue.
create or replace function public.evo_ch_seen(cid uuid)
returns void language sql security definer set search_path = public as $$
  update public.challenges set seen_a = seen_a or a = auth.uid(), seen_b = seen_b or b = auth.uid()
  where id = cid and auth.uid() in (a, b);
$$;

-- Récupérer la récompense une seule fois : renvoie le résultat, ou null si déjà récupérée.
create or replace function public.evo_ch_claim(cid uuid)
returns text language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); c record;
begin
  select * into c from public.challenges where id = cid and status = 'done' and me in (a, b) for update;
  if not found then return null; end if;
  if (me = c.a and c.claim_a) or (me = c.b and c.claim_b) then return null; end if;
  update public.challenges set claim_a = claim_a or me = c.a, claim_b = claim_b or me = c.b where id = cid;
  return case when c.winner is null then 'draw' when c.winner = me then 'win' else 'lose' end;
end;
$$;

revoke all on function public.evo_ch_close() from public, anon;
revoke all on function public.evo_ch_create(uuid, text, int) from public, anon;
revoke all on function public.evo_ch_respond(uuid, boolean) from public, anon;
revoke all on function public.evo_ch_list() from public, anon;
revoke all on function public.evo_ch_seen(uuid) from public, anon;
revoke all on function public.evo_ch_claim(uuid) from public, anon;
grant execute on function public.evo_ch_create(uuid, text, int) to authenticated;
grant execute on function public.evo_ch_respond(uuid, boolean) to authenticated;
grant execute on function public.evo_ch_list() to authenticated;
grant execute on function public.evo_ch_seen(uuid) to authenticated;
grant execute on function public.evo_ch_claim(uuid) to authenticated;
