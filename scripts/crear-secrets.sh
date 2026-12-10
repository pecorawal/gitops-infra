#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  Crea los Secrets del lab directamente en el cluster (sin ESO, sin Git).
#  Los valores se piden en la terminal sin eco y nunca se escriben a disco.
#
#  Uso:
#    ./scripts/crear-secrets.sh hub                 # puc-lab-cicd + puc-lab-dev (contexto actual = hub)
#    ./scripts/crear-secrets.sh prod <contexto-oc>  # puc-lab-prod en el cluster de producción
#    ./scripts/crear-secrets.sh webhook             # registra los webhooks en GitHub (requiere gh)
#    ./scripts/crear-secrets.sh git                 # solo el token de GitHub (git-credenciales)
#    ./scripts/crear-secrets.sh rotar <ns> [ctx]    # cambia la api-key (demo de rotación en caliente)
# ---------------------------------------------------------------------------
set -euo pipefail

QUAY_HOST="${QUAY_HOST:-registry-quay-quay-enterprise.apps.aro.cluster.p5ls7.canadacentral.aroapp-hcp.io}"
GITHUB_OWNER="${GITHUB_OWNER:-pecorawal}"
REPOS_APP=(pagamentos-api-app-gitops checkout-frontend-app-gitops)

pedir() {  # pedir VAR "texto" [secreto]
  local __v; if [[ "${3:-}" == "secreto" ]]; then read -r -s -p "$2: " __v; echo; else read -r -p "$2: " __v; fi
  [[ -n "$__v" ]] || { echo "Valor vacío, abortando." >&2; exit 1; }
  printf -v "$1" '%s' "$__v"
}

aplicar() { oc ${CTX:+--context "$CTX"} apply -f - >/dev/null && echo "  ✔ $1"; }

secret_pull_y_app() {  # $1 = namespace
  local ns="$1"
  oc ${CTX:+--context "$CTX"} create namespace "$ns" --dry-run=client -o yaml | aplicar "namespace $ns"
  oc ${CTX:+--context "$CTX"} label namespace "$ns" argocd.argoproj.io/managed-by=openshift-gitops --overwrite >/dev/null || true
  oc create secret docker-registry quay-pull -n "$ns" --docker-server="$QUAY_HOST" \
    --docker-username="$ROBOT_PULL_USER" --docker-password="$ROBOT_PULL_TOKEN" \
    --dry-run=client -o yaml | aplicar "$ns/quay-pull"
  oc create secret generic pagamentos-api-credenciales -n "$ns" --from-literal=api-key="$API_KEY" \
    --dry-run=client -o yaml | aplicar "$ns/pagamentos-api-credenciales"
}

modo="${1:-}"; CTX=""
case "$modo" in
  hub)
    echo "== Secrets de CI (puc-lab-cicd) y DEV (puc-lab-dev) en: $(oc whoami --show-server)"
    pedir GH_USER  "Usuario de GitHub (dueño del token)"
    pedir GH_TOKEN "Token de GitHub (Contents RW + Pull requests RW en gitops-infra)" secreto
    pedir ROBOT_PUSH_USER  "Robot de Quay con ESCRITURA (ej.: puc-lab+tekton)"
    pedir ROBOT_PUSH_TOKEN "Token del robot de escritura" secreto
    pedir ROBOT_PULL_USER  "Robot de Quay de LECTURA (ej.: puc-lab+lectura)"
    pedir ROBOT_PULL_TOKEN "Token del robot de lectura" secreto
    pedir API_KEY "api-key de pagamentos-api para DEV (cualquier valor de prueba)" secreto

    oc create secret generic git-credenciales -n puc-lab-cicd \
      --from-literal=.git-credentials="https://${GH_USER}:${GH_TOKEN}@github.com" \
      --from-literal=.gitconfig=$'[credential "https://github.com"]\n  helper = store\n' \
      --dry-run=client -o yaml | aplicar "puc-lab-cicd/git-credenciales"
    oc create secret docker-registry quay-robot -n puc-lab-cicd --docker-server="$QUAY_HOST" \
      --docker-username="$ROBOT_PUSH_USER" --docker-password="$ROBOT_PUSH_TOKEN" \
      --dry-run=client -o yaml | aplicar "puc-lab-cicd/quay-robot"
    if ! oc get secret github-webhook-secret -n puc-lab-cicd >/dev/null 2>&1; then
      oc create secret generic github-webhook-secret -n puc-lab-cicd \
        --from-literal=secretToken="$(openssl rand -hex 20)" \
        --dry-run=client -o yaml | aplicar "puc-lab-cicd/github-webhook-secret (aleatorio)"
    fi
    secret_pull_y_app puc-lab-dev
    ;;
  prod)
    CTX="${2:?indique el contexto oc del cluster de producción}"
    echo "== Secrets de PROD (puc-lab-prod) en el contexto $CTX"
    pedir ROBOT_PULL_USER  "Robot de Quay de LECTURA (ej.: puc-lab+lectura)"
    pedir ROBOT_PULL_TOKEN "Token del robot de lectura" secreto
    pedir API_KEY "api-key de pagamentos-api para PROD" secreto
    secret_pull_y_app puc-lab-prod
    ;;
  webhook)
    HOST=$(oc get route puc-lab-webhook -n puc-lab-cicd -o jsonpath='{.spec.host}')
    SECRETO=$(oc get secret github-webhook-secret -n puc-lab-cicd -o jsonpath='{.data.secretToken}' | base64 -d)
    for r in "${REPOS_APP[@]}"; do
      gh api "repos/${GITHUB_OWNER}/${r}/hooks" --silent \
        -f name=web -F active=true -f 'events[]=push' \
        -f "config[url]=https://${HOST}" -f config[content_type]=json \
        -f "config[secret]=${SECRETO}" -f config[insecure_ssl]=0 \
        && echo "  ✔ webhook ${r} -> https://${HOST}"
    done
    ;;
  git)
    pedir GH_USER  "Usuario de GitHub (dueño del token)"
    pedir GH_TOKEN "Token de GitHub (Contents RW + Pull requests RW en gitops-infra)" secreto
    oc create secret generic git-credenciales -n puc-lab-cicd \
      --from-literal=.git-credentials="https://${GH_USER}:${GH_TOKEN}@github.com" \
      --from-literal=.gitconfig=$'[credential "https://github.com"]\n  helper = store\n' \
      --dry-run=client -o yaml | aplicar "puc-lab-cicd/git-credenciales"
    ;;
  rotar)
    NS="${2:?namespace}"; CTX="${3:-}"
    pedir API_KEY "Nueva api-key" secreto
    oc create secret generic pagamentos-api-credenciales -n "$NS" --from-literal=api-key="$API_KEY" \
      --dry-run=client -o yaml | aplicar "$NS/pagamentos-api-credenciales (rotado: el pod lo verá en ~1 min, sin reinicio)"
    ;;
  *) sed -n '2,14p' "$0"; exit 1 ;;
esac
