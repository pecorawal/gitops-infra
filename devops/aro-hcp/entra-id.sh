#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  Etapa `entra` (./devops/aro-hcp/criar-cluster.sh entra): login do cluster pelo Entra ID
#  (README, capítulo 6), idempotente, com o login atual do `az`.
#    1. URLs do console e da API do cluster;
#    2. modelo A: app <cluster>-auth com as redirect URIs do console e do `oc`, e o service
#       principal. Modelo B (ENTRA_CLIENT_ID preenchido): o app é da equipe de nuvem e não é tocado;
#    3. client secret no cofre da plataforma (entra-<cluster>, tag appId=<client id>): no modelo A é
#       gerado quando falta ou é de outro app; no modelo B é lido do stdin (sem eco);
#    4. external-auth `entra` (só se ainda não existe);
#    5. com a credencial admin temporária: Secret do console em openshift-config e
#       clusterrolebinding aro-admin-<n> para cada admin.
#  O client secret NUNCA vai para argv, stdout ou stderr: passa só por arquivos 600 num diretório
#  temporário apagado na saída (junto com o kubeconfig).
#
#  Variáveis do .env (ARO_HCP_ENV, padrão devops/aro-hcp/aro-hcp.env): CLUSTER_NAME,
#  CUSTOMER_RG_NAME, PLATAFORMA_KEYVAULT (obrigatória), ENTRA_ADMINS (UPNs separados por espaço;
#  padrão: quem está logado no az), ENTRA_CLIENT_ID (modelo B), ENTRA_SECRET_VALIDITY_YEARS (1).
#  Do ambiente: ENTRA_ESPERA_SEGUNDOS (600), ENTRA_ESPERA_INTERVALO (15).
# ---------------------------------------------------------------------------
set -euo pipefail   # sem set -x: o segredo não pode ir para a tela
if raiz=$(git rev-parse --show-toplevel 2>/dev/null); then cd "$raiz"; fi

ok()    { printf '  ✔ %s\n' "$*"; }
morre() { printf '  ✘ %s\n' "$*" >&2; exit 1; }

ENV_FILE=${ARO_HCP_ENV:-devops/aro-hcp/aro-hcp.env}
[[ -f "$ENV_FILE" ]] || morre "$ENV_FILE não existe"
# shellcheck disable=SC1090
source "$ENV_FILE"

ENTRA_SECRET_VALIDITY_YEARS=${ENTRA_SECRET_VALIDITY_YEARS:-1}
ENTRA_CLIENT_ID=${ENTRA_CLIENT_ID:-}
[[ -n "${PLATAFORMA_KEYVAULT:-}" ]] \
  || morre "PLATAFORMA_KEYVAULT vazio em $ENV_FILE: o cofre da plataforma guarda o client secret (bootstrap/0-hub/scripts/keyvault-plataforma.sh)"
[[ "$ENTRA_SECRET_VALIDITY_YEARS" =~ ^[1-9][0-9]*$ ]] || morre "ENTRA_SECRET_VALIDITY_YEARS inválido: $ENTRA_SECRET_VALIDITY_YEARS"
read -r -a ADMINS <<<"${ENTRA_ADMINS:-}"
for u in "${ADMINS[@]}"; do
  [[ "$u" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$ ]] || morre "admin inválido em ENTRA_ADMINS: $u"
done
ESPERA=${ENTRA_ESPERA_SEGUNDOS:-600}
INTERVALO=${ENTRA_ESPERA_INTERVALO:-15}

