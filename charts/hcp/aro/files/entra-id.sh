#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  Job `entra-id`: login do cluster pelo Entra ID (README, capítulo 6), idempotente.
#    1. login com o service principal (login-az.sh) e conferência do tenant;
#    2. CONSOLE_URL/API_URL do cluster;
#    3. app aro-hcp-<cluster> com as redirect URIs do console e do `oc`, e o service principal;
#    4. client secret da app no cofre da plataforma (entra-<cluster>, tag appId=<client id>),
#       gerado só quando falta ou é de outra app; um segredo em soft-delete é recuperado;
#    5. external-auth `entra` (só se ainda não existe);
#    6. com a credencial admin temporária: Secret do console em openshift-config e
#       clusterrolebinding aro-admin-<n> para cada admin.
#  O client secret NUNCA vai para argv, stdout ou stderr: passa só por arquivos 600 num
#  diretório temporário apagado na saída (junto com o kubeconfig).
#
#  Variáveis: as de login-az.sh, ARO_HCP_ENV, PLATAFORMA_KEYVAULT, ENTRA_ADMINS (UPNs
#             separados por espaço), ENTRA_SECRET_VALIDITY_YEARS, ENTRA_CALLBACK_PORT,
#             ENTRA_ESPERA_SEGUNDOS (600), ENTRA_ESPERA_INTERVALO (15).
# ---------------------------------------------------------------------------
set -euo pipefail   # sem set -x: o segredo não pode ir para o log
AQUI=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")

ok()    { printf '  ✔ %s\n' "$*"; }
morre() { printf '  ✘ %s\n' "$*" >&2; exit 1; }

for v in ARO_HCP_ENV PLATAFORMA_KEYVAULT ENTRA_SECRET_VALIDITY_YEARS ENTRA_CALLBACK_PORT; do
  [[ -n "${!v:-}" ]] || morre "variável $v vazia"
done
[[ "$ENTRA_SECRET_VALIDITY_YEARS" =~ ^[1-9][0-9]*$ ]] || morre "ENTRA_SECRET_VALIDITY_YEARS inválido: $ENTRA_SECRET_VALIDITY_YEARS"
[[ "$ENTRA_CALLBACK_PORT" =~ ^[0-9]{1,5}$ ]] || morre "ENTRA_CALLBACK_PORT inválido: $ENTRA_CALLBACK_PORT"
read -r -a ADMINS <<<"${ENTRA_ADMINS:-}"
for u in "${ADMINS[@]}"; do
  [[ "$u" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$ ]] || morre "admin inválido em ENTRA_ADMINS: $u"
done
ESPERA=${ENTRA_ESPERA_SEGUNDOS:-600}
INTERVALO=${ENTRA_ESPERA_INTERVALO:-15}

source "$AQUI/login-az.sh"   # login do SP e conferência do tenant (exit 2 se outro tenant)
# shellcheck disable=SC1090
source "$ARO_HCP_ENV"        # CLUSTER_NAME, CUSTOMER_RG_NAME

umask 077
# SEGREDOS_DIR: emptyDir em memória do Job; nada de kubeconfig/segredo no disco do nó se o pod morrer
TMPD=$(mktemp -d "${SEGREDOS_DIR:-${TMPDIR:-/tmp}}/aro-hcp.XXXXXXXX")
trap 'rm -rf "$TMPD"' EXIT

APP_NAME="aro-hcp-$CLUSTER_NAME"
KV_SECRET="entra-$CLUSTER_NAME"
KV=(--vault-name "$PLATAFORMA_KEYVAULT" --name "$KV_SECRET")

# Repete um comando até 5 vezes: o Entra ID demora a replicar uma app recém-criada.
tenta() {
  local i
  for i in 1 2 3 4 5; do
    "$@" && return 0
    (( i < 5 )) && sleep "$INTERVALO"
  done
  return 1
}

