#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  Cria o primeiro cluster: ARO HCP (OpenShift CLUSTER_VERSION, padrão 4.22), o
#  node pool de workers e o contexto do kubeconfig (HUB_CONTEXT, padrão "hub").
#  Roda depois de prereqs-azure.sh: lê devops/aro-hcp/aro-hcp.env e os IDs de
#  devops/aro-hcp/.saida/<cluster>.env.
#
#    ./devops/aro-hcp/criar-cluster.sh cluster    cria o cluster (control plane) e espera "Succeeded"
#    ./devops/aro-hcp/criar-cluster.sh nodepool   cria o node pool de workers e espera "Succeeded"
#    ./devops/aro-hcp/criar-cluster.sh acesso     credencial admin temporária → contexto HUB_CONTEXT
#    ./devops/aro-hcp/criar-cluster.sh status     estado, versão, URLs da API e do console
#    ./devops/aro-hcp/criar-cluster.sh logs       falhas do activity log (RG do cliente e gerenciado), últimas LOGS_HORAS (3)
#    ./devops/aro-hcp/criar-cluster.sh tudo       cluster + nodepool + acesso + status (padrão)
#    ./devops/aro-hcp/criar-cluster.sh entra      login pelo Entra ID: app, external-auth, console (entra-id.sh)
#    ./devops/aro-hcp/criar-cluster.sh importar   importa no ACM do hub, com creds/pull-secret.txt (importar.sh)
#    várias etapas em sequência: ./devops/aro-hcp/criar-cluster.sh status logs
#
#  --dry-run (em qualquer posição): só lê do Azure e mostra o que criaria.
#  Idempotente: cluster/node pool que já existem são reaproveitados (e esperados,
#  se ainda estiverem provisionando). Pode interromper (Ctrl+C) e rodar de novo.
#  Tempos típicos: cluster 15-20 min, node pool ~10 min.
#  Enquanto espera, lê a cada ~2 min o activity log dos dois resource groups:
#  falhas aparecem na hora, e as que não se resolvem sozinhas (policy, quota,
#  SKU) param o script com a mensagem do Azure, sem esperar o tempo esgotar.
# ---------------------------------------------------------------------------
set -euo pipefail
# Na raiz do clone, se houver; fora do Git (testes) fica onde está e usa as variáveis.
if raiz=$(git rev-parse --show-toplevel 2>/dev/null); then cd "$raiz"; fi
# lib-az.sh fica ao lado do script
ARO_HCP_LIB=${ARO_HCP_LIB:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib-az.sh}
ENV_FILE=${ARO_HCP_ENV:-devops/aro-hcp/aro-hcp.env}
if [[ ! -f "$ENV_FILE" ]]; then
  printf '  \033[31m✘\033[0m %s não existe: cp devops/aro-hcp/aro-hcp.env.example devops/aro-hcp/aro-hcp.env e preencha\n' "$ENV_FILE" >&2; exit 1
fi
if grep -qE '^[A-Z0-9_]+="?PLACEHOLDER' "$ENV_FILE"; then
  printf '  \033[31m✘\033[0m %s ainda tem PLACEHOLDER em: %s\n' "$ENV_FILE" \
    "$(grep -oE '^[A-Z0-9_]+="?PLACEHOLDER' "$ENV_FILE" | cut -d= -f1 | tr '\n' ' ')" >&2; exit 1
fi
# shellcheck source=aro-hcp.env.example
source "$ENV_FILE"

DRY=0; ARGS=()
for a in "$@"; do [[ "$a" == "--dry-run" ]] && DRY=1 || ARGS+=("$a"); done
set -- "${ARGS[@]:-}"
ETAPAS=("$@"); [[ -n "${ETAPAS[0]:-}" ]] || ETAPAS=(tudo)   # uma ou mais, em sequência
ETAPA="${ETAPAS[*]}"
for e in "${ETAPAS[@]}"; do
  [[ " cluster nodepool acesso status logs tudo entra importar " == *" $e "* ]] \
    || { sed -n '2,24p' "$0"; printf '  \033[31m✘\033[0m etapa desconhecida: %s\n' "$e" >&2; exit 1; }
done

