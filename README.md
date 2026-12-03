# Evo

Appli de musculation en un seul fichier (`index.html`), hébergée sur GitHub Pages :
https://brotoantonin-design.github.io/Rebornn/

## Contenu du dépôt

| Fichier | Rôle |
|---|---|
| `index.html` | L'appli complète (code, images, carte des muscles, sons). C'est le seul fichier indispensable. |
| `supabase/evo_supabase.sql` | Script de la base de données en ligne (comptes, sauvegarde, amis, classement). À garder comme référence ; il se relance sans danger. |
| `QR_Evo_appli.png` | QR code qui ouvre l'appli, à partager. |
| `source/index_lisible.html` | La même appli en version lisible (non compressée), pour la modifier. |
| `source/build.py` | Script qui fabrique `index.html` (compressé) à partir de la version lisible. |
| `README.md` | Ce fichier. |

Les anciens fichiers `muscles.json`, `muscles.bin` et `ecorche.glb` (ancien modèle 3D) ne sont plus utilisés : tu peux les supprimer du dépôt s'ils y sont.

## Version allégée

`index.html` est la version compressée : code mort retiré (ancien modèle 3D, évolution d'Axo, traduction anglaise), styles inutilisés supprimés, dessins de la carte des muscles en WebP. Pour la modifier, on part de `source/index_lisible.html`, puis on relance `python3 source/build.py source/index_lisible.html index.html`.

## Mettre à jour l'appli

1. Sur GitHub, ouvre le dépôt **Rebornn**.
2. **Add file › Upload files**, glisse les fichiers, puis **Commit changes**.
3. Attends 1 à 2 minutes, puis recharge l'appli (sur téléphone : ferme-la complètement et rouvre-la).

## Supabase (compte, amis, classement)

- Le projet est déjà relié : l'URL et la clé publique sont dans `index.html`.
- La colonne `stats` doit exister (photos des amis, volume et records du duel). Si ce n'est pas fait : SQL Editor → coller la dernière ligne de `supabase/evo_supabase.sql` (`alter table … add column if not exists stats …`) → Run.
- Dans Authentication, l'option « Confirm email » doit être désactivée.
- Ne jamais mettre dans le dépôt le mot de passe de la base ni la clé secrète (`sb_secret_…` / `service_role`).
- En offre gratuite, un projet sans activité pendant une semaine est mis en pause : il se relance depuis le tableau de bord Supabase.
