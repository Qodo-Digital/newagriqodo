# Runbook — exploitation Supabase auto-hébergé

Serveur : VPS Infomaniak, `83.228.247.77`
Passerelle : `supabase.newagri.qodo.ch`
Application : `https://agri.qodo.ch` (Vercel)
Racine sur le VPS : `/opt/newagri/infra/supabase`

Ce fichier ne décrit que des commandes exécutables. Tout ce qui ne peut pas
être vérifié par une commande n'a pas sa place ici — c'est ce qui a permis
à `deploy-app.yml` d'affirmer pendant trois mois un déploiement qui n'existait pas.

---

## 1. Réparer la connexion application ↔ base — À FAIRE EN PREMIER

**Symptôme** : l'application se charge, le mode démo fonctionne, mais aucune
donnée réelle ne s'affiche et la connexion échoue.

**Diagnostic** (depuis n'importe quelle machine, sans SSH) :

```bash
infra/supabase/scripts/check-prod.sh
```

Deux causes indépendantes, constatées le 21 août 2026.

### 1a. Origines CORS sur l'ancien domaine

`kong.yml` et le `Caddyfile` autorisaient `https://newagri.qodo.ch`, alors que
l'application est servie depuis `https://agri.qodo.ch` depuis le renommage.
Le navigateur rejette toutes les réponses. Aucun service ne tombe, aucun log
ne rougit.

Les deux fichiers lisent désormais `APP_DOMAIN`. Sur le VPS :

```bash
cd /opt/newagri/infra/supabase

# 1. Déclarer le domaine réellement servi
grep -q '^APP_DOMAIN=' .env && sed -i 's|^APP_DOMAIN=.*|APP_DOMAIN=agri.qodo.ch|' .env \
                            || echo 'APP_DOMAIN=agri.qodo.ch' >> .env
grep -q '^SUPABASE_DOMAIN=' .env || echo 'SUPABASE_DOMAIN=supabase.newagri.qodo.ch' >> .env

# 2. Régénérer la configuration Kong et redémarrer la passerelle
./scripts/render-kong.sh
docker compose up -d --force-recreate kong

# 3. Recharger Caddy avec les variables
sudo systemctl set-environment APP_DOMAIN=agri.qodo.ch SUPABASE_DOMAIN=supabase.newagri.qodo.ch
sudo systemctl restart caddy
```

> Caddy lit `{$APP_DOMAIN}` au démarrage. Pour que ce soit durable après
> reboot, mettre les deux variables dans un `EnvironmentFile=` du service
> systemd plutôt que via `set-environment`.

### 1b. La clé anon livrée n'est pas celle déclarée dans Kong

Kong répond `401 Invalid authentication credentials` sur toutes les routes :
la clé présente dans le bundle Vercel et `SUPABASE_ANON_KEY` du serveur ont
divergé.

**Le serveur fait foi** — sa clé est signée avec le `JWT_SECRET` que GoTrue
utilise. Reconstruire l'application avec la clé du serveur, jamais l'inverse.

```bash
# Sur le VPS — lire la clé de référence
grep '^SUPABASE_ANON_KEY=' /opt/newagri/infra/supabase/.env | cut -d= -f2-
```

Reporter cette valeur dans Vercel → projet `app` → Settings → Environment
Variables → `VITE_SUPABASE_ANON_KEY`, puis redéployer.

> Ne jamais placer `SUPABASE_SERVICE_KEY` dans Vercel : elle contourne le RLS
> et tout ce qui part vers le navigateur est public. Elle n'est utilisée nulle
> part dans `app/src` — la supprimer est le geste le plus sûr.

### Vérifier

```bash
infra/supabase/scripts/check-prod.sh   # doit sortir 0, six contrôles verts
```

---

## 2. Sauvegardes

### Installation, une seule fois

```bash
# rclone, pour sortir les sauvegardes du serveur
curl https://rclone.org/install.sh | sudo bash
rclone config          # créer un remote S3, ex. Infomaniak Swiss Backup

sudo tee /etc/default/newagri-backup >/dev/null <<'EOF'
RCLONE_REMOTE=swissbackup:newagri-supabase
ALERT_EMAIL=admin@qodo.ch
EOF
sudo chmod 600 /etc/default/newagri-backup

sudo crontab -e
# 15 3 * * *   /opt/newagri/infra/supabase/scripts/backup.sh
# 30 4 1 * *   /opt/newagri/infra/supabase/scripts/restore-test.sh
```

`backup.sh` **refuse de tourner** sans `RCLONE_REMOTE`. C'est délibéré : une
sauvegarde qui reste sur le serveur disparaît avec lui, et le push distant
était commenté depuis la mise en service.

Pas de redirection vers un fichier dans le crontab : le script écrit dans
journald et envoie un courriel en cas d'échec. Une redirection ferait taire
l'alerte de cron.

### Contrôler

```bash
journalctl -t newagri-backup --since '2 days ago'
rclone lsf swissbackup:newagri-supabase/ | tail -5
sudo /opt/newagri/infra/supabase/scripts/backup.sh    # à la demande
```

### Restaurer

Test mensuel, dans un conteneur jetable, sans toucher la production :

```bash
sudo /opt/newagri/infra/supabase/scripts/restore-test.sh              # copie locale
sudo SOURCE=remote /opt/newagri/infra/supabase/scripts/restore-test.sh  # copie distante
```

Tester la **copie distante** au moins une fois par trimestre : c'est elle qui
servira le jour où le serveur a disparu.

Le script vérifie que la base restaurée contient 14 tables, 14 avec RLS
active, 29 politiques et les 3 fonctions de sécurité. Ces chiffres sont
mesurés, pas déclarés — les mettre à jour ici quand une migration en ajoute.

### Restauration réelle en production

```bash
cd /opt/newagri/infra/supabase
docker compose stop auth rest storage          # couper les écritures
gzip -dc /var/backups/newagri-supabase/supabase-AAAAMMJJ-HHMMSS.sql.gz \
  | docker compose exec -T db psql -U postgres -v ON_ERROR_STOP=1 postgres
docker compose start auth rest storage
./scripts/check-prod.sh
```

---

## 3. Mise à jour des images

Les images ont été figées à juillet 2024. GoTrue détient les mots de passe :
c'est la première à rattraper.

```bash
cd /opt/newagri/infra/supabase
sudo ./scripts/backup.sh                # toujours avant
docker compose pull
docker compose up -d
docker compose ps                       # tous en running
./scripts/check-prod.sh
```

Retour arrière : remettre les tags précédents dans `docker-compose.yml`,
`docker compose up -d`, et restaurer la base si une migration GoTrue est passée.

---

## 4. Ce qui reste à faire

- `realtime` est désactivé (`docker-compose.yml`, commenté) : ne pas le
  réactiver sans passer en `>= v2.34`, la raison est écrite sur place.
- `supabase_admin` est créé en `superuser` par `sql/init-roles.sql`. Ses deux
  seuls consommateurs sont `realtime` (éteint) et `postgres-meta` (interface
  Studio). Aucun n'est nécessaire en production : le retirer ouvre la porte à
  un Postgres infogéré, qui n'accorde jamais le superuser.
- Le schéma ne requiert **aucune extension** : `pgcrypto` n'est chargé que
  pour `gen_random_uuid()`, natif depuis Postgres 15. Vérifié en rejouant les
  6 migrations sur une image `postgres:15-alpine` nue.
- Postgres 15 est en fin de support en **novembre 2027**.

---

## 5. Secrets — 1Password

Aucun secret ne doit exister en clair sur un disque, ni dans un dépôt, ni
dans un gestionnaire de variables d'environnement d'hébergeur. Les fichiers
`.env.op` sont versionnés et ne contiennent que des références `op://`.

### Installation, une seule fois par machine

```bash
brew install 1password-cli
# Puis dans l'app 1Password : Réglages -> Développeur
#   -> « Intégrer à l'interface de ligne de commande 1Password »
op whoami          # doit répondre sans demander de mot de passe
```

### Structure attendue

Coffre **Infra Qodo**, un élément par environnement :

| Élément | Contient |
|---|---|
| `NewagriQodo — Supabase prod` | `POSTGRES_PASSWORD`, `JWT_SECRET`, `SUPABASE_ANON_KEY`, `SUPABASE_SERVICE_KEY`, `SMTP_*` |
| `NewagriQodo — Supabase recette` | les mêmes, valeurs distinctes |

`SUPABASE_ANON_KEY` n'apparaît qu'**une fois**, et `app/.env.op` pointe sur
la même référence que `infra/supabase/.env.op`. C'est la divergence entre ces
deux valeurs qui a coupé la production en août 2026 : une source unique rend
la panne impossible.

### Usage

```bash
# Local — rien n'est écrit sur le disque
op run --env-file=app/.env.op -- npm run dev
op run --env-file=infra/supabase/.env.op -- docker compose up -d

# VPS — rendre un .env réel au moment du déploiement
op inject -i infra/supabase/.env.op -o infra/supabase/.env
chmod 600 infra/supabase/.env
```

### CI et VPS

Un **compte de service** 1Password par usage, avec accès en lecture seule au
seul coffre nécessaire — jamais le compte personnel :

- GitHub Actions : secret `OP_SERVICE_ACCOUNT_TOKEN`, puis
  `1password/load-secrets-action`
- VPS : `OP_SERVICE_ACCOUNT_TOKEN` dans `/etc/default/newagri-op` en 600,
  lu par le script de déploiement avant `op inject`

### Renouveler un secret

Le changer dans 1Password, rejouer `op inject` (ou redémarrer via `op run`),
puis `./scripts/check-prod.sh`. Rien à chercher dans un historique, rien à
propager à la main.
