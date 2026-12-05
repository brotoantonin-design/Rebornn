# Evo

Appli de musculation en un seul fichier (`index.html`), hébergée sur GitHub Pages :
https://brotoantonin-design.github.io/Rebornn/

Espace d'administration (privé) : https://brotoantonin-design.github.io/Rebornn/admin.html

## Contenu du dépôt

| Fichier | Rôle |
|---|---|
| `index.html` | L'appli complète (code, images, carte des muscles). C'est le fichier principal. |
| `sw.js` | Mode hors connexion : permet à l'appli de s'ouvrir sans réseau et prévient quand une nouvelle version est en ligne. Doit rester à côté de `index.html`. |
| `manifest.webmanifest`, `icon-192.png`, `icon-512.png` | Fiche d'installation de l'appli (nom, icône, plein écran) : permet sur Android d'installer Evo comme une vraie appli. À garder à côté de `index.html`. |
| `admin.html` | **Evo Admin** : tableau de bord, gestion des comptes et lecture des avis. Accessible seulement aux comptes admin. |
| `supabase/evo_supabase.sql` | Script de la base de données en ligne (comptes, sauvegarde, amis, classement). Se relance sans danger. |
| `supabase/evo_admin.sql` | Script de l'espace admin et de la table des avis (`feedback`). Se relance sans danger. |
| `supabase/evo_usage.sql` | Compteurs de l'espace admin : photos Gemini restantes et temps avant la pause Supabase. Se relance sans danger. |
| `supabase/food-scan.ts` | Copie de la fonction Supabase `food-scan` (analyse photo des repas avec Gemini, et journal des analyses pour le compteur de l'admin). La version en service est celle déployée dans Supabase. |
| `QR_Evo_appli.png` | QR code qui ouvre l'appli, à partager. |
| `source/index_lisible.html` | La même appli en version lisible (non compressée), pour la modifier. |
| `source/admin_lisible.html` | La même page admin en version lisible, pour la modifier. |
| `source/build.py` | Script qui fabrique `index.html` et `admin.html` (compressés) à partir des versions lisibles. |
| `README.md` | Ce fichier. |

Les anciens fichiers `muscles.json`, `muscles.bin` et `ecorche.glb` (ancien modèle 3D) ne sont plus utilisés : tu peux les supprimer du dépôt s'ils y sont.

## Modifier l'appli

On part de `source/index_lisible.html` (ou `source/admin_lisible.html`), puis on relance :
`python3 source/build.py source/index_lisible.html index.html`
`python3 source/build.py source/admin_lisible.html admin.html`
Le script compresse le code et inscrit automatiquement un numéro de version (date et heure) : c'est lui qui déclenche le bandeau « Nouvelle version d'Evo » chez les utilisateurs.

## Mettre à jour l'appli

1. Sur GitHub, ouvre le dépôt **Rebornn**.
2. **Add file › Upload files**, glisse les fichiers (en gardant les dossiers `source` et `supabase`), puis **Commit changes**.
3. Attends 1 à 2 minutes, puis recharge l'appli (sur téléphone : ferme-la complètement et rouvre-la).

Les données des utilisateurs sont stockées dans leur téléphone, pas dans le dépôt : une mise à jour ne les efface pas. L'appli garde en plus une copie de secours et la restaure toute seule si les données deviennent illisibles. Avec un compte, la progression est aussi sauvegardée en ligne.

## Supabase (compte, amis, classement, avis)

- Le projet est déjà relié : l'URL et la clé publique sont dans `index.html`.
- La colonne `stats` doit exister (photos des amis, volume, records partagés, dernière séance). Si ce n'est pas fait : SQL Editor › coller la dernière ligne de `supabase/evo_supabase.sql` › Run.
- Dans Authentication, l'option « Confirm email » doit être désactivée.
- Ne jamais mettre dans le dépôt le mot de passe de la base ni la clé secrète (`sb_secret_…` / `service_role`).
- En offre gratuite, un projet sans activité pendant une semaine est mis en pause : il se relance depuis le tableau de bord Supabase.

## Evo Admin (mise en route, une seule fois)

1. Supabase › **SQL Editor** › colle tout `supabase/evo_admin.sql` › **Run**. Ça crée aussi la table `feedback` qui reçoit les avis envoyés depuis l'appli (Profil › Donner mon avis).
2. Crée-toi un compte dans l'appli si ce n'est pas déjà fait (Profil › Compte Evo).
3. Dans SQL Editor, colle cette ligne avec **ton** email, puis **Run** :
   `insert into public.admins (user_id) select id from auth.users where email = 'ton.email@exemple.com' on conflict do nothing;`
4. Ouvre `…/Rebornn/admin.html` et connecte-toi avec ce compte.

Ce que permet l'espace admin :
- **Tableau de bord** : inscrits, actifs, séances, amitiés, note moyenne, courbes des 30 derniers jours, top XP, et deux compteurs (lancer `supabase/evo_usage.sql` une fois) : photos Gemini restantes aujourd'hui et temps restant avant la mise en pause du projet Supabase gratuit.
- **Utilisateurs** : recherche par pseudo ou email, tri, fiche détaillée (stats, profil sportif, amis, avis), renommer un pseudo, retirer une amitié, télécharger la sauvegarde d'un compte, supprimer un compte.
- **Avis** : avis notés, bugs et idées envoyés depuis l'appli, à marquer lus ou traités, avec note interne, export CSV.

Sécurité : la page ne contient que la clé publique. C'est la base qui vérifie que le compte connecté est dans la table `admins` ; un compte normal qui ouvre `admin.html` voit « Accès refusé » et ne peut rien lire. Pour ajouter un autre admin, refais l'étape 3 avec son email. Pour en retirer un : `delete from public.admins where user_id = (select id from auth.users where email = '…');`