# Um .env de laboratório com HUB_CONTEXT=hub gravaria o kubeconfig dele por cima do contexto do hub
if [[ " ${ETAPAS[*]} " == *" acesso "* || " ${ETAPAS[*]} " == *" tudo "* ]] && [[ "${HUB_CONTEXT:-}" == "${ACM_HUB_CONTEXT:-hub}" ]] \
   && [[ "$(readlink -f "$ENV_FILE")" != "$(readlink -f devops/aro-hcp/aro-hcp.env 2>/dev/null || true)" ]]; then
  printf '  \033[31m✘\033[0m %s tem HUB_CONTEXT=${HUB_CONTEXT:-}, que é o contexto do cluster raiz: no .env de um laboratório use HUB_CONTEXT=<nome do laboratório> (README, capítulo 10)\n' "$ENV_FILE" >&2
  exit 1
fi

# importar sem o pull secret da Red Hat: avisa antes de qualquer chamada ao Azure
if [[ " ${ETAPAS[*]} " == *" importar "* ]] && (( ! DRY )) \
   && ! jq -e '.auths | length > 0' "${PULL_SECRET_FILE:-creds/pull-secret.txt}" >/dev/null 2>&1; then
  printf '  \033[31m✘\033[0m pull secret da Red Hat ausente ou inválido em %s: baixe em https://console.redhat.com/openshift/downloads (Pull secret) e salve em creds/pull-secret.txt (chmod 600)\n' "${PULL_SECRET_FILE:-creds/pull-secret.txt}" >&2
  exit 1
fi

# shellcheck source=lib-az.sh
source "$ARO_HCP_LIB"

SAIDA_ENV="${ARO_HCP_SAIDA_DIR:-devops/aro-hcp/.saida}/${CLUSTER_NAME}.env"
TIMEOUT_CLUSTER_MIN=${TIMEOUT_CLUSTER_MIN:-60}
TIMEOUT_NODEPOOL_MIN=${TIMEOUT_NODEPOOL_MIN:-40}
CP_OPERADORES=(cluster-api-azure control-plane cloud-controller-manager ingress
               disk-csi-driver file-csi-driver image-registry cloud-network-config)
[[ "$KMS_ENABLED" == "true" ]] && CP_OPERADORES+=(kms)
DP_OPERADORES=(disk-csi-driver file-csi-driver image-registry)

var_mi() { echo "$1_$(echo "$2" | tr 'a-z-' 'A-Z_')_MI_ID"; }   # cp ingress → CP_INGRESS_MI_ID