TENANT_ID=$(az account show --query tenantId -o tsv) || morre "sem login no Azure: az login"
if (( ${#ADMINS[@]} == 0 )); then
  eu=$(az ad signed-in-user show --query userPrincipalName -o tsv 2>/dev/null || true)
  [[ -n "$eu" ]] && ADMINS=("$eu")
fi

umask 077
TMPD=$(mktemp -d "${TMPDIR:-/tmp}/aro-hcp.XXXXXXXX")
trap 'rm -rf "$TMPD"' EXIT

APP_NAME="${CLUSTER_NAME}-auth"
KV_SECRET="entra-$CLUSTER_NAME"
KV=(--vault-name "$PLATAFORMA_KEYVAULT" --name "$KV_SECRET")

# Repete um comando até 5 vezes: o Entra ID demora a replicar um app recém-criado.
tenta() {
  local i
  for i in 1 2 3 4 5; do
    "$@" && return 0
    (( i < 5 )) && sleep "$INTERVALO"
  done
  return 1
}

# ---- 1. URLs do cluster -----------------------------------------------------
CONSOLE_URL=$(az aro hcp cluster show -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" --query properties.console.url -o tsv)
API_URL=$(az aro hcp cluster show -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" --query properties.api.url -o tsv)
[[ -n "$CONSOLE_URL" && -n "$API_URL" ]] || morre "cluster $CLUSTER_NAME sem console.url/api.url: rode antes ./devops/aro-hcp/criar-cluster.sh"
ok "cluster $CLUSTER_NAME: API $API_URL, console $CONSOLE_URL"
WEB_URI="$CONSOLE_URL/auth/callback"   # console: cliente confidencial (usa o client secret)
PUB_URI="http://localhost"            # oc login (oc-oidc): cliente público, PKCE, qualquer porta

# Lê do app as redirect URIs Web (sem as de localhost, que são do oc) e de cliente público e o
# isFallbackPublicClient. Sem public client e com localhost em Web, o oc login falha com
# AADSTS7000218 (o Entra ID exige client_secret na troca do código).
le_app() {
  local web pub
  web=$(az ad app show --id "$CLIENT_ID" --query web.redirectUris -o tsv)
  pub=$(az ad app show --id "$CLIENT_ID" --query publicClient.redirectUris -o tsv)
  FALLBACK=$(az ad app show --id "$CLIENT_ID" --query isFallbackPublicClient -o tsv)
  WEB=(); TEM_LOCALHOST_WEB=0
  while read -r u; do
    [[ -n "$u" ]] || continue
    if [[ "$u" == http://localhost* ]]; then TEM_LOCALHOST_WEB=1; else WEB+=("$u"); fi
  done <<<"$web"
  PUB=(); [[ -z "$pub" ]] || mapfile -t PUB <<<"$pub"
  AJUSTE=()
  if (( TEM_LOCALHOST_WEB )) || [[ " ${WEB[*]} " != *" $WEB_URI "* ]]; then
    [[ " ${WEB[*]} " == *" $WEB_URI "* ]] || WEB+=("$WEB_URI")
    # --web-redirect-uris substitui a lista inteira: vão as que já existiam (menos localhost)
    AJUSTE+=(--web-redirect-uris "${WEB[@]}")
  fi
  if [[ " ${PUB[*]} " != *" $PUB_URI "* ]]; then
    AJUSTE+=(--public-client-redirect-uris "${PUB[@]}" "$PUB_URI")
  fi
  [[ "${FALLBACK,,}" == true ]] || AJUSTE+=(--is-fallback-public-client true)
}

# ---- 2. App registration e service principal ---------------------------------
if [[ -n "$ENTRA_CLIENT_ID" ]]; then
  CLIENT_ID=$ENTRA_CLIENT_ID
  ok "modelo B: app $CLIENT_ID da equipe de nuvem"
  le_app
  if (( ${#AJUSTE[@]} )); then
    # o app não é nosso: só avisa o que a equipe de nuvem precisa ajustar
    printf '  \033[33m!\033[0m o app %s precisa de ajuste para o login funcionar; peça à equipe de nuvem:\n' "$CLIENT_ID" >&2
    printf '      az ad app update --id %s %s\n' "$CLIENT_ID" "${AJUSTE[*]}" >&2
  fi
else
  # em variável antes: uma falha do az (set -e) não pode virar "app não existe" e criar outro
  # --display-name casa por prefixo (lab1-auth-old também vem): só conta o nome exato
  lista=$(az ad app list --display-name "$APP_NAME" --query "[].[appId,displayName]" -o tsv)
  IDS=()
  while IFS=$'\t' read -r id nome; do
    [[ -n "$id" && "$nome" == "$APP_NAME" ]] && IDS+=("$id")
  done <<<"$lista"
  if (( ${#IDS[@]} > 1 )); then
    morre "há ${#IDS[@]} apps chamados $APP_NAME no Entra ID (${IDS[*]}): apague as sobras e rode de novo"
  elif (( ${#IDS[@]} == 1 )); then
    CLIENT_ID=${IDS[0]}
    le_app
    if (( ${#AJUSTE[@]} )); then
      az ad app update --id "$CLIENT_ID" "${AJUSTE[@]}" -o none
      ok "app $APP_NAME ($CLIENT_ID): redirect URIs e cliente público ajustados"
    else
      ok "app $APP_NAME ($CLIENT_ID) já existe"
    fi
  else
    CLIENT_ID=$(az ad app create --display-name "$APP_NAME" --sign-in-audience AzureADMyOrg \
      --web-redirect-uris "$WEB_URI" --public-client-redirect-uris "$PUB_URI" \
      --is-fallback-public-client true --query appId -o tsv)
    ok "app $APP_NAME criado ($CLIENT_ID)"
  fi
  if ! az ad sp show --id "$CLIENT_ID" -o none >/dev/null 2>&1; then
    tenta az ad sp create --id "$CLIENT_ID" -o none
    ok "service principal do app criado"
  fi
fi

# ---- 3. Client secret no cofre da plataforma ----------------------------------
segredo_existe() { az keyvault secret show "${KV[@]}" --query id -o tsv >/dev/null 2>&1; }
if ! segredo_existe && az keyvault secret show-deleted "${KV[@]}" --query recoveryId -o tsv >/dev/null 2>&1; then
  # cluster recriado com o mesmo nome: o segredo antigo está em soft-delete e bloqueia o nome
  az keyvault secret recover "${KV[@]}" -o none \
    || morre "não consegui recuperar $KV_SECRET (soft-delete) em $PLATAFORMA_KEYVAULT: recupere ou purgue à mão e rode de novo"
  for _ in $(seq 1 8); do segredo_existe && break; sleep "$INTERVALO"; done
  segredo_existe || morre "não consegui recuperar $KV_SECRET em $PLATAFORMA_KEYVAULT: o segredo não voltou depois do recover"
  ok "segredo $KV_SECRET recuperado do soft-delete"
fi
# A tag appId diz de qual app é o segredo: cluster recriado deixa no cofre o segredo do app
# antigo, que não serve (sem tag = de outro app).
segredo_da_app() {
  local tag
  tag=$(az keyvault secret show "${KV[@]}" --query tags.appId -o tsv 2>/dev/null) || return 1
  [[ "$tag" == "$CLIENT_ID" ]]
}
if segredo_da_app; then
  ok "client secret já está em $PLATAFORMA_KEYVAULT/$KV_SECRET"
else
  if [[ -n "$ENTRA_CLIENT_ID" ]]; then
    printf '  client secret do app %s (VALUE, não o Secret ID; não aparece na tela): ' "$CLIENT_ID" >&2
    valor=""; IFS= read -rs valor || true; echo >&2
    [[ -n "$valor" ]] || morre "client secret vazio: rode de novo e cole o valor entregue pela equipe de nuvem"
    printf '%s' "$valor" > "$TMPD/segredo-app"; unset valor
  else
    gerar_segredo() {
      local valor
      valor=$(az ad app credential reset --id "$CLIENT_ID" --append --years "$ENTRA_SECRET_VALIDITY_YEARS" \
        --display-name console --query password -o tsv) || return 1
      [[ -n "$valor" ]] || return 1
      printf '%s' "$valor" > "$TMPD/segredo-app"
    }
    tenta gerar_segredo || morre "az ad app credential reset falhou para $APP_NAME"
  fi
  az keyvault secret set "${KV[@]}" --file "$TMPD/segredo-app" --tags "appId=$CLIENT_ID" -o none
  rm -f "$TMPD/segredo-app"
  ok "client secret gravado em $PLATAFORMA_KEYVAULT/$KV_SECRET"
fi

# ---- 4. External auth (README 6.3) --------------------------------------------
ISSUER_URL="https://login.microsoftonline.com/${TENANT_ID}/v2.0"
if az aro hcp cluster external-auth show -g "$CUSTOMER_RG_NAME" --cluster-name "$CLUSTER_NAME" -n entra -o none >/dev/null 2>&1; then
  ok "external-auth entra já existe"
else
  az aro hcp cluster external-auth create \
    -g "$CUSTOMER_RG_NAME" --cluster-name "$CLUSTER_NAME" -n entra \
    --issuer-url "$ISSUER_URL" \
    --issuer-audience "[$CLIENT_ID]" \
    --username-claim preferred_username --username-prefix-policy NoPrefix \
    --claim groups \
    --client client-id="$CLIENT_ID" component-name=console auth-client-namespace=openshift-console type=Confidential extra-scopes="[profile]" \
    --client client-id="$CLIENT_ID" component-name=cli     auth-client-namespace=openshift-console type=Public       extra-scopes="[profile]" \
    -o none
  ok "external-auth entra criado"
fi

# ---- 5. Secret do console e RBAC, com a credencial admin temporária ----------
# Todo oc vai explicitamente para o kubeconfig temporário e o contexto do cluster: nunca para o
# kubeconfig da pessoa (que tem o hub).
KCFG="$TMPD/kubeconfig"
CTX="aro-$CLUSTER_NAME"
spoke() { oc --kubeconfig="$KCFG" --context="$CTX" "$@"; }
az aro hcp cluster request-credential -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" --admin \
  --context "$CTX" --file "$KCFG" -o none

# https://Host:443/ == https://host (porta padrão e barra final não contam)
normaliza_url() { local u=${1,,}; u=${u%/}; [[ "$u" == https://* ]] && u=${u%:443}; echo "$u"; }
SERVIDOR=$(spoke whoami --show-server) \
  || morre "a credencial admin de $CLUSTER_NAME não funcionou (oc whoami --show-server falhou)"
[[ "$(normaliza_url "$SERVIDOR")" == "$(normaliza_url "$API_URL")" ]] \
  || morre "o kubeconfig aponta para $SERVIDOR, não para a API de $CLUSTER_NAME ($API_URL): nada foi gravado"

# O nome só aparece em authentication.config depois que o external-auth é aplicado (README 6.4)
inicio=$SECONDS
while :; do
  SECRET_NAME=$(spoke get authentication.config cluster \
    -o jsonpath='{.spec.oidcProviders[0].oidcClients[?(@.componentName=="console")].clientSecret.name}' 2>/dev/null || true)
  [[ -z "$SECRET_NAME" ]] || break
  (( SECONDS - inicio < ESPERA )) \
    || morre "o nome do Secret do console não apareceu em authentication.config em ${ESPERA}s: confira o external-auth entra (README 6.3)"
  sleep "$INTERVALO"
done
[[ "$SECRET_NAME" =~ ^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$ ]] || morre "nome de Secret inesperado em authentication.config: $SECRET_NAME"

az keyvault secret download "${KV[@]}" --file "$TMPD/clientSecret"
# apply server-side (sem cópia em last-applied) e saída descartada: se o patch falha, o oc imprime
# o corpo (com o clientSecret) no stderr, então a mensagem de erro é genérica.
spoke create secret generic "$SECRET_NAME" -n openshift-config --from-file=clientSecret="$TMPD/clientSecret" \
  --dry-run=client -o yaml | spoke apply --server-side --force-conflicts -f - >/dev/null 2>&1 \
  || morre "não consegui aplicar o Secret openshift-config/$SECRET_NAME (saída do oc omitida: contém o client secret)"
rm -f "$TMPD/clientSecret"
ok "Secret openshift-config/$SECRET_NAME aplicado: o console sobe em 1 a 3 minutos"

for i in "${!ADMINS[@]}"; do
  spoke create clusterrolebinding "aro-admin-$i" --clusterrole=cluster-admin --user="${ADMINS[$i]}" \
    --dry-run=client -o yaml | spoke apply -f - >/dev/null
done
if (( ${#ADMINS[@]} )); then ok "cluster-admin para: ${ADMINS[*]}"; fi
ok "login pelo Entra ID pronto: client id $CLIENT_ID, issuer $ISSUER_URL, segredo em $PLATAFORMA_KEYVAULT/$KV_SECRET"
