-- Evo : moyennes de force des utilisateurs de même poids (radar « Équilibre musculaire »).
-- À coller dans Supabase > SQL Editor, puis Run. Sans danger si on le relance.
--
-- Pour chaque groupe musculaire, la fonction calcule la moyenne de
--   meilleure charge estimée sur 1 répétition ÷ poids de corps
-- chez les utilisateurs du même genre qui pèsent à ± 5 kg du poids demandé.
-- Charge estimée = charge × (1 + répétitions / 30) (formule d'Epley, répétitions limitées à 20).
-- Un groupe n'est renvoyé que si au moins 3 personnes l'ont travaillé :
-- personne ne peut retrouver les charges d'un utilisateur précis.
-- gm = correspondance exercice → groupe envoyée par l'appli (liste publique de la bibliothèque).

create or replace function public.evo_strength_norms(w numeric, sx text, gm jsonb)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with peers as (
    select s.user_id, s.data, (s.data->>'weight')::numeric as bw
    from saves s
    where s.user_id is distinct from auth.uid()
      and (s.data->>'weight') ~ '^[0-9]+(\.[0-9]+)?$'
      and (s.data->>'weight')::numeric between 30 and 250
      and abs((s.data->>'weight')::numeric - w) <= 5
      and coalesce(s.data->>'g', '') = coalesce(sx, '')
  ),
  lifts as (
    select p.user_id, p.bw, e->>'n' as n,
           case when e->>'k' ~ '^[0-9]+(\.[0-9]+)?$' then (e->>'k')::numeric end as k,
           case when e->>'r' ~ '^[0-9]+(\.[0-9]+)?$' then (e->>'r')::numeric else 1 end as r
    from peers p,
         jsonb_array_elements(case when jsonb_typeof(p.data->'hist') = 'array' then p.data->'hist' else '[]'::jsonb end) h,
         jsonb_array_elements(case when jsonb_typeof(h->'ex') = 'array' then h->'ex' else '[]'::jsonb end) e
    union all
    select p.user_id, p.bw, pr.key,
           case when x->>'k' ~ '^[0-9]+(\.[0-9]+)?$' then (x->>'k')::numeric end, 1
    from peers p,
         jsonb_each(case when jsonb_typeof(p.data->'pr1') = 'object' then p.data->'pr1' else '{}'::jsonb end) pr,
         jsonb_array_elements(case when jsonb_typeof(pr.value) = 'array' then pr.value else '[]'::jsonb end) x
  ),
  best as (
    select l.user_id, gm->>l.n as g, max(l.k * (1 + least(greatest(l.r, 1), 20) / 30) / l.bw) as m
    from lifts l
    where l.k > 0 and l.k < 1000 and gm ? l.n
    group by 1, 2
  )
  select coalesce(jsonb_object_agg(g, jsonb_build_object('a', round(a, 4), 'n', n)), '{}'::jsonb)
  from (select g, avg(m) as a, count(*) as n from best group by g having count(*) >= 3) t;
$$;

revoke all on function public.evo_strength_norms(numeric, text, jsonb) from public;
grant execute on function public.evo_strength_norms(numeric, text, jsonb) to anon, authenticated;
