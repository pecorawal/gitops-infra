#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  Assistente do cluster raiz: do zero ao hub pronto (ARO HCP + Entra ID + GitOps + plataforma).
#  Roda dentro do container do ./raiz.sh (az, oc e jq já instalados). Pode rodar fora dele
#  também, com as mesmas ferramentas na estação.
#
#    ./raiz.sh                  tudo, na ordem abaixo (o que já existe é pulado)
#    ./raiz.sh <etapa>...       só as etapas indicadas, nesta ordem
#    ./raiz.sh ... --dry-run    só lê e mostra o que faria
#
#    parametros   cria devops/aro-hcp/aro-hcp.env perguntando cada valor (Enter = sugestão)
#    login        az login --use-device-code, se ainda não houver login
#    pull-secret  confere creds/pull-secret.txt (pull secret da Red Hat)
#    azure        prereqs-azure.sh tudo: rede, identidades, Key Vault do etcd, papéis
#    cluster      criar-cluster.sh tudo: cluster, node pool, acesso admin (contexto HUB_CONTEXT)
#    cofre        cofre da plataforma (keyvault-plataforma.sh) e o SP do ESO, só leitura
#    entra        login pelo Entra ID: app, external-auth, Secret do console (entra-id.sh)
#    hub          pull secret no cluster, OpenShift GitOps, RBAC do Argo CD, storage do Quay,
#                 raiz da plataforma e o Secret do ESO
#    quay         primeira conta do Quay (quayadmin), gravada só em creds/quay-admin.txt
#    status       espera as Applications ficarem Healthy e mostra URLs e o comando de login
#    ferramentas  versões de az, extensão aro, oc e jq (fora do "tudo")
#
#  Parâmetros: ARO_HCP_ENV (padrão devops/aro-hcp/aro-hcp.env). Do ambiente: ESPERA_SEGUNDOS
#  (900) e ESPERA_INTERVALO (10) para as esperas no cluster.
#  Nenhum segredo vai para o Git, para arquivo do repositório fora de creds/ ou para a tela.
# ---------------------------------------------------------------------------
set -euo pipefail   # sem set -x: segredos passam por pipes deste script
if raiz=$(git rev-parse --show-toplevel 2>/dev/null); then cd "$raiz"; fi
AQUI=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
ENV_FILE=${ARO_HCP_ENV:-devops/aro-hcp/aro-hcp.env}
ESPERA_SEGUNDOS=${ESPERA_SEGUNDOS:-900}
ESPERA_INTERVALO=${ESPERA_INTERVALO:-10}
PULL_SECRET_FILE=${PULL_SECRET_FILE:-creds/pull-secret.txt}
CATALOGO=plataforma/catalogo/values.yaml

titulo() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
ok()     { printf '  \033[32m✔\033[0m %s\n' "$*"; }
aviso()  { printf '  \033[33m!\033[0m %s\n' "$*"; }
erro()   { printf '  \033[31m✘\033[0m %s\n' "$*" >&2; }
morre()  { erro "$*"; exit 1; }
run()    { if (( DRY )); then echo "  [dry-run] $*"; else "$@"; fi; }
ajuda()  { sed -n '2,/^# ----*$/p' "$0" | sed '1d;$d' | sed 's/^# \{0,2\}//'; }

TUDO=(parametros login pull-secret azure cluster cofre entra hub quay status)
VALIDAS=" ${TUDO[*]} ferramentas tudo "
DRY=0; ETAPAS=()
for a in "$@"; do
  case "$a" in
    --dry-run) DRY=1 ;;
    -h|--help|ajuda) ajuda; exit 0 ;;
    *) ETAPAS+=("$a") ;;
  esac
