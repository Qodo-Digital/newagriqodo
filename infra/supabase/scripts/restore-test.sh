#!/usr/bin/env bash
# ============================================================================
# restore-test.sh — Restaure la dernière sauvegarde dans une base jetable
# et vérifie qu'elle est exploitable.
# ============================================================================
# Une sauvegarde jamais restaurée n'est pas une sauvegarde. Ce script est le
# seul contrôle qui prouve que les fichiers de /var/backups valent quelque
# chose. À lancer au moins une fois par mois :
#
#   sudo crontab -e
#     30 4 1 * * /opt/newagri/infra/supabase/scripts/restore-test.sh
#
# Il ne touche jamais la base de production : tout se passe dans un conteneur
# Postgres temporaire, détruit à la sortie quel qu'en soit le motif.
#
# Usage :
#   ./restore-test.sh                      # dernière sauvegarde locale
#   ./restore-test.sh /chemin/vers/x.sql.gz
#   SOURCE=remote ./restore-test.sh        # récupère depuis rclone d'abord
# ============================================================================

set -Eeuo pipefail

BACKUP_DIR=${BACKUP_DIR:-/var/backups/newagri-supabase}
PG_IMAGE=${PG_IMAGE:-postgres:15-alpine}
CONTAINER=newagri-restore-test-$$
SOURCE=${SOURCE:-local}
RCLONE_REMOTE=${RCLONE_REMOTE:-}
[[ -f /etc/default/newagri-backup ]] && . /etc/default/newagri-backup

TAG=newagri-restore-test
log() { logger -t "$TAG" -- "$*"; echo "[$(date -Iseconds)] $*"; }
die() { log "ÉCHEC : $*"; exit 1; }

TMPDIR_LOCAL=$(mktemp -d)
cleanup() {
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  rm -rf "$TMPDIR_LOCAL"
}
trap cleanup EXIT

# --- 1. Choisir la sauvegarde à tester -------------------------------------
if [[ $# -ge 1 ]]; then
  DUMP=$1
elif [[ "$SOURCE" == "remote" ]]; then
  [[ -n "$RCLONE_REMOTE" ]] || die "RCLONE_REMOTE non défini"
  # Tester la copie distante est plus probant : c'est elle qui servira le
  # jour où le serveur a disparu.
  latest=$(rclone lsf "$RCLONE_REMOTE/" --include 'supabase-*.sql.gz' | sort | tail -1)
  [[ -n "$latest" ]] || die "aucune sauvegarde sur $RCLONE_REMOTE"
  log "récupération de $latest depuis $RCLONE_REMOTE"
  rclone copy "$RCLONE_REMOTE/$latest" "$TMPDIR_LOCAL/" || die "récupération échouée"
  DUMP="$TMPDIR_LOCAL/$latest"
else
  DUMP=$(find "$BACKUP_DIR" -name 'supabase-*.sql.gz' | sort | tail -1)
  [[ -n "$DUMP" ]] || die "aucune sauvegarde dans $BACKUP_DIR"
fi
[[ -f "$DUMP" ]] || die "introuvable : $DUMP"

AGE_H=$(( ( $(date +%s) - $(stat -c %Y "$DUMP" 2>/dev/null || stat -f %m "$DUMP") ) / 3600 ))
log "sauvegarde testée : $(basename "$DUMP") ($(du -h "$DUMP" | cut -f1), ${AGE_H} h)"
(( AGE_H < 48 )) || log "ATTENTION : la sauvegarde a plus de 48 h — le cron tourne-t-il ?"

# --- 2. Base jetable -------------------------------------------------------
log "démarrage d'un Postgres temporaire ($PG_IMAGE)"
docker run -d --rm --name "$CONTAINER" \
  -e POSTGRES_PASSWORD=restoretest \
  "$PG_IMAGE" >/dev/null || die "impossible de démarrer $PG_IMAGE"

for i in $(seq 1 30); do
  docker exec "$CONTAINER" pg_isready -U postgres >/dev/null 2>&1 && break
  sleep 1
  (( i == 30 )) && die "Postgres temporaire n'a jamais été prêt"
done

# Les rôles Supabase n'existent pas dans une image nue. Le dump est en
# --no-owner, mais les GRANT nommant ces rôles échoueraient : on les crée
# à vide, sans mot de passe ni droit particulier.
docker exec -i "$CONTAINER" psql -U postgres -q <<'SQL'
do $$
declare r text;
begin
  foreach r in array array['anon','authenticated','service_role',
                           'authenticator','supabase_auth_admin',
                           'supabase_storage_admin','supabase_admin']
  loop
    if not exists (select 1 from pg_roles where rolname = r) then
      execute format('create role %I nologin', r);
    end if;
  end loop;
end $$;
SQL

# --- 3. Restauration -------------------------------------------------------
log "restauration en cours"
# stdout de psql est jeté : le dump contient des SELECT (set_config) dont
# le résultat n'apporte rien. Seul stderr est conservé pour le diagnostic.
if ! gzip -dc "$DUMP" | docker exec -i "$CONTAINER" psql -U postgres -v ON_ERROR_STOP=1 -q postgres \
     >"$TMPDIR_LOCAL/out" 2>"$TMPDIR_LOCAL/err"; then
  log "--- erreurs psql ---"; tail -20 "$TMPDIR_LOCAL/err"
  die "la restauration a échoué — cette sauvegarde est inutilisable"
fi

# --- 4. La base restaurée est-elle exploitable ? --------------------------
log "contrôle du contenu restauré"
q() { docker exec "$CONTAINER" psql -U postgres -tAc "$1" postgres; }

TABLES=$(q "select count(*) from information_schema.tables where table_schema='public'")
(( TABLES >= 14 )) || die "seulement $TABLES tables dans public, 14 attendues"

RLS=$(q "select count(*) from pg_tables where schemaname='public' and rowsecurity")
(( RLS >= 14 )) || die "seulement $RLS tables avec RLS active, 14 attendues"

POL=$(q "select count(*) from pg_policies where schemaname='public'")
(( POL >= 29 )) || die "seulement $POL politiques RLS, 29 attendues"

FN=$(q "select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname in ('is_farm_member','is_farm_admin','accept_farm_invitation')")
(( FN == 3 )) || die "fonctions de sécurité manquantes ($FN/3)"

FARMS=$(q "select count(*) from public.farms")
PARCELS=$(q "select count(*) from public.parcels")
IV=$(q "select count(*) from public.interventions")

log "restauration valide : $TABLES tables, $RLS avec RLS, $POL politiques, 3 fonctions de sécurité"
log "données : $FARMS exploitations, $PARCELS parcelles, $IV interventions"

if (( FARMS == 0 )); then
  log "ATTENTION : aucune exploitation dans la sauvegarde. Structure correcte, mais base vide."
fi

log "test de restauration réussi"
