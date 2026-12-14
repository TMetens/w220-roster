# [W] W220 Roster : mise en ligne (gratuit, environ 15 min)

Le site tient en 2 fichiers :
- `index.html` : le site (en anglais)
- `schema.sql` : la base de données

## 1. Créer la base de données (Supabase, gratuit)
1. Va sur https://supabase.com et crée un compte (avec GitHub ou un e-mail).
2. Clique sur **New project**. Donne-lui un nom (`warpath`), choisis un mot de passe et la région **Europe (Paris ou Frankfurt)**.
3. Quand le projet est prêt, ouvre **SQL Editor**, puis **New query**. Colle tout le contenu de `schema.sql` et clique sur **Run**.
4. Va dans **Project Settings**, puis **API** (ou **Data API**). Copie :
   - le **Project URL** (`https://xxxx.supabase.co`)
   - la clé **anon public** (ou **publishable key**)

## 2. Brancher le site sur la base
Ouvre `index.html` avec un éditeur de texte (Bloc-notes ou VS Code). Tout en haut du script, remplace :
```
const SUPABASE_URL = "PASTE_YOUR_SUPABASE_URL_HERE";
const SUPABASE_ANON_KEY = "PASTE_YOUR_SUPABASE_ANON_KEY_HERE";
```
par tes deux valeurs. La clé « anon » est faite pour être publique : la base est protégée, et personne ne peut écrire autrement que par le formulaire.

## 3. Mettre en ligne (Netlify, gratuit)
1. Va sur https://app.netlify.com/drop.
2. Glisse le **dossier** qui contient `index.html`.
3. Le site est en ligne. Crée un compte Netlify pour le garder (sinon il disparaît au bout d'une heure). Dans **Site configuration**, tu peux changer le nom, par exemple `warpath-roster.netlify.app`.

Pour faire une mise à jour plus tard, retourne dans le site sur Netlify, onglet **Deploys**, et glisse à nouveau le dossier.

## Gérer le site (admin)
Tout se fait dans Supabase, menu **Table Editor** :
- **unit_types** : la liste des types d'unités du menu déroulant. Tu peux renommer, ajouter ou supprimer un type, et `sort_order` règle l'ordre d'affichage. Un type déjà choisi par un joueur ne peut pas être supprimé : renomme-le plutôt.
- **players** : corriger ou supprimer un joueur (ses unités partent avec lui).
- **player_secrets** : si un joueur a perdu son lien, copie son `edit_token` et envoie-lui `https://ton-site.netlify.app/#/edit/` suivi du token.
- **settings** : `max_players` (180 par défaut).

## Bon à savoir
- Le projet Supabase gratuit se **met en pause après 7 jours sans visite**. Il suffit de cliquer sur « Restore » dans Supabase. Avec une alliance active, ça ne devrait pas arriver.
- Pas de compte joueur : chacun reçoit un **lien secret** pour modifier son profil. Le site le retient aussi sur son téléphone ou son PC (bouton « My profile »).