done
(( ${#ETAPAS[@]} )) || ETAPAS=(tudo)
for e in "${ETAPAS[@]}"; do
  [[ "$VALIDAS" == *" $e "* ]] || { ajuda; morre "etapa desconhecida: $e"; }
done
if [[ " ${ETAPAS[*]} " == *" tudo "* ]]; then ETAPAS=("${TUDO[@]}"); fi
DRYARG=(); (( DRY )) && DRYARG=(--dry-run)

ETAPA_ATUAL=""
trap 'rc=$?; if (( rc != 0 )) && [[ -n "$ETAPA_ATUAL" ]]; then
        erro "parou na etapa \"$ETAPA_ATUAL\". Corrija o que aparece acima e continue com:"
        erro "    ./raiz.sh $ETAPA_ATUAL     (ou ./raiz.sh para tudo: o que já existe é pulado)"
      fi' EXIT

# Repete "$@" até dar certo ou estourar ESPERA_SEGUNDOS. $1 = o que se espera (para a mensagem).
espera() {
  local oque=$1 fim=$((SECONDS + ESPERA_SEGUNDOS)); shift
  until "$@" >/dev/null 2>&1; do
    (( SECONDS < fim )) || morre "tempo esgotado esperando $oque (${ESPERA_SEGUNDOS}s)"
    sleep "$ESPERA_INTERVALO"
  done
  ok "$oque"
}

# Roda um script do repositório com o mesmo .env. $1 = caminho, resto = argumentos.
script() { local s=$1; shift; ARO_HCP_ENV="$ENV_FILE" bash "$s" "$@"; }

h() { oc --context "$HUB_CONTEXT" "$@"; }

# appId de um app pelo nome exato (--display-name casa por prefixo)
app_por_nome() {
  local lista id nome
  lista=$(az ad app list --display-name "$1" --query "[].[appId,displayName]" -o tsv)
  while IFS=$'\t' read -r id nome; do
    [[ -n "$id" && "$nome" == "$1" ]] && { echo "$id"; return 0; }
  done <<<"$lista"
  return 0
}

ESO_APP_NAME() { echo "${CLUSTER_NAME}-eso"; }
eso_appid() {
  if [[ -n "${ESO_SP_APPID:-}" ]]; then echo "$ESO_SP_APPID"; else app_por_nome "$(ESO_APP_NAME)"; fi
}

quay_ligado() {
  [[ -f "$CATALOGO" ]] || return 1
  awk '/^[[:space:]]+quay:/{q=1; next} q && /^[[:space:]]+enabled:/{print $2; exit}
       q && /^[[:space:]]{0,4}[a-z]+:/{q=0}' "$CATALOGO" | grep -qx true
}

carrega_env() {
  [[ -f "$ENV_FILE" ]] || morre "$ENV_FILE não existe: rode ./raiz.sh parametros (ou cp devops/aro-hcp/aro-hcp.env.example $ENV_FILE)"
  local faltam
  faltam=$(grep -oE '^[A-Z0-9_]+="?PLACEHOLDER' "$ENV_FILE" | cut -d= -f1 | tr '\n' ' ' || true)
  [[ -z "$faltam" ]] || morre "$ENV_FILE ainda tem PLACEHOLDER em: $faltam"
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  HUB_CONTEXT=${HUB_CONTEXT:-hub}
  PLATAFORMA_RG=${PLATAFORMA_RG:-$CUSTOMER_RG_NAME}
}

precisa_cofre() {
  [[ -n "${PLATAFORMA_KEYVAULT:-}" ]] \
    || morre "PLATAFORMA_KEYVAULT vazio em $ENV_FILE: é o cofre da plataforma (nome global, 3-24 caracteres)"
}

# ---- etapas -------------------------------------------------------------------
etapa_ferramentas() {
  titulo "Ferramentas"
  az version -o json | jq -r '"az \(."azure-cli"), extensões: \(.extensions | to_entries | map("\(.key) \(.value)") | join(", "))"'
  oc version --client | head -1
  jq --version
}

etapa_parametros() {
  titulo "Parâmetros ($ENV_FILE)"
  if [[ ! -f "$ENV_FILE" ]]; then
    (( ! DRY )) || morre "$ENV_FILE não existe (no --dry-run nada é gravado)"
    local exemplo="$AQUI/aro-hcp.env.example" linha var resto sugestao resp
    [[ -f "$exemplo" ]] || morre "modelo $exemplo não encontrado"
    echo "  Enter aceita a sugestão entre colchetes. Explicação de cada valor: devops/aro-hcp/README.md, cap. 2"
    local saida; saida=$(mktemp "${TMPDIR:-/tmp}/aro-hcp.env.XXXXXX")
    while IFS= read -r linha <&3; do
      if [[ "$linha" =~ ^([A-Z0-9_]+)=\"(PLACEHOLDER)?\"[[:space:]]*(#.*)?$ ]]; then
        var=${BASH_REMATCH[1]}; resto=${BASH_REMATCH[3]:-}
        if [[ -z "${BASH_REMATCH[2]}" && " PLATAFORMA_KEYVAULT PLATAFORMA_RG " != *" $var "* ]]; then
          printf '%s\n' "$linha" >>"$saida"; continue          # opcional sem pergunta
        fi
        sugestao=""
        [[ "$resto" =~ ex\.:[[:space:]]*([^[:space:]]+) ]] && sugestao=${BASH_REMATCH[1]}
        case "$var" in
          AZ_AUTO_UPDATE) sugestao=false ;;                    # o container já traz o az certo
          PLATAFORMA_KEYVAULT) sugestao="kv-plat-$(openssl rand -hex 3)" ;;
          PLATAFORMA_RG) sugestao='${CUSTOMER_RG_NAME}' ;;
        esac
        printf '  %s [%s]: ' "$var" "$sugestao" >&2
        IFS= read -r resp || resp=""
        [[ -n "$resp" ]] || resp=$sugestao
        printf '%s="%s"   %s\n' "$var" "$resp" "$resto" >>"$saida"
      else
        printf '%s\n' "$linha" >>"$saida"
      fi
    done 3<"$exemplo"
    echo >&2
    chmod 600 "$saida"; mv "$saida" "$ENV_FILE"
    ok "$ENV_FILE criado (fora do Git). Para mudar algo depois, edite o arquivo e rode de novo."
  else
    ok "$ENV_FILE já existe"
  fi
  carrega_env
}

etapa_login() {
  titulo "Login no Azure"
  if conta=$(az account show --query '[name, id]' -o tsv 2>/dev/null) && [[ -n "$conta" ]]; then
    ok "logado: $(tr '\t' ' ' <<<"$conta")"
    return
  fi
  (( ! DRY )) || morre "sem login no Azure (o --dry-run também precisa ler): rode ./raiz.sh login"
  echo "  abra o endereço que aparece abaixo, digite o código e entre com a sua conta"
  az login --use-device-code -o none
  if [[ -n "${AZ_SUBSCRIPTION_ID:-}" ]]; then az account set -s "$AZ_SUBSCRIPTION_ID"; fi
  ok "logado: $(az account show --query '[name, id]' -o tsv | tr '\t' ' ')"
}

etapa_pull_secret() {
  titulo "Pull secret da Red Hat"
  jq -e '.auths | length > 0' "$PULL_SECRET_FILE" >/dev/null 2>&1 \
    || morre "pull secret ausente ou inválido em $PULL_SECRET_FILE: baixe em https://console.redhat.com/openshift/downloads (Pull secret), salve como $PULL_SECRET_FILE e rode de novo"
  ok "$PULL_SECRET_FILE"
}

etapa_azure()   { titulo "Pré-requisitos do Azure"; script "$AQUI/prereqs-azure.sh" tudo "${DRYARG[@]}"; }
etapa_cluster() { titulo "Cluster ARO HCP"; script "$AQUI/criar-cluster.sh" tudo "${DRYARG[@]}"; }
etapa_entra()   { titulo "Login pelo Entra ID"; precisa_cofre; script "$AQUI/criar-cluster.sh" entra "${DRYARG[@]}"; }

etapa_cofre() {
  titulo "Cofre da plataforma e SP do ESO"
  precisa_cofre
  local appid; appid=$(eso_appid)
  if [[ -z "$appid" ]]; then
    if (( DRY )); then
      echo "  [dry-run] criaria o app $(ESO_APP_NAME) (só leitura no cofre) e rodaria keyvault-plataforma.sh"
      return
    fi
    appid=$(az ad app create --display-name "$(ESO_APP_NAME)" --sign-in-audience AzureADMyOrg --query appId -o tsv)
    ok "app $(ESO_APP_NAME) criado ($appid)"
  else
    ok "SP do ESO: $appid"
  fi
  if (( ! DRY )) && ! az ad sp show --id "$appid" -o none >/dev/null 2>&1; then
    local i; for i in 1 2 3 4 5; do az ad sp create --id "$appid" -o none && break; sleep "$ESPERA_INTERVALO"; done
    az ad sp show --id "$appid" -o none >/dev/null 2>&1 || morre "não consegui criar o service principal de $appid"
    ok "service principal do ESO criado"
  fi
  script bootstrap/0-hub/scripts/keyvault-plataforma.sh -n "$PLATAFORMA_KEYVAULT" -g "$PLATAFORMA_RG" \
    -l "$LOCATION" --eso-sp "$appid" "${DRYARG[@]}"
  # quem roda a etapa entra com a própria conta grava entra-<cluster> no cofre
  local eu escopo papel="Key Vault Secrets Officer"
  if ! eu=$(az ad signed-in-user show --query id -o tsv 2>/dev/null) || [[ -z "$eu" ]]; then
    aviso "login não é de usuário: dê '$papel' no cofre a quem rodar a etapa entra"; return
  fi
  escopo=$(az keyvault show -n "$PLATAFORMA_KEYVAULT" -g "$PLATAFORMA_RG" --query id -o tsv 2>/dev/null || true)
  if [[ -z "$escopo" ]]; then echo "  [dry-run] daria '$papel' a você no cofre"; return; fi
  if [[ "$(az role assignment list --assignee "$eu" --role "$papel" --scope "$escopo" --query 'length(@)' -o tsv)" != 0 ]]; then
    ok "$papel já é seu no cofre"
  else
    run az role assignment create --assignee-object-id "$eu" --assignee-principal-type User \
      --role "$papel" --scope "$escopo" -o none
    ok "$papel -> você (pode levar alguns minutos para valer)"
  fi
}

etapa_hub() {
  titulo "Hub: GitOps e plataforma"
  if ! h whoami >/dev/null 2>&1; then
    (( ! DRY )) || morre "sem acesso ao contexto $HUB_CONTEXT: rode ./raiz.sh cluster"
    aviso "acesso ao contexto $HUB_CONTEXT expirado ou ausente: renovando"
    script "$AQUI/criar-cluster.sh" acesso
    h whoami >/dev/null 2>&1 || morre "ainda sem acesso ao contexto $HUB_CONTEXT"
  fi
  ok "contexto $HUB_CONTEXT: $(h whoami)"

  if h -n kube-system get secret additional-pull-secret >/dev/null 2>&1; then
    ok "pull secret da Red Hat no cluster"
  else
    run h create secret generic additional-pull-secret -n kube-system --type=kubernetes.io/dockerconfigjson \
      --from-file=.dockerconfigjson="$PULL_SECRET_FILE" >/dev/null
    ok "pull secret da Red Hat gravado (kube-system/additional-pull-secret)"
  fi

  run h apply -f bootstrap/0-hub/00-gitops-operator.yaml >/dev/null
  if (( ! DRY )); then
    espera "Argo CD no ar" h -n openshift-gitops wait --for=condition=Available deploy/openshift-gitops-server --timeout=10s
  fi
  run h apply -f bootstrap/0-hub/01-argocd-rbac.yaml >/dev/null

  if quay_ligado; then
    if h -n quay-enterprise get secret quay-config-bundle >/dev/null 2>&1; then
      ok "storage do Quay já configurado"
    elif (( DRY )); then
      echo "  [dry-run] rodaria quay-storage-azure.sh (storage account e Secret do Quay)"
    else
      script bootstrap/0-hub/scripts/quay-storage-azure.sh
    fi
  fi

  run h apply -f bootstrap/0-hub/02-raiz-plataforma.yaml >/dev/null
  ok "raiz da plataforma aplicada: daqui em diante o Argo CD instala o catálogo"

  # o ClusterSecretStore vem do Git: se o vaultUrl é de outro hub, o ESO lê o cofre errado
  local eso_values=plataforma/operadores/eso/values.yaml url
  url=$(sed -nE 's/^[[:space:]]*vaultUrl:[[:space:]]*"?([^"[:space:]]+)"?.*/\1/p' "$eso_values" 2>/dev/null | head -1 || true)
  if [[ -n "$url" && "$url" != "https://$PLATAFORMA_KEYVAULT.vault.azure.net" ]]; then
    aviso "$eso_values aponta para $url, mas o cofre deste hub é $PLATAFORMA_KEYVAULT:"
    aviso "  ajuste vaultUrl (https://$PLATAFORMA_KEYVAULT.vault.azure.net) e tenantId, faça commit e push"
  fi

  if h -n external-secrets get secret azure-kv-eso >/dev/null 2>&1; then
    ok "Secret do ESO (azure-kv-eso) já existe"; return
  fi
  if (( DRY )); then echo "  [dry-run] criaria o Secret external-secrets/azure-kv-eso"; return; fi
  espera "namespace external-secrets (operador do ESO)" h get namespace external-secrets
  local appid; appid=$(eso_appid)
  [[ -n "$appid" ]] || morre "SP do ESO não encontrado: rode ./raiz.sh cofre"
  if [[ -n "${ESO_SP_APPID:-}" ]]; then
    local s
    printf '  client secret do SP do ESO %s (VALUE; não aparece na tela): ' "$appid" >&2
    IFS= read -rs s || s=""; echo >&2
    [[ -n "$s" ]] || morre "client secret vazio: rode de novo e cole o valor entregue pela equipe de nuvem"
    printf '%s' "$s" | h create secret generic azure-kv-eso -n external-secrets \
      --from-literal=clientId="$appid" --from-file=clientSecret=/dev/stdin >/dev/null
    unset s
  else
    az ad app credential reset --id "$appid" --append --display-name raiz-eso --years 1 \
        --query password -o tsv | tr -d '\n' \
      | h create secret generic azure-kv-eso -n external-secrets \
          --from-literal=clientId="$appid" --from-file=clientSecret=/dev/stdin >/dev/null
  fi
  ok "Secret do ESO gravado no cluster (o valor não passou por disco nem pela tela)"
}

etapa_quay() {
  titulo "Quay: primeira conta"
  quay_ligado || { ok "Quay desligado no catálogo: nada a fazer"; return; }
  local host creds=creds/quay-admin.txt
  host=$(h -n quay-enterprise get route -l quay-component=quay -o jsonpath='{.items[0].spec.host}' 2>/dev/null || true)
  if [[ -z "$host" ]]; then
    (( DRY )) && { echo "  [dry-run] o Quay ainda não tem rota"; return; }
    espera "rota do Quay" bash -c "oc --context '$HUB_CONTEXT' -n quay-enterprise get route -l quay-component=quay -o name | grep -q ."
    host=$(h -n quay-enterprise get route -l quay-component=quay -o jsonpath='{.items[0].spec.host}')
  fi
  if [[ -f "$creds" ]] && grep -qx "QUAY_URL=https://$host" "$creds"; then
    ok "quayadmin já inicializado ($creds)"; return
  fi
  (( ! DRY )) || { echo "  [dry-run] criaria quayadmin em https://$host e gravaria $creds"; return; }
  quay_saudavel() { [[ "$(curl -sk -o /dev/null -w '%{http_code}' "https://$host/health/instance")" == 200 ]]; }
  espera "Quay respondendo" quay_saudavel
  local senha resp token
  senha=$(openssl rand -base64 24 | tr -d '/+=' | cut -c1-20)
  # corpo pelo stdin: a senha não aparece no argv (ps) nem no log
  resp=$(printf '{"username":"quayadmin","password":"%s","email":"quayadmin@example.com","access_token":true}' "$senha" \
         | curl -sk -X POST "https://$host/api/v1/user/initialize" -H 'Content-Type: application/json' --data @-)
  token=$(jq -r '.access_token // empty' <<<"$resp" 2>/dev/null || true)
  if [[ -z "$token" ]]; then
    aviso "o Quay já tem usuário ($(jq -r '.message // .error_message // "sem detalhe"' <<<"$resp" 2>/dev/null)): use a conta existente"
    return
  fi
  mkdir -p creds
  ( umask 077; printf 'QUAY_URL=https://%s\nQUAY_USER=quayadmin\nQUAY_PASSWORD=%s\nQUAY_API_TOKEN=%s\n' \
      "$host" "$senha" "$token" > "$creds" )
  chmod 600 "$creds"
  unset senha token resp
  ok "quayadmin criado: usuário e senha só em $creds (fora do Git)"
}

etapa_status() {
  titulo "Estado do hub"
  script "$AQUI/criar-cluster.sh" status "${DRYARG[@]}" || aviso "criar-cluster.sh status falhou"
  apps_json() { h -n openshift-gitops get applications.argoproj.io -o json; }
  pendentes() { apps_json | jq '[.items[] | select(.status.health.status != "Healthy" or .status.sync.status != "Synced")] | length'; }
  if (( ! DRY )); then
    local fim=$((SECONDS + ESPERA_SEGUNDOS)) n
    while n=$(pendentes 2>/dev/null) && [[ "$n" != 0 ]] && (( SECONDS < fim )); do
      echo "  $n Application(s) ainda sincronizando..."; sleep "$ESPERA_INTERVALO"
    done
  fi
  apps_json 2>/dev/null | jq -r '.items[] | "    \(.metadata.name)\t\(.status.sync.status // "-")\t\(.status.health.status // "-")"' || true
  [[ "$(pendentes 2>/dev/null || echo '?')" == 0 ]] && ok "todas as Applications Synced/Healthy" \
    || aviso "há Applications fora de Synced/Healthy: confira no Argo CD (algumas levam até 20 min)"

  local api console tenant client rota
  api=$(az aro hcp cluster show -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" --query properties.api.url -o tsv 2>/dev/null || true)
  console=$(az aro hcp cluster show -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" --query properties.console.url -o tsv 2>/dev/null || true)
  tenant=$(az account show --query tenantId -o tsv 2>/dev/null || true)
  client=${ENTRA_CLIENT_ID:-$(app_por_nome "${CLUSTER_NAME}-auth" 2>/dev/null || true)}
  rota() { h -n "$1" get route "$2" -o jsonpath='{.spec.host}' 2>/dev/null || true; }
  echo
  echo "  Console:  ${console:-?}"
  rota=$(rota openshift-gitops openshift-gitops-server); [[ -z "$rota" ]] || echo "  Argo CD:  https://$rota"
  if quay_ligado; then
    rota=$(h -n quay-enterprise get route -l quay-component=quay -o jsonpath='{.items[0].spec.host}' 2>/dev/null || true)
    [[ -z "$rota" ]] || echo "  Quay:     https://$rota   (quayadmin: creds/quay-admin.txt)"
  fi
  rota=$(rota stackrox central); [[ -z "$rota" ]] || echo "  ACS:      https://$rota"
  echo
  echo "  Login pelo Entra ID, na sua estação (precisa do oc-oidc; README do aro-hcp, 6.7):"
  echo "    oc login ${api:-<api>} --issuer-url https://login.microsoftonline.com/${tenant:-<tenant>}/v2.0 \\"
  echo "      --exec-plugin oc-oidc --client-id ${client:-<client-id>} --extra-scopes profile"
}

# ---- execução -----------------------------------------------------------------
(( DRY )) && titulo "DRY-RUN: só leitura"
for e in "${ETAPAS[@]}"; do
  ETAPA_ATUAL=$e
  if [[ "$e" != parametros && "$e" != ferramentas ]]; then [[ -n "${CLUSTER_NAME:-}" ]] || carrega_env; fi
  "etapa_${e//-/_}"
done
ETAPA_ATUAL=""
titulo "Pronto"