# ---- 2. URLs do cluster -----------------------------------------------------
CONSOLE_URL=$(az aro hcp cluster show -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" --query properties.console.url -o tsv)
API_URL=$(az aro hcp cluster show -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" --query properties.api.url -o tsv)
[[ -n "$CONSOLE_URL" && -n "$API_URL" ]] || morre "cluster $CLUSTER_NAME sem console.url/api.url: o Job criar terminou?"
ok "cluster $CLUSTER_NAME: API $API_URL, console $CONSOLE_URL"
URIS_QUERO=("http://localhost:$ENTRA_CALLBACK_PORT" "$CONSOLE_URL/auth/callback")

# ---- 3. App registration e service principal ---------------------------------
# em variável antes: uma falha do az (set -e) não pode virar "app não existe" e criar outra
ids=$(az ad app list --display-name "$APP_NAME" --query "[].appId" -o tsv)
IDS=(); [[ -z "$ids" ]] || mapfile -t IDS <<<"$ids"
if (( ${#IDS[@]} > 1 )); then
  morre "há ${#IDS[@]} apps chamadas $APP_NAME no Entra ID (${IDS[*]}): apague as sobras e rode de novo"
elif (( ${#IDS[@]} == 1 )); then
  CLIENT_ID=${IDS[0]}
  uris=$(az ad app show --id "$CLIENT_ID" --query web.redirectUris -o tsv)
  URIS=(); [[ -z "$uris" ]] || mapfile -t URIS <<<"$uris"
  falta=0
  for u in "${URIS_QUERO[@]}"; do
    [[ " ${URIS[*]} " == *" $u "* ]] || { URIS+=("$u"); falta=1; }
  done
  if (( falta )); then
    # --web-redirect-uris substitui a lista inteira: vão as que já existiam mais as que faltam
    az ad app update --id "$CLIENT_ID" --web-redirect-uris "${URIS[@]}" -o none
    ok "app $APP_NAME ($CLIENT_ID): redirect URIs atualizadas"
  else
    ok "app $APP_NAME ($CLIENT_ID) já existe"
  fi
else
  CLIENT_ID=$(az ad app create --display-name "$APP_NAME" --sign-in-audience AzureADMyOrg \
    --web-redirect-uris "${URIS_QUERO[@]}" --query appId -o tsv)
  ok "app $APP_NAME criada ($CLIENT_ID)"
fi
if ! az ad sp show --id "$CLIENT_ID" -o none >/dev/null 2>&1; then
  tenta az ad sp create --id "$CLIENT_ID" -o none
  ok "service principal da app criado"
fi

# ---- 4. Client secret no cofre da plataforma ----------------------------------
segredo_existe() { az keyvault secret show "${KV[@]}" --query id -o tsv >/dev/null 2>&1; }
if ! segredo_existe && az keyvault secret show-deleted "${KV[@]}" --query recoveryId -o tsv >/dev/null 2>&1; then
  # cluster recriado com o mesmo nome: o segredo antigo está em soft-delete e bloqueia o nome
  az keyvault secret recover "${KV[@]}" -o none \
    || morre "não consegui recuperar $KV_SECRET (soft-delete) em $PLATAFORMA_KEYVAULT: recupere ou purgue o segredo à mão e rode de novo"
  for _ in $(seq 1 8); do segredo_existe && break; sleep "$INTERVALO"; done
  segredo_existe || morre "não consegui recuperar $KV_SECRET em $PLATAFORMA_KEYVAULT: o segredo não voltou depois do recover"
  ok "segredo $KV_SECRET recuperado do soft-delete"
fi
# A tag appId diz de qual app é o segredo: cluster recriado deixa no cofre o segredo da app
# antiga, que não serve (sem tag = de outra app). Fica no cofre, então sobrevive a um rerun.
segredo_da_app() {
  local tag
  tag=$(az keyvault secret show "${KV[@]}" --query tags.appId -o tsv 2>/dev/null) || return 1
  [[ "$tag" == "$CLIENT_ID" ]]
}
if ! segredo_da_app; then
  gerar_segredo() {
    local valor
    valor=$(az ad app credential reset --id "$CLIENT_ID" --append --years "$ENTRA_SECRET_VALIDITY_YEARS" \
      --display-name console --query password -o tsv) || return 1
    [[ -n "$valor" ]] || return 1
    printf '%s' "$valor" > "$TMPD/segredo-app"
  }
  tenta gerar_segredo || morre "az ad app credential reset falhou para $APP_NAME"
  az keyvault secret set "${KV[@]}" --file "$TMPD/segredo-app" --tags "appId=$CLIENT_ID" -o none
  rm -f "$TMPD/segredo-app"
  ok "client secret novo gravado em $PLATAFORMA_KEYVAULT/$KV_SECRET (validade $ENTRA_SECRET_VALIDITY_YEARS ano(s))"
else
  ok "client secret já está em $PLATAFORMA_KEYVAULT/$KV_SECRET"
fi

# ---- 5. External auth (README 6.3) --------------------------------------------
if az aro hcp cluster external-auth show -g "$CUSTOMER_RG_NAME" --cluster-name "$CLUSTER_NAME" -n entra -o none >/dev/null 2>&1; then
  ok "external-auth entra já existe"
else
  az aro hcp cluster external-auth create \
    -g "$CUSTOMER_RG_NAME" --cluster-name "$CLUSTER_NAME" -n entra \
    --issuer-url "https://login.microsoftonline.com/${AZURE_TENANT_ID}/v2.0" \
    --issuer-audience "[$CLIENT_ID]" \
    --username-claim preferred_username --username-prefix-policy NoPrefix \
    --claim groups \
    --client client-id="$CLIENT_ID" component-name=console auth-client-namespace=openshift-console type=Confidential extra-scopes="[profile]" \
    --client client-id="$CLIENT_ID" component-name=cli     auth-client-namespace=openshift-console type=Public       extra-scopes="[profile]" \
    -o none
  ok "external-auth entra criado"
fi

# ---- 6. Secret do console e RBAC, com a credencial admin temporária ----------
# Todo oc vai explicitamente para o kubeconfig temporário e o contexto do cluster novo: sem
# isso, um kubeconfig inutilizável faria o client-go cair no ServiceAccount do pod, ou seja, no hub.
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
ok "credencial admin aponta para $SERVIDOR"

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
ok "Secret openshift-config/$SECRET_NAME aplicado"

for i in "${!ADMINS[@]}"; do
  spoke create clusterrolebinding "aro-admin-$i" --clusterrole=cluster-admin --user="${ADMINS[$i]}" \
    --dry-run=client -o yaml | spoke apply -f -
done
if (( ${#ADMINS[@]} )); then ok "cluster-admin para: ${ADMINS[*]}"; fi
ok "login pelo Entra ID pronto: client id $CLIENT_ID, issuer https://login.microsoftonline.com/${AZURE_TENANT_ID}/v2.0"
