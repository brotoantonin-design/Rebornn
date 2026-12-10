-- =========================================================
-- Evo : corrections de l'audit du 10 décembre. Se relance sans danger.
-- 1) Notifications : la file est vidée toutes les 5 minutes (aucune notification bloquée)
-- 2) Rappel d'eau à 10 h, 14 h et 18 h, heure de Paris, été comme hiver
-- 3) Index sur les liens entre tables (requêtes rapides quand il y aura du monde)
-- 4) Les fonctions de déclencheur ne sont plus appelables par les visiteurs non connectés
-- =========================================================

-- 1) Vidage de sécurité de la file des notifications
select cron.unschedule(jobid) from cron.job where jobname = 'evo-push-drain';
select cron.schedule('evo-push-drain', '*/5 * * * *', $$select public.evo_push_poke() where exists (select 1 from public.push_queue)$$);

-- 2) Rappel d'eau : la tâche tourne chaque heure de 7 h à 18 h UTC et n'envoie qu'à 10 h, 14 h et 18 h à Paris
select cron.unschedule(jobid) from cron.job where jobname = 'evo-eau';
select cron.schedule('evo-eau', '0 7-18 * * *', $$
  insert into public.push_queue (user_id, title, body, url, tag)
  select distinct s.user_id, '💧 Pense à boire', 'Un verre d''eau maintenant, et note-le dans Nutrition.', '?n=eau', 'eau'
  from public.push_subs s join public.push_prefs p on p.user_id = s.user_id
  where p.eau and extract(hour from now() at time zone 'Europe/Paris') in (10, 14, 18);
  select public.evo_push_poke() where exists (select 1 from public.push_queue);
$$);

-- 3) Index sur les clés étrangères (créés seulement si la table et la colonne existent)
do $$
declare r record;
begin
  for r in select * from (values
    ('friendships','addressee'), ('soc_blocks','blocked'), ('soc_likes','user_id'), ('soc_story_views','viewer'),
    ('soc_reports','post_id'), ('soc_reports','reporter'), ('soc_reports','target_user'), ('soc_reports','story_id'),
    ('soc_convs','u2'), ('soc_convs','owner'), ('soc_msgs','post_id'), ('push_queue','user_id'), ('soc_close','friend')
  ) as t(tbl, col) loop
    if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = r.tbl and column_name = r.col) then
      execute format('create index if not exists %I on public.%I (%I)', r.tbl || '_' || r.col || '_idx', r.tbl, r.col);
    end if;
  end loop;
end $$;

-- 4) Fonctions de déclencheur : réservées à la base
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.prorettype = 'trigger'::regtype loop
    execute format('revoke execute on function %s from public, anon, authenticated', f.sig);
  end loop;
end $$;

select 'ok' as statut;
