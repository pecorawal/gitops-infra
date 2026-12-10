#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  Prepara el Quay del hub para el lab y crea los Secrets que dependen de él.
#
#    ./scripts/preparar-quay.sh <kubeconfig-o-contexto-prod>
#
#  1. Si el Quay no tiene usuarios, inicializa el superusuario 'quayadmin' con una
#     contraseña aleatoria (FEATURE_USER_INITIALIZE). Si ya existe, pide un token
#     OAuth de la API (sin eco) o usa QUAY_API_TOKEN.
#  2. Crea la organización puc-lab, los repos privados pagamentos-api y
#     checkout-frontend, y los robots puc-lab+tekton (write) y puc-lab+lectura (read).
#  3. Crea los Secrets: quay-robot (puc-lab-cicd), quay-pull (puc-lab-dev en el hub
#     y puc-lab-prod en prod).
#  La contraseña y el token de quayadmin quedan SOLO en creds/quay-admin.txt (600,
#  ignorado por Git). Ningún valor se imprime.
# ---------------------------------------------------------------------------
set -euo pipefail
umask 077

PROD="${1:?indique el kubeconfig (archivo) o el contexto oc del cluster prod}"
if [[ -f "$PROD" ]]; then OC_PROD=(oc --kubeconfig "$PROD"); else OC_PROD=(oc --context "$PROD"); fi
QUAY_HOST="${QUAY_HOST:-registry-quay-quay-enterprise.apps.aro.cluster.p5ls7.canadacentral.aroapp-hcp.io}"
ORG=puc-lab; REPOS=(pagamentos-api checkout-frontend)
RAIZ="$(cd "$(dirname "$0")/.." && pwd)"; CREDS="$RAIZ/creds/quay-admin.txt"
API="https://$QUAY_HOST/api/v1"

# ── 1. token de administrador ───────────────────────────────────────────────
if [[ -z "${QUAY_API_TOKEN:-}" && -f "$CREDS" ]]; then
  QUAY_API_TOKEN=$(sed -n 's/^QUAY_API_TOKEN=//p' "$CREDS")
fi
if [[ -z "${QUAY_API_TOKEN:-}" ]]; then
  PW=$(openssl rand -base64 24 | tr -d '/+=' | cut -c1-20)
  R=$(curl -s -X POST "$API/user/initialize" -H 'Content-Type: application/json' \
      --data "{\"username\":\"quayadmin\",\"password\":\"$PW\",\"email\":\"quayadmin@example.com\",\"access_token\":true}")
  QUAY_API_TOKEN=$(jq -r '.access_token // empty' <<<"$R")
  if [[ -n "$QUAY_API_TOKEN" ]]; then
    mkdir -p "$(dirname "$CREDS")"
    printf 'QUAY_URL=https://%s\nQUAY_USER=quayadmin\nQUAY_PASSWORD=%s\nQUAY_API_TOKEN=%s\n' \
      "$QUAY_HOST" "$PW" "$QUAY_API_TOKEN" > "$CREDS"
    echo "✔ quayadmin inicializado (credenciales en creds/quay-admin.txt)"
  else
    echo "El Quay ya tiene usuarios: $(jq -r '.message // .error_message // "sin detalle"' <<<"$R")"
    read -r -s -p "Token OAuth de la API de Quay (superusuario, todos los permisos): " QUAY_API_TOKEN; echo
  fi
fi
q() { curl -s -H "Authorization: Bearer $QUAY_API_TOKEN" -H 'Content-Type: application/json' "$@"; }

# ── 2. organización, repos, robots ──────────────────────────────────────────
q -o /dev/null -X POST "$API/organization/" --data "{\"name\":\"$ORG\",\"email\":\"$ORG@example.com\"}"
q -f -o /dev/null "$API/organization/$ORG" || { echo "No se pudo crear/leer la organización $ORG" >&2; exit 1; }
echo "✔ organización $ORG"
for r in "${REPOS[@]}"; do
  q -o /dev/null -X POST "$API/repository" \
    --data "{\"namespace\":\"$ORG\",\"repository\":\"$r\",\"visibility\":\"private\",\"description\":\"Lab PUC Chile\",\"repo_kind\":\"image\"}"
  echo "✔ repo $ORG/$r"
done
robot() {  # robot <nombre> <rol>  -> deja el token en ROBOT_TOKEN
  q -o /dev/null -X PUT "$API/organization/$ORG/robots/$1"
  ROBOT_TOKEN=$(q "$API/organization/$ORG/robots/$1" | jq -r '.token // empty')
  [[ -n "$ROBOT_TOKEN" ]] || { echo "No se pudo obtener el robot $ORG+$1" >&2; exit 1; }
  for r in "${REPOS[@]}"; do
    q -o /dev/null -X PUT "$API/repository/$ORG/$r/permissions/user/$ORG+$1" --data "{\"role\":\"$2\"}"
  done
  echo "✔ robot $ORG+$1 ($2)"
}
robot tekton write;  PUSH_TOKEN="$ROBOT_TOKEN"
robot lectura read;  PULL_TOKEN="$ROBOT_TOKEN"

# ── 3. Secrets en los clusters ──────────────────────────────────────────────
dockercfg() {  # dockercfg <oc...> <ns> <nombre> <usuario> <token>
  local ns="$2" nombre="$3" usuario="$4" token="$5"; local -n cli="$1"
  "${cli[@]}" create namespace "$ns" --dry-run=client -o yaml | "${cli[@]}" apply -f - >/dev/null
  "${cli[@]}" create secret docker-registry "$nombre" -n "$ns" --docker-server="$QUAY_HOST" \
    --docker-username="$usuario" --docker-password="$token" --dry-run=client -o yaml \
    | "${cli[@]}" apply -f - >/dev/null
  echo "✔ secret $ns/$nombre"
}
OC_HUB=(oc)
dockercfg OC_HUB  puc-lab-cicd quay-robot "$ORG+tekton"  "$PUSH_TOKEN"
dockercfg OC_HUB  puc-lab-dev  quay-pull  "$ORG+lectura" "$PULL_TOKEN"
dockercfg OC_PROD puc-lab-prod quay-pull  "$ORG+lectura" "$PULL_TOKEN"
echo "Listo. Siguiente paso: primer build (guion-lab.md, Parte 0.5)."
