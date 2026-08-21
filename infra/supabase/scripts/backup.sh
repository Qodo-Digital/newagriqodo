#!/usr/bin/env bash
# ============================================================================
# Sauvegarde quotidienne de la base Supabase
# ============================================================================
# Installation (une seule fois, sur le VPS) :
#   sudo install -m 755 backup.sh /opt/newagri/infra/supabase/scripts/backup.sh
#   sudo crontab -e
#     15 3 * * * /opt/newagri/infra/supabase/scripts/backup.sh
#
# Ne PAS rediriger vers un fichier de log dans le crontab : le script écrit
# lui-même dans journald, et une redirection ferait taire les alertes de cron.
#
# Trois règles tenues ici, dans cet ordre d'importance :
#   1. la sauvegarde sort du serveur — sinon elle meurt avec lui ;
#   2. l'échec est bruyant — une sauvegarde silencieusement absente est pire
#      qu'une absence de sauvegarde, parce qu'on croit en avoir une ;
#   3. le dump est vérifié — non vide, décompressable, et contenant les
#      tables attendues. Un pg_dump peut sortir 0 en écrivant un fichier
#      tronqué si le conteneur meurt en cours de route.
#
# La restauration se teste avec restore-test.sh — mensuellement, au minimum.
# ============================================================================

set -Eeuo pipefail

BACKUP_DIR=${BACKUP_DIR:-/var/backups/newagri-supabase}
RETENTION_DAYS=${RETENTION_DAYS:-14}
COMPOSE_DIR=${COMPOSE_DIR:-/opt/newagri/infra/supabase}
LOCK_FILE=${LOCK_FILE:-/var/lock/newagri-backup.lock}

# Destination hors serveur. Sans elle, le script refuse de tourner : c'est
# le seul moyen d'éviter qu'on l'oublie « provisoirement » pendant deux ans.
# Mettre RCLONE_REMOTE dans /etc/default/newagri-backup, ex. :
#   RCLONE_REMOTE=swissbackup:newagri-supabase
RCLONE_REMOTE=${RCLONE_REMOTE:-}
[[ -f /etc/default/newagri-backup ]] && . /etc/default/newagri-backup

# Adresse prévenue en cas d'échec (nécessite un MTA local ou msmtp).
ALERT_EMAIL=${ALERT_EMAIL:-admin@qodo.ch}

TAG=newagri-backup
log()  { logger -t "$TAG" -- "$*"; echo "[$(date -Iseconds)] $*"; }
die()  {
  log "ÉCHEC : $*"
  if command -v mail >/dev/null 2>&1; then
    printf 'Sauvegarde NewagriQodo en échec sur %s\n\n%s\n' "$(hostname)" "$*" \
      | mail -s "[ALERTE] Sauvegarde NewagriQodo en échec" "$ALERT_EMAIL" || true
  fi
  exit 1
}
trap 'die "interrompu ligne $LINENO"' ERR

# Un seul exemplaire à la fois : deux pg_dump concurrents saturent le disque.
exec 9>"$LOCK_FILE"
flock -n 9 || die "une sauvegarde est déjà en cours"

[[ -n "$RCLONE_REMOTE" ]] || die "RCLONE_REMOTE non défini — une sauvegarde qui reste sur le serveur ne protège de rien. Voir /etc/default/newagri-backup."
command -v rclone >/dev/null 2>&1 || die "rclone absent — installer avec : curl https://rclone.org/install.sh | sudo bash"

mkdir -p "$BACKUP_DIR"
cd "$COMPOSE_DIR"

TS=$(date -u +%Y%m%d-%H%M%S)
FILE="$BACKUP_DIR/supabase-$TS.sql.gz"

# --- 1. Dump ---------------------------------------------------------------
log "dump Postgres -> $FILE"
# --clean --if-exists : le dump est rejouable sur une base non vide.
# --no-owner : les rôles n'existent pas forcément sur la cible de restauration.
docker compose exec -T db pg_dump -U postgres --clean --if-exists --no-owner postgres \
  | gzip -9 > "$FILE" \
  || die "pg_dump a échoué"

# --- 2. Vérification -------------------------------------------------------
# pg_dump en tête de pipe peut échouer sans que gzip s'en aperçoive : on
# contrôle le résultat, pas le code de retour.
SIZE=$(stat -c %s "$FILE" 2>/dev/null || stat -f %z "$FILE")
(( SIZE > 4096 )) || die "dump anormalement petit ($SIZE octets)"

gzip -t "$FILE" || die "archive corrompue"

for t in farms farm_members parcels interventions; do
  gzip -dc "$FILE" | grep -q "public\.$t" \
    || die "table $t absente du dump — sauvegarde incomplète"
done
log "dump vérifié ($(du -h "$FILE" | cut -f1), 4 tables témoins présentes)"

# --- 3. Copie hors serveur -------------------------------------------------
# C'est l'étape qui compte. Un échec ici est un échec de la sauvegarde.
rclone copy "$FILE" "$RCLONE_REMOTE/" --checksum \
  || die "copie vers $RCLONE_REMOTE échouée"
rclone lsf "$RCLONE_REMOTE/$(basename "$FILE")" >/dev/null \
  || die "fichier absent de $RCLONE_REMOTE après copie"
log "copie hors serveur confirmée sur $RCLONE_REMOTE"

# --- 4. Rotation locale ----------------------------------------------------
# Uniquement en local : la rétention distante est gérée côté fournisseur,
# pour qu'une compromission du VPS ne puisse pas effacer l'historique.
find "$BACKUP_DIR" -name 'supabase-*.sql.gz' -mtime +"$RETENTION_DAYS" -delete
log "rotation locale : $(find "$BACKUP_DIR" -name 'supabase-*.sql.gz' | wc -l) fichiers conservés"

log "sauvegarde terminée"
