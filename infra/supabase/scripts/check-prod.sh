#!/usr/bin/env bash
# ============================================================================
# check-prod.sh — Vérifie de l'extérieur que l'application peut réellement
# parler à sa base. À lancer depuis n'importe quelle machine, sans accès SSH.
# ============================================================================
# Pourquoi ce script existe
# -------------------------
# Le 21 août 2026, agri.qodo.ch était en ligne, les 7 conteneurs tournaient,
# /health répondait 200 et aucun log n'était en erreur — mais l'application
# ne pouvait lire aucune donnée. Deux pannes silencieuses cumulées :
#
#   1. la clé anon du bundle livré n'était pas celle déclarée dans Kong
#      → 401 "Invalid authentication credentials" sur toutes les routes ;
#   2. les origines CORS pointaient encore sur newagri.qodo.ch après le
#      renommage en agri.qodo.ch → le navigateur rejetait les réponses.
#
# Aucun contrôle côté serveur ne pouvait les voir : il faut interroger la
# production depuis l'extérieur, avec la clé réellement livrée au navigateur.
#
# Usage :
#   ./check-prod.sh                          # cible la production
#   APP_URL=https://staging.qodo.ch ./check-prod.sh
#
# Sortie 0 si tout passe, 1 sinon. Prévu pour tourner en CI après déploiement.
# ============================================================================

set -uo pipefail

APP_URL=${APP_URL:-https://agri.qodo.ch}
APP_ORIGIN=${APP_ORIGIN:-$APP_URL}
TIMEOUT=${TIMEOUT:-15}

fail=0
pass() { printf '  \033[32mOK\033[0m   %s\n' "$1"; }
warn() { printf '  \033[33mNOTE\033[0m %s\n' "$1"; }
ko()   { printf '  \033[31mKO\033[0m   %s\n' "$1"; fail=1; }

echo "Vérification de $APP_URL"
echo

# --- 1. L'application répond ------------------------------------------------
echo "1. Application"
code=$(curl -s -o /dev/null -m "$TIMEOUT" -w '%{http_code}' "$APP_URL")
if [[ "$code" == "200" ]]; then pass "page servie (200)"
else ko "page injoignable (HTTP $code)"; echo; exit 1; fi

html=$(curl -s -m "$TIMEOUT" "$APP_URL")
bundle=$(printf '%s' "$html" | grep -oE '/assets/[^"]+\.js' | head -1)
[[ -n "$bundle" ]] && pass "bundle trouvé : $bundle" || { ko "aucun bundle JS référencé"; echo; exit 1; }

# --- 2. Le backend déclaré par le bundle ------------------------------------
echo
echo "2. Backend déclaré par le bundle livré"
js=$(curl -s -m 60 "$APP_URL$bundle")
api=$(printf '%s' "$js" | grep -oE 'https://[a-zA-Z0-9.-]*supabase[a-zA-Z0-9.-]*' | head -1)
key=$(printf '%s' "$js" | grep -oE 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9\.[A-Za-z0-9._-]+' | head -1)

[[ -n "$api" ]] && pass "API : $api" || { ko "aucune URL Supabase dans le bundle"; echo; exit 1; }
[[ -n "$key" ]] && pass "clé anon extraite du bundle" || { ko "aucune clé anon dans le bundle"; echo; exit 1; }

# --- 3. CORS : l'origine autorisée est-elle celle qui appelle ? -------------
echo
echo "3. CORS depuis $APP_ORIGIN"
acao=$(curl -s -o /dev/null -D - -m "$TIMEOUT" -X OPTIONS "$api/rest/v1/" \
  -H "Origin: $APP_ORIGIN" \
  -H 'Access-Control-Request-Method: GET' \
  -H 'Access-Control-Request-Headers: apikey' \
  | tr -d '\r' | grep -i '^access-control-allow-origin:' | cut -d' ' -f2-)

if [[ -z "$acao" ]]; then
  ko "aucun en-tête Access-Control-Allow-Origin"
elif [[ "$acao" == "$APP_ORIGIN" || "$acao" == "*" ]]; then
  pass "origine autorisée : $acao"
else
  ko "origine autorisée = $acao, mais l'app appelle depuis $APP_ORIGIN"
  ko "→ le navigateur rejettera toutes les réponses. Corriger APP_DOMAIN dans .env, puis render-kong.sh + rechargement Caddy."
fi

# --- 4. La clé livrée est-elle acceptée par la passerelle ? ----------------
echo
echo "4. Clé anon acceptée par Kong"
code=$(curl -s -o /dev/null -m "$TIMEOUT" -w '%{http_code}' \
  "$api/auth/v1/settings" -H "apikey: $key")
case "$code" in
  200) pass "GoTrue répond 200" ;;
  401) ko "401 — la clé du bundle n'est pas celle déclarée dans Kong."
       ko "→ SUPABASE_ANON_KEY du serveur et VITE_SUPABASE_ANON_KEY du build ont divergé." ;;
  *)   ko "GoTrue répond $code" ;;
esac

# --- 5. Une lecture réelle passe-t-elle ? ----------------------------------
echo
echo "5. Lecture de données"
code=$(curl -s -o /dev/null -m "$TIMEOUT" -w '%{http_code}' \
  "$api/rest/v1/cultures?select=id&limit=1" \
  -H "apikey: $key" -H "Authorization: Bearer $key")
case "$code" in
  200) pass "PostgREST répond 200 — l'application peut lire ses données" ;;
  401) ko "401 — clé refusée (voir point 4)" ;;
  404) ko "404 — table cultures absente : migrations non jouées ?" ;;
  *)   ko "PostgREST répond $code" ;;
esac

# --- 6. RLS : l'anonyme ne doit rien voir des données d'exploitation -------
echo
echo "6. Cloisonnement (RLS)"
body=$(curl -s -m "$TIMEOUT" "$api/rest/v1/farms?select=id" \
  -H "apikey: $key" -H "Authorization: Bearer $key")
if [[ "$body" == "[]" ]]; then
  pass "farms vide pour un anonyme — RLS active"
elif printf '%s' "$body" | grep -qi 'message'; then
  warn "réponse non concluante : $body"
else
  ko "un anonyme lit des exploitations — RLS non appliquée sur farms"
fi

echo
if [[ $fail -eq 0 ]]; then
  echo "Tout est vert."
else
  echo "Au moins un contrôle a échoué — l'application est dégradée ou coupée."
fi
exit $fail
