-- Evo : classement de force par rapport aux utilisateurs du même poids (radar « Équilibre musculaire »).
-- À coller dans Supabase > SQL Editor, puis Run. Sans danger si on le relance.
--
-- Méthode, exercice par exercice :
-- 1. Force estimée = meilleure charge × (1 + répétitions / 30) (formule d'Epley, répétitions plafonnées à 12),
--    sur les 6 derniers mois (séances + records), divisée par poids^0,67 pour corriger les écarts de poids
--    (la force augmente moins vite que le poids de corps).
-- 2. Comparaison avec les utilisateurs du même genre à ± 5 kg ; si moins de 3 personnes ont fait l'exercice,
--    la tranche s'élargit à ± 10 kg puis ± 15 kg.
-- 3. Valeurs absurdes écartées (force estimée > 4 × le poids de corps).
-- 4. Renvoie, pour chaque exercice, le rang (part des utilisateurs dépassés), la médiane et le nombre de personnes.
--    Rien n'est renvoyé sous 3 personnes : impossible de retrouver les charges de quelqu'un.
-- mine = { "Squat": 4.12, … } : valeurs de l'utilisateur, calculées par l'appli de la même façon (jamais enregistrées).

drop function if exists public.evo_strength_norms(numeric, text, jsonb);

create or replace function public.evo_num(t text)
returns numeric
language sql
immutable
as $$
  select case when t ~ '^[0-9]+(\.[0-9]+)?$' and length(t) < 40 then t::numeric end;
$$;

create or replace function public.evo_strength_rank(w numeric, sx text, mine jsonb)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with lim as (
    select extract(epoch from now()) * 1000 - 182.5 * 86400000 as t0
  ),
  peers as (
    select s.user_id, s.data, evo_num(s.data->>'weight') as bw
    from saves s
    where s.user_id is distinct from auth.uid()
      and evo_num(s.data->>'weight') between 30 and 250
      and abs(evo_num(s.data->>'weight') - w) <= 15
      and coalesce(s.data->>'g', '') = coalesce(sx, '')
  ),
  lifts as (
    select p.user_id, p.bw, e->>'n' as n, evo_num(e->>'k') as k, coalesce(evo_num(e->>'r'), 1) as r
    from peers p, lim,
         jsonb_array_elements(case when jsonb_typeof(p.data->'hist') = 'array' then p.data->'hist' else '[]'::jsonb end) h,
         jsonb_array_elements(case when jsonb_typeof(h->'ex') = 'array' then h->'ex' else '[]'::jsonb end) e
    where coalesce(evo_num(h->>'t'), 0) >= lim.t0
    union all
    select p.user_id, p.bw, pr.key, evo_num(x->>'k'), 1
    from peers p, lim,
         jsonb_each(case when jsonb_typeof(p.data->'pr1') = 'object' then p.data->'pr1' else '{}'::jsonb end) pr,
         jsonb_array_elements(case when jsonb_typeof(pr.value) = 'array' then pr.value else '[]'::jsonb end) x
    where coalesce(evo_num(x->>'t'), 0) >= lim.t0
  ),
  best as (
    select l.user_id, l.n, abs(l.bw - w) as d,
           max(l.k * (1 + least(greatest(l.r, 1), 12) / 30.0)) / power(l.bw, 0.67) as v
    from lifts l
    where l.k > 0
      and l.k * (1 + least(greatest(l.r, 1), 12) / 30.0) <= 4 * l.bw
      and mine ? l.n
    group by l.user_id, l.n, l.bw
  ),
  band as (
    select n, min(b) as b
    from (
      select bs.n, v.b, count(*) filter (where bs.d <= v.b) as c
      from best bs cross join (values (5), (10), (15)) as v(b)
      group by bs.n, v.b
    ) x
    where c >= 3
    group by n
  ),
  sel as (
    select bs.n, bs.v, bd.b, evo_num(mine->>bs.n) as me
    from best bs join band bd on bd.n = bs.n
    where bs.d <= bd.b
  )
  select coalesce(jsonb_object_agg(n, jsonb_build_object('n', cnt, 'b', b, 'p', round(p, 1), 'm', round(med::numeric, 4))), '{}'::jsonb)
  from (
    select n, b, count(*) as cnt,
           100.0 * (count(*) filter (where v < me) + 0.5 * count(*) filter (where v = me)) / count(*) as p,
           percentile_cont(0.5) within group (order by v) as med
    from sel
    where me is not null
    group by n, b
  ) t;
$$;

revoke all on function public.evo_strength_rank(numeric, text, jsonb) from public;
grant execute on function public.evo_strength_rank(numeric, text, jsonb) to anon, authenticated;
