#!/usr/bin/env bash
# ============================================================================
# env-to-1password.sh — Crée un élément 1Password depuis un fichier .env
# ============================================================================
# Générique : utilisable pour n'importe quel dépôt Qodo.
#
# Le .env est lu sur l'entrée standard, jamais écrit sur le disque. Chaque
# CLÉ=valeur devient un champ du même nom. Les clés dont le nom contient
# PASSWORD, SECRET, KEY, TOKEN ou PASS sont marquées « concealed » ; les
# autres restent en texte lisible (domaines, URLs, identifiants SMTP).
#
# Usage — depuis un .env distant, sans le poser sur ta machine :
#   ssh ubuntu@83.228.247.77 'cat /opt/newagri/infra/supabase/.env' \
#     | ./env-to-1password.sh "Qodo Infra" newagriqodo-prod
#
# Usage — depuis un .env local :
#   ./env-to-1password.sh "Qodo Infra" qodo-clock-prod < ../../.env
#
# Prévisualiser sans rien créer (valeurs tronquées) :
#   ... | DRY_RUN=1 ./env-to-1password.sh "Qodo Infra" newagriqodo-prod
#
# Après création : supprimer le .env du serveur et le régénérer à la demande
# avec `op inject`. Un secret qui dort sur un disque est un secret de trop.
# ============================================================================

set -Eeuo pipefail

VAULT=${1:-}
TITLE=${2:-}
ACCOUNT=${OP_ACCOUNT:-hofer-groupe.1password.com}
DRY_RUN=${DRY_RUN:-}

if [[ -z "$VAULT" || -z "$TITLE" ]]; then
  echo "usage: $0 <coffre> <titre> [< fichier.env]" >&2
  exit 1
fi
command -v op >/dev/null || { echo "ERREUR: CLI op absente" >&2; exit 1; }
[[ ! -t 0 ]] || { echo "ERREUR: rien sur l'entrée standard — voir l'en-tête du script" >&2; exit 1; }

fields=()
skipped=0
while IFS='=' read -r key value; do
  # Ignore commentaires, lignes vides, valeurs vides et clés non conformes.
  [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ ]] || { [[ -n "${key// }" ]] && skipped=$((skipped+1)); continue; }
  [[ -n "$value" ]] || { skipped=$((skipped+1)); continue; }

  # Retire un éventuel guillemetage simple ou double.
  value="${value%\"}"; value="${value#\"}"
  value="${value%\'}"; value="${value#\'}"

  if [[ "$key" =~ (PASSWORD|SECRET|KEY|TOKEN|PASS)$ || "$key" =~ (PASSWORD|SECRET|TOKEN) ]]; then
    fields+=("${key}[concealed]=${value}")
    kind=masqué
  else
    fields+=("${key}[text]=${value}")
    kind=texte
  fi
  printf '  %-26s %-8s %s… (%s car.)\n' "$key" "$kind" "${value:0:4}" "${#value}" >&2
done

(( ${#fields[@]} > 0 )) || { echo "ERREUR: aucun champ exploitable" >&2; exit 1; }
echo >&2
echo "${#fields[@]} champs, $skipped ligne(s) ignorée(s)" >&2

if [[ -n "$DRY_RUN" ]]; then
  echo "DRY_RUN — rien n'a été créé." >&2
  exit 0
fi

# stdin est fermée explicitement : `op item create` interprète toute entrée
# standard branchée sur un tube comme un gabarit JSON. Sans cette
# redirection, il hérite du tube du .env et échoue sur
# "invalid JSON in piped input".
op item create \
  --category=server \
  --title="$TITLE" \
  --vault="$VAULT" \
  --account="$ACCOUNT" \
  "${fields[@]}" >/dev/null </dev/null

echo "Élément « $TITLE » créé dans « $VAULT »." >&2
echo "Vérifier :  op item get $TITLE --vault \"$VAULT\" --account $ACCOUNT" >&2