estado_cluster()  { az aro hcp cluster show -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" \
                      --query properties.provisioningState -o tsv 2>/dev/null; }
estado_nodepool() { az aro hcp cluster nodepool show --cluster-name "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" \
                      -n "$NP_NAME" --query properties.provisioningState -o tsv 2>/dev/null; }

grupo_gerenciado() { az aro hcp cluster show -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" \
                       --query properties.platform.managedResourceGroup -o tsv 2>/dev/null; }
criado_em() {   # $1 = cluster | nodepool → systemData.createdAt (ISO, sem fração)
  local q=(az aro hcp cluster show -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME")
  [[ $1 == nodepool ]] && q=(az aro hcp cluster nodepool show --cluster-name "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" -n "$NP_NAME")
  # vazio se ainda não existe (o az sai com código 3: não pode derrubar o script)
  { "${q[@]}" --query systemData.createdAt -o tsv 2>/dev/null || true; } | sed -E 's/\.[0-9]+//; s/\+00:00$/Z/'
}
agora_menos() { date -u -d "-$1 min" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v-"$1"M +%Y-%m-%dT%H:%M:%SZ; }

# Erros que não se resolvem esperando
FALHAS_FATAIS='RequestDisallowedByPolicy|QuotaExceeded|OperationNotAllowed|SkuNotAvailable|InvalidResourceLocation|LocationNotAvailableForResourceType'

# Falhas do activity log desde $1 (ISO UTC), no RG do cliente e no gerenciado.
# Saída: "hh:mm:ssZ<TAB>código<TAB>recurso<TAB>mensagem", sem repetição
falhas_azure() {
  local desde=$1 rg mrg; mrg=$(grupo_gerenciado || true)
  for rg in "$CUSTOMER_RG_NAME" $mrg; do
    az monitor activity-log list -g "$rg" --start-time "$desde" -o json 2>/dev/null \
      | jq -r '.[] | select(.status.value=="Failed")
               | select(.operationName.value != "Microsoft.Authorization/policies/deny/action")
               | (.properties.statusMessage // "") as $m
               | (($m | fromjson? | .error) // {code: (.subStatus.value // "?"), message: $m}) as $e
               | "\(.eventTimestamp[11:19])Z\t\($e.code // "?")\t\(.resourceId | split("/") | last)\t\(($e.message // "") | gsub("\\s+"; " ") | .[0:400])"'
  done | sort -t$'\t' -k2,3 -u | sort
}

# Espera "Succeeded", mostrando cada mudança de estado e as falhas novas do activity log.
# $1 rótulo, $2 minutos, $3 desde (ISO UTC), resto = comando do estado.
# Retorna 0 Succeeded, 1 Failed/Canceled, 2 falha fatal no activity log.
aguardar() {
  local rotulo=$1 max=$2 desde=$3; shift 3
  local inicio=$SECONDS estado anterior="" volta=0 vistas="" linha fatal=0
  while :; do
    estado=$("$@" || echo "?")
    if [[ "$estado" != "$anterior" ]]; then
      printf '  %s  %s: %s (%d min)\n' "$(date +%H:%M:%S)" "$rotulo" "$estado" $(( (SECONDS - inicio) / 60 ))
      anterior=$estado
    fi
    case $estado in
      Succeeded)       return 0 ;;
      Failed|Canceled) return 1 ;;
    esac
    if (( volta % 4 == 0 )); then                       # activity log a cada ~2 min
      while IFS= read -r linha; do
        [[ -n "$linha" && "$vistas" != *"$linha"* ]] || continue
        vistas+="$linha"$'\n'
        IFS=$'\t' read -r h cod rec msg <<<"$linha"
        if [[ "$cod" =~ ^($FALHAS_FATAIS)$ ]]; then erro "$h $cod em $rec: $msg"; fatal=1
        else aviso "$h $cod em $rec: $msg"; fi
      done < <(falhas_azure "$desde")
      (( fatal )) && return 2
      # sinal de vida: sem isto a tela fica parada vários minutos no mesmo estado
      (( volta > 0 )) && printf '  %s  %s: ainda %s (%d min)\n' \
        "$(date +%H:%M:%S)" "$rotulo" "$estado" $(( (SECONDS - inicio) / 60 ))
    fi
    volta=$((volta + 1))
    (( SECONDS - inicio < max * 60 )) || morre "$rotulo: $max min sem concluir (estado $estado); rode de novo para continuar esperando ou veja './devops/aro-hcp/criar-cluster.sh logs'"
    sleep 30
  done
}

# ---------------------------------------------------------------------------
preparar() {
  titulo "Conferência"
  command -v jq >/dev/null || morre "jq não encontrado"
  [[ -f "$SAIDA_ENV" ]] || morre "$SAIDA_ENV não existe: rode antes ./devops/aro-hcp/prereqs-azure.sh"
  local loc_env=$LOCATION
  # shellcheck disable=SC1090
  source "$SAIDA_ENV"
  [[ "${LOCATION,,}" == "${loc_env,,}" ]] \
    || morre "$SAIDA_ENV é de $LOCATION, mas $ENV_FILE pede $loc_env: rode antes ./devops/aro-hcp/prereqs-azure.sh"
  ok "IDs dos pré-requisitos: $SAIDA_ENV ($LOCATION)"

  local v s faltam=()
  for v in SUBNET_ID VNET_INTEGRATION_SUBNET_ID NSG_ID SERVICE_MANAGED_IDENTITY_MI_ID; do
    [[ -n "${!v:-}" && "${!v}" != "<"* ]] || faltam+=("$v")
  done
  for s in "${CP_OPERADORES[@]}"; do v=$(var_mi CP "$s"); [[ -n "${!v:-}" && "${!v}" != "<"* ]] || faltam+=("$v"); done
  for s in "${DP_OPERADORES[@]}"; do v=$(var_mi DP "$s"); [[ -n "${!v:-}" && "${!v}" != "<"* ]] || faltam+=("$v"); done
  exigir_kms_pela_cli
  if [[ "$KMS_ENABLED" == "true" ]]; then
    for v in KEYVAULT_NAME KMS_KEY_NAME KMS_KEY_VERSION; do
      [[ -n "${!v:-}" && "${!v}" != "<"* ]] || faltam+=("$v")
    done
  fi
  (( ${#faltam[@]} == 0 )) || morre "faltam no $SAIDA_ENV: ${faltam[*]} (rode prereqs-azure.sh de novo)"

  existe az account show || morre "sem login no Azure: rode 'az login'"
  local atual; atual=$(az account show --query id -o tsv)
  [[ "$atual" == "$SUBSCRIPTION_ID" ]] \
    || morre "subscription atual ($atual) não é a dos pré-requisitos ($SUBSCRIPTION_ID): az account set -s $SUBSCRIPTION_ID"
  ok "subscription $(az account show --query name -o tsv) ($SUBSCRIPTION_ID)"
  existe az aro hcp --help || morre "este az não tem 'az aro hcp': rode ./devops/aro-hcp/prereqs-azure.sh az-cli"
  if ! checar_policy_regiao "$LOCATION" "$SUBSCRIPTION_ID"; then
    local so_leitura=1 e
    for e in "${ETAPAS[@]}"; do [[ $e == status || $e == logs ]] || so_leitura=0; done
    if (( DRY || so_leitura )); then
      aviso "região bloqueada por policy: os workers seriam negados (etapa $ETAPA segue)"
    else
      morre "troque LOCATION em $ENV_FILE (e recrie os pré-requisitos nessa região)"
    fi
  fi
}

versoes() {   # $1 = --control-plane | --node-pools → lista de versões do CHANNEL_GROUP
  az aro hcp get-versions -l "$LOCATION" "$1" -o json 2>/dev/null \
    | jq -r --arg c "$CHANNEL_GROUP" '.[] | select(.ChannelGroup==$c) | .Name' | sort -V
}

cluster() {
  titulo "Cluster $CLUSTER_NAME (OpenShift $CLUSTER_VERSION, canal $CHANNEL_GROUP)"
  local estado desde; estado=$(estado_cluster || true)
  desde=$(criado_em cluster); desde=${desde:-$(agora_menos 1)}

  if [[ -z "$estado" ]]; then
    versoes --control-plane | grep -qx "$CLUSTER_VERSION" \
      || morre "versão $CLUSTER_VERSION indisponível em $LOCATION ($CHANNEL_GROUP): $(versoes --control-plane | tr '\n' ' ')"
    ok "versão $CLUSTER_VERSION disponível em $LOCATION"

    local s v idf=() kmsf=()
    for s in "${CP_OPERADORES[@]}"; do v=$(var_mi CP "$s"); idf+=(--assign-control-plane-operator-identity "$s" "${!v}"); done
    for s in "${DP_OPERADORES[@]}"; do v=$(var_mi DP "$s"); idf+=(--assign-data-plane-operator-identity "$s" "${!v}"); done
    [[ "$KMS_ENABLED" == "true" ]] && kmsf=(--kms-vault-name "$KEYVAULT_NAME" --vault-visibility Public
                                            --kms-active-key "{name:$KMS_KEY_NAME,version:$KMS_KEY_VERSION}")
    # shellcheck disable=SC2207  # duas palavras fixas, sem espaço nem glob
    [[ "$KMS_ENABLED" == "true" ]] && kmsf+=($(flags_key_management_mode))

    run az aro hcp cluster create -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" -l "$LOCATION" \
      --version "$CLUSTER_VERSION" --channel-group "$CHANNEL_GROUP" \
      --subnet-id "$SUBNET_ID" --vnet-integration-subnet-id "$VNET_INTEGRATION_SUBNET_ID" --nsg "$NSG_ID" \
      "${kmsf[@]}" \
      --assign-service-managed-identity "$SERVICE_MANAGED_IDENTITY_MI_ID" "${idf[@]}" \
      --no-wait -o none
    (( DRY )) && return
    ok "criação pedida; acompanhando (15-20 min)"
  elif [[ "$estado" == "Succeeded" ]]; then
    ok "já existe e está Succeeded"; return
  elif [[ "$estado" == "Failed" || "$estado" == "Canceled" ]]; then
    morre "cluster existe com estado $estado: veja 'az aro hcp cluster show -n $CLUSTER_NAME -g $CUSTOMER_RG_NAME'; para recomeçar, 'az aro hcp cluster delete -n $CLUSTER_NAME -g $CUSTOMER_RG_NAME' e rode de novo"
  else
    ok "já existe com estado $estado: acompanhando"
    (( DRY )) && return
  fi

  local rc=0; aguardar "cluster" "$TIMEOUT_CLUSTER_MIN" "$desde" estado_cluster || rc=$?
  (( rc == 2 )) && morre "o Azure está recusando recursos do cluster (acima); corrija e, se preciso, apague o cluster e rode de novo"
  (( rc == 0 )) || morre "cluster terminou como $(estado_cluster): veja './devops/aro-hcp/criar-cluster.sh logs'"
  ok "cluster pronto"
}

nodepool() {
  titulo "Node pool $NP_NAME ($NP_REPLICAS x $NP_VM_SIZE)"
  local ec; ec=$(estado_cluster || true)
  if [[ "$ec" != "Succeeded" ]]; then
    (( DRY )) && { aviso "cluster ainda não está Succeeded (${ec:-inexistente}): dry-run só descreve"; }
    (( DRY )) || morre "cluster não está Succeeded (${ec:-inexistente}): rode antes a etapa 'cluster'"
  fi

  local estado desde; estado=$(estado_nodepool || true)
  desde=$(criado_em nodepool); desde=${desde:-$(agora_menos 1)}
  if [[ -z "$estado" ]]; then
    local disponiveis; disponiveis=$(versoes --node-pools | grep "^${CLUSTER_VERSION//./\\.}\." || true)
    if [[ -z "$NP_VERSION" ]]; then
      NP_VERSION=$(tail -1 <<<"$disponiveis")
      [[ -n "$NP_VERSION" ]] || morre "nenhuma versão $CLUSTER_VERSION.z para node pool em $LOCATION"
      ok "versão do node pool: $NP_VERSION (a mais nova do $CLUSTER_VERSION)"
    else
      grep -qx "$NP_VERSION" <<<"$disponiveis" \
        || morre "NP_VERSION=$NP_VERSION indisponível; opções: $(tr '\n' ' ' <<<"$disponiveis")"
      ok "versão do node pool: $NP_VERSION"
    fi
    checar_quota "$LOCATION" "$NP_VM_SIZE" "$NP_REPLICAS" \
      || { (( DRY )) && aviso "sem quota: o create abaixo falharia"; } \
      || morre "sem quota para o node pool (ajuste NP_REPLICAS/NP_VM_SIZE ou peça aumento)"
    run az aro hcp cluster nodepool create --cluster-name "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" \
      -n "$NP_NAME" --replicas "$NP_REPLICAS" --vm-size "$NP_VM_SIZE" \
      --version "$NP_VERSION" --channel-group "$CHANNEL_GROUP" --no-wait -o none
    (( DRY )) && return
    ok "criação pedida; acompanhando (~10 min)"
  elif [[ "$estado" == "Succeeded" ]]; then
    ok "já existe e está Succeeded"; return
  elif [[ "$estado" == "Failed" || "$estado" == "Canceled" ]]; then
    morre "node pool existe com estado $estado: 'az aro hcp cluster nodepool delete --cluster-name $CLUSTER_NAME -g $CUSTOMER_RG_NAME -n $NP_NAME' e rode de novo"
  else
    ok "já existe com estado $estado: acompanhando"
    (( DRY )) && return
  fi

  local rc=0; aguardar "node pool" "$TIMEOUT_NODEPOOL_MIN" "$desde" estado_nodepool || rc=$?
  (( rc == 2 )) && morre "o Azure está recusando as VMs do node pool (acima): o node pool não vai concluir; corrija, 'az aro hcp cluster nodepool delete --cluster-name $CLUSTER_NAME -g $CUSTOMER_RG_NAME -n $NP_NAME' e rode de novo"
  (( rc == 0 )) || morre "node pool terminou como $(estado_nodepool): veja './devops/aro-hcp/criar-cluster.sh logs'"
  ok "node pool pronto"
}

acesso() {
  titulo "Acesso: contexto '$HUB_CONTEXT'"
  local arq=${KUBECONFIG:-$HOME/.kube/config}; arq=${arq%%:*}
  if [[ "$(estado_cluster || true)" != "Succeeded" ]]; then
    (( DRY )) && { echo "  [dry-run] az aro hcp cluster request-credential --admin --context $HUB_CONTEXT --file $arq"; return; }
    morre "cluster não está Succeeded: rode antes a etapa 'cluster'"
  fi
  run az aro hcp cluster request-credential -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" \
    --admin --context "$HUB_CONTEXT" --overwrite-existing --file "$arq" -o none
  (( DRY )) && return
  ok "credencial admin temporária gravada em $arq (contexto $HUB_CONTEXT)"
  aviso "é uma credencial de emergência: configure o login pelo Entra ID: criar-cluster.sh entra"
  if command -v oc >/dev/null; then
    oc --context "$HUB_CONTEXT" get clusterversion 2>&1 | sed 's/^/  /' || aviso "API ainda não respondeu"
    oc --context "$HUB_CONTEXT" get nodes 2>&1 | sed 's/^/  /' || true
  else
    aviso "oc não encontrado: confira com 'oc --context $HUB_CONTEXT get nodes' depois de instalá-lo"
  fi
}

# Etapas que rodam um script ao lado deste, com o mesmo .env
ao_lado() {
  local script=$1 nome=$2
  titulo "$nome"
  if [[ "$(estado_cluster || true)" != "Succeeded" ]]; then
    (( DRY )) && { echo "  [dry-run] $script (o cluster ainda não está Succeeded)"; return; }
    morre "cluster não está Succeeded: rode antes a etapa 'cluster'"
  fi
  (( DRY )) && { echo "  [dry-run] ARO_HCP_ENV=$ENV_FILE $script"; return; }
  ARO_HCP_ENV="$ENV_FILE" bash "$(dirname "$ARO_HCP_LIB")/$script"
}

status() {
  titulo "Status"
  local json
  if ! json=$(az aro hcp cluster show -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" -o json 2>/dev/null); then
    aviso "cluster $CLUSTER_NAME não existe em $CUSTOMER_RG_NAME"; return
  fi
  jq -r '.properties | "  cluster:   \(.provisioningState // "?")  versão \(.version.id // "?") (\(.version.channelGroup // "?"))",
                       "  API:       \(.api.url // "?")",
                       "  console:   \(.console.url // "?")"' <<<"$json"
  echo "  node pool: $NP_NAME $(estado_nodepool || echo inexistente)"
}

logs() {
  local horas=${LOGS_HORAS:-3} linhas
  titulo "Falhas no activity log (últimas $horas h): $CUSTOMER_RG_NAME e RG gerenciado"
  linhas=$(falhas_azure "$(agora_menos $((horas * 60)))")
  if [[ -z "$linhas" ]]; then ok "nenhuma falha"; return; fi
  while IFS=$'\t' read -r h cod rec msg; do
    printf '  %s  \033[31m%s\033[0m  %s\n      %s\n' "$h" "$cod" "$rec" "$msg"
  done <<<"$linhas"
}

# ---------------------------------------------------------------------------
(( DRY )) && titulo "DRY-RUN: nada será criado"
garantir_az
preparar
for e in "${ETAPAS[@]}"; do
  case $e in
    cluster)  cluster ;;
    nodepool) nodepool ;;
    acesso)   acesso ;;
    status)   status ;;
    logs)     logs ;;
    tudo)     cluster; nodepool; acesso; status ;;
    entra)    ao_lado entra-id.sh "Login pelo Entra ID" ;;
    importar) ao_lado importar.sh "Importação no ACM" ;;
  esac
done
titulo "Fim ($ETAPA)"
