#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  Pré-requisitos do Azure para o primeiro cluster: ARO HCP (Azure Red Hat
#  OpenShift com hosted control planes), que depois recebe o ACM e vira o hub.
#
#  Este script NÃO cria o cluster. Ele prepara tudo de que o
#  `az aro hcp cluster create` precisa e grava os IDs em
#  devops/aro-hcp/.saida/<cluster>.env, lido depois por criar-cluster.sh.
#
#    ./devops/aro-hcp/prereqs-azure.sh az-cli       instala ou atualiza o Azure CLI (roda antes de toda etapa)
#    ./devops/aro-hcp/prereqs-azure.sh verificar    login, permissões, região (inclui Azure Policy), providers, quota (só lê)
#    ./devops/aro-hcp/prereqs-azure.sh providers    registra os resource providers
#    ./devops/aro-hcp/prereqs-azure.sh rede         resource group, NSG, VNet, subnet de workers e de integração
#    ./devops/aro-hcp/prereqs-azure.sh identidades  12 ou 13 user-assigned managed identities
#    ./devops/aro-hcp/prereqs-azure.sh kms          Key Vault (RBAC) + chave RSA do etcd (se KMS_ENABLED=true)
#    ./devops/aro-hcp/prereqs-azure.sh papeis       atribuições de papel das identidades (VNet, NSG, KV, MIs)
#    ./devops/aro-hcp/prereqs-azure.sh saida        grava o .env com os IDs para o criar-cluster.sh
#    ./devops/aro-hcp/prereqs-azure.sh tudo         todas as etapas acima, nesta ordem (padrão)
#
#  --dry-run (em qualquer posição): só lê do Azure e mostra o que criaria.
#  Idempotente: pode rodar de novo, porque o que já existe é mantido.
#  Parâmetros: devops/aro-hcp/aro-hcp.env (ou ARO_HCP_ENV=/caminho/outro.env).
#
#  Azure CLI: se faltar ou estiver abaixo de 2.93, o script resolve sozinho:
#    macOS              brew install/upgrade azure-cli
#    Debian/Ubuntu      repositório oficial da Microsoft (aka.ms/InstallAzureCLIDeb, pede sudo)
#    RHEL/Fedora com o RPM da Microsoft   dnf upgrade azure-cli (pede sudo)
#    demais casos, e se o pacote do sistema não chegar à versão mínima
#                       venv Python do usuário, sem sudo: ~/.local/share/azure-cli-venv
#  AZ_AUTO_UPDATE=false (no .env ou no ambiente) só avisa e para.
#
#  Referência: learn.microsoft.com/azure/openshift/quickstart-create-default-hosted-cluster
#              learn.microsoft.com/azure/openshift/howto-create-custom-hosted-cluster
# ---------------------------------------------------------------------------
set -euo pipefail
# No notebook roda na raiz do clone; no Job (sem Git) fica onde está e usa as variáveis.
if raiz=$(git rev-parse --show-toplevel 2>/dev/null); then cd "$raiz"; fi
# Resolve o link simbólico de devops/aro-hcp para achar o lib-az.sh ao lado do script real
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
  [[ " az-cli verificar providers rede identidades kms papeis saida tudo " == *" $e "* ]] \
    || { sed -n '2,25p' "$0"; printf '  \033[31m✘\033[0m etapa desconhecida: %s\n' "$e" >&2; exit 1; }
done

SAIDA_DIR=${ARO_HCP_SAIDA_DIR:-devops/aro-hcp/.saida}
SAIDA_ENV="$SAIDA_DIR/${CLUSTER_NAME}.env"
PROVIDERS=(Microsoft.RedHatOpenShift Microsoft.Compute Microsoft.Storage Microsoft.Authorization
           Microsoft.Network Microsoft.ManagedIdentity Microsoft.KeyVault)

# Identidades: chave usada no `az aro hcp cluster create` → sufixo do nome
CP_OPERADORES=(cluster-api-azure control-plane cloud-controller-manager ingress
               disk-csi-driver file-csi-driver image-registry cloud-network-config)
[[ "$KMS_ENABLED" == "true" ]] && CP_OPERADORES+=(kms)
DP_OPERADORES=(disk-csi-driver file-csi-driver image-registry)

# Papéis built-in (GUIDs da documentação do ARO HCP)
ROLE_READER=acdd72a7-3385-48ef-bd42-f606fba81ae7
ROLE_CLUSTER_API_PROVIDER=88366f10-ed47-4cc0-9fab-c8a06148393e
ROLE_CONTROL_PLANE_OPERATOR=fc0c873f-45e9-4d0d-a7d1-585aab30c6ed
ROLE_CLOUD_CONTROLLER_MANAGER=a1f96423-95ce-4224-ab27-4e3dc72facd4
ROLE_INGRESS_OPERATOR=0336e1d3-7a87-462b-b6db-342b63f7802c
ROLE_FILE_STORAGE_OPERATOR=0d7aedc0-15fd-4a67-a412-efad370c947e
ROLE_IMAGE_REGISTRY_OPERATOR=8b32b316-c2f5-4ddf-b05b-83dacd2d08b5
ROLE_NETWORK_OPERATOR=be7a6435-15ae-4171-8f30-4a343eff9e8f
ROLE_FEDERATED_CREDENTIAL=ef318e2a-8334-4a05-9e4a-295a196c6a6e
ROLE_HCP_SERVICE_MI=c0ff367d-66d8-445e-917c-583feb0ef0d4
ROLE_KV_CRYPTO_USER=12338af0-0e69-4776-bea7-57ae8d297424
ROLE_KV_CRYPTO_OFFICER=14b46e9e-c2b7-41b4-b07b-48a6ebf60603

# shellcheck source=lib-az.sh
source "$ARO_HCP_LIB"

mi_nome()  { echo "${CLUSTER_NAME}-$1"; }                       # cp-ingress → hub-aro-hcp-cp-ingress
mi_var()   { echo "$1" | tr 'a-z-' 'A-Z_'; }                    # cp-ingress → CP_INGRESS
mi_campo() {   # $1 = sufixo, $2 = id | principalId
  az identity show -g "$CUSTOMER_RG_NAME" -n "$(mi_nome "$1")" --query "$2" -o tsv 2>/dev/null \
    || echo "<$2-de-$(mi_nome "$1")>"
}
id_de() {      # IDs de rede/KV; no dry-run um placeholder se ainda não existe
  case $1 in
    vnet)        az network vnet show -g "$CUSTOMER_RG_NAME" -n "$CUSTOMER_VNET_NAME" --query id -o tsv ;;
    nsg)         az network nsg show -g "$CUSTOMER_RG_NAME" -n "$CUSTOMER_NSG" --query id -o tsv ;;
    subnet)      az network vnet subnet show -g "$CUSTOMER_RG_NAME" --vnet-name "$CUSTOMER_VNET_NAME" \
                   -n "$CUSTOMER_VNET_SUBNET1" --query id -o tsv ;;
    integration) az network vnet subnet show -g "$CUSTOMER_RG_NAME" --vnet-name "$CUSTOMER_VNET_NAME" \
                   -n "$CUSTOMER_VNET_INTEGRATION_SUBNET_NAME" --query id -o tsv ;;
    keyvault)    az keyvault show -g "$CUSTOMER_RG_NAME" -n "$KEYVAULT_NAME" --query id -o tsv ;;
  esac 2>/dev/null || echo "<id-de-$1>"
}

# Retenta: identidades recém-criadas levam alguns segundos para aparecer no Entra ID
com_retry() {
  local n
  for n in 1 2 3 4 5 6 7 8; do
    "$@" && return 0
    (( n < 8 )) && { aviso "falhou (tentativa $n/8), nova tentativa em 15s"; sleep 15; }
  done
  return 1
}

# ---------------------------------------------------------------------------

verificar() {
  titulo "Verificação"
  FALHAS=0
  command -v jq >/dev/null || morre "jq não encontrado"
  exigir_kms_pela_cli       # antes de criar qualquer recurso: sem KMS a criação do cluster falha no fim
  if existe az aro hcp --help; then ok "comando 'az aro hcp' disponível"
  else aviso "'az aro hcp' indisponível neste az: necessário só para criar o cluster"; fi

  existe az account show || morre "sem login no Azure: rode 'az login'"
  [[ -n "${AZ_SUBSCRIPTION_ID:-}" ]] && az account set --subscription "$AZ_SUBSCRIPTION_ID"
  SUBSCRIPTION_ID=$(az account show --query id -o tsv)
  ok "subscription: $(az account show --query name -o tsv) ($SUBSCRIPTION_ID)"

  # Regiões do ARO HCP direto do provider (a lista da documentação fica desatualizada)
  local regioes
  regioes=$(az provider show -n Microsoft.RedHatOpenShift -o json 2>/dev/null \
    | jq -r '.resourceTypes[] | select(.resourceType|ascii_downcase=="hcpopenshiftclusters") | .locations[]
             | ascii_downcase | gsub(" "; "")' | sort | tr '\n' ' ')
  if [[ -z "$regioes" ]]; then aviso "não consegui ler as regiões do ARO HCP no provider"
  elif [[ " $regioes" == *" ${LOCATION,,} "* ]]; then ok "região $LOCATION aceita ARO HCP"
  else erro "ARO HCP não existe em $LOCATION; regiões: $regioes"; FALHAS=1; fi
  [[ ${#KEYVAULT_NAME} -le 24 ]] || { erro "KEYVAULT_NAME com mais de 24 caracteres"; FALHAS=1; }

  # Permissões: Owner, ou Contributor + User Access Administrator (RG ou subscription)
  local oid tipo papeis
  tipo=$(az account show --query user.type -o tsv)
  if [[ "$tipo" == "user" ]]; then oid=$(az ad signed-in-user show --query id -o tsv 2>/dev/null || true)
  else oid=$(az ad sp show --id "$(az account show --query user.name -o tsv)" --query id -o tsv 2>/dev/null || true); fi
  DEPLOYER_OID=$oid; DEPLOYER_TYPE=$([[ "$tipo" == "user" ]] && echo User || echo ServicePrincipal)
  if [[ -n "$oid" ]]; then
    papeis=$(az role assignment list --assignee "$oid" --all --include-inherited --include-groups \
               --query "[?starts_with('/subscriptions/$SUBSCRIPTION_ID/resourceGroups/$CUSTOMER_RG_NAME', scope)].roleDefinitionName" \
               -o tsv 2>/dev/null | sort -u | tr '\n' ',' || true)
    if [[ ",$papeis" == *",Owner,"* ]] || \
       { [[ ",$papeis" == *",Contributor,"* ]] && [[ ",$papeis" == *",User Access Administrator,"* ]]; }; then
      ok "permissões suficientes (${papeis%,})"
    else
      aviso "não achei Owner ou Contributor+User Access Administrator para o RG (encontrado: ${papeis%,})"
      aviso "atribuições via grupo aninhado ou PIM podem não aparecer aqui"
    fi
  else
    aviso "não consegui ler o object id de quem está logado: permissões não verificadas"
  fi

  local p estado
  for p in "${PROVIDERS[@]}"; do
    estado=$(az provider show -n "$p" --query registrationState -o tsv 2>/dev/null || echo "sem permissão de leitura?")
    [[ "$estado" == "Registered" ]] && ok "provider $p" || aviso "provider $p: $estado (etapa 'providers' registra)"
  done

  checar_policy_regiao "$LOCATION" "$SUBSCRIPTION_ID" || FALHAS=1
  checar_quota "$LOCATION" "$NP_VM_SIZE" "$NP_REPLICAS" || FALHAS=1

  (( FALHAS == 0 )) || { (( DRY )) && aviso "há falhas acima (dry-run segue)" || morre "corrija as falhas acima"; }
}

providers() {
  titulo "Resource providers"
  local p
  for p in "${PROVIDERS[@]}"; do
    if [[ "$(az provider show -n "$p" --query registrationState -o tsv 2>/dev/null)" == "Registered" ]]; then
      ok "$p já registrado"
    else
      run az provider register --namespace "$p" --wait; ok "$p registrado"
    fi
  done
}

# Recurso já existente precisa estar em LOCATION (a rede e o Key Vault não mudam de região)
mesma_regiao() {   # $1 rótulo, $2 região do recurso
  [[ "${2,,}" == "${LOCATION,,}" ]] && return 0
  morre "$1 já existe em $2, mas LOCATION=$LOCATION: apague o cluster ('az aro hcp cluster delete -n $CLUSTER_NAME -g $CUSTOMER_RG_NAME --yes'), o RG ('az group delete -n $CUSTOMER_RG_NAME --yes') e purgue o Key Vault ('az keyvault purge -n $KEYVAULT_NAME'), ou use outros nomes no $ENV_FILE"
}

rede() {
  titulo "Resource group e rede"
  if existe az group show -n "$CUSTOMER_RG_NAME"; then ok "RG $CUSTOMER_RG_NAME já existe"
  else run az group create -n "$CUSTOMER_RG_NAME" -l "$LOCATION" -o none; ok "RG $CUSTOMER_RG_NAME criado"; fi

  if existe az network nsg show -g "$CUSTOMER_RG_NAME" -n "$CUSTOMER_NSG"; then
    mesma_regiao "NSG $CUSTOMER_NSG" "$(az network nsg show -g "$CUSTOMER_RG_NAME" -n "$CUSTOMER_NSG" --query location -o tsv)"
    ok "NSG $CUSTOMER_NSG já existe"
  else run az network nsg create -g "$CUSTOMER_RG_NAME" -n "$CUSTOMER_NSG" -l "$LOCATION" -o none; ok "NSG $CUSTOMER_NSG criado"; fi

  if existe az network vnet show -g "$CUSTOMER_RG_NAME" -n "$CUSTOMER_VNET_NAME"; then
    mesma_regiao "VNet $CUSTOMER_VNET_NAME" "$(az network vnet show -g "$CUSTOMER_RG_NAME" -n "$CUSTOMER_VNET_NAME" --query location -o tsv)"
    ok "VNet $CUSTOMER_VNET_NAME já existe"
  else
    run az network vnet create -g "$CUSTOMER_RG_NAME" -n "$CUSTOMER_VNET_NAME" -l "$LOCATION" \
      --address-prefixes "$VNET_CIDR" -o none
    ok "VNet $CUSTOMER_VNET_NAME criada ($VNET_CIDR)"
  fi

  # Workers: NSG do cliente associado
  if existe az network vnet subnet show -g "$CUSTOMER_RG_NAME" --vnet-name "$CUSTOMER_VNET_NAME" -n "$CUSTOMER_VNET_SUBNET1"; then
    ok "subnet $CUSTOMER_VNET_SUBNET1 já existe"
  else
    run az network vnet subnet create -g "$CUSTOMER_RG_NAME" --vnet-name "$CUSTOMER_VNET_NAME" \
      -n "$CUSTOMER_VNET_SUBNET1" --address-prefixes "$WORKER_SUBNET_CIDR" --nsg "$CUSTOMER_NSG" -o none
    ok "subnet $CUSTOMER_VNET_SUBNET1 criada ($WORKER_SUBNET_CIDR, NSG $CUSTOMER_NSG)"
  fi

  # Integração: delegada a Microsoft.RedHatOpenShift/hcpOpenShiftClusters, mesmo NSG (como no Bicep oficial).
  # As regras padrão do NSG (AllowVnetInBound/OutBound) já liberam 443/6443/8443 entre as duas subnets.
  if existe az network vnet subnet show -g "$CUSTOMER_RG_NAME" --vnet-name "$CUSTOMER_VNET_NAME" -n "$CUSTOMER_VNET_INTEGRATION_SUBNET_NAME"; then
    ok "subnet $CUSTOMER_VNET_INTEGRATION_SUBNET_NAME já existe"
    local d
    d=$(az network vnet subnet show -g "$CUSTOMER_RG_NAME" --vnet-name "$CUSTOMER_VNET_NAME" \
          -n "$CUSTOMER_VNET_INTEGRATION_SUBNET_NAME" --query "delegations[].serviceName" -o tsv)
    [[ "$d" == *"Microsoft.RedHatOpenShift/hcpOpenShiftClusters"* ]] \
      || aviso "subnet de integração SEM delegação a Microsoft.RedHatOpenShift/hcpOpenShiftClusters"
  else
    run az network vnet subnet create -g "$CUSTOMER_RG_NAME" --vnet-name "$CUSTOMER_VNET_NAME" \
      -n "$CUSTOMER_VNET_INTEGRATION_SUBNET_NAME" --address-prefixes "$INTEGRATION_SUBNET_CIDR" \
      --nsg "$CUSTOMER_NSG" --delegations Microsoft.RedHatOpenShift/hcpOpenShiftClusters -o none
    ok "subnet $CUSTOMER_VNET_INTEGRATION_SUBNET_NAME criada ($INTEGRATION_SUBNET_CIDR, delegada ao ARO HCP)"
  fi
}

identidades() {
  titulo "Managed identities"
  local s
  for s in "${CP_OPERADORES[@]/#/cp-}" "${DP_OPERADORES[@]/#/dp-}" service-managed-identity; do
    if existe az identity show -g "$CUSTOMER_RG_NAME" -n "$(mi_nome "$s")"; then ok "$(mi_nome "$s") já existe"
    else run az identity create -g "$CUSTOMER_RG_NAME" -n "$(mi_nome "$s")" -l "$LOCATION" -o none; ok "$(mi_nome "$s") criada"; fi
  done
}

kms() {
  titulo "Key Vault e chave do etcd (KMS)"
  if [[ "$KMS_ENABLED" != "true" ]]; then ok "KMS_ENABLED=$KMS_ENABLED: etapa pulada"; return; fi
  if existe az keyvault show -g "$CUSTOMER_RG_NAME" -n "$KEYVAULT_NAME"; then
    mesma_regiao "Key Vault $KEYVAULT_NAME" "$(az keyvault show -g "$CUSTOMER_RG_NAME" -n "$KEYVAULT_NAME" --query location -o tsv)"
    ok "Key Vault $KEYVAULT_NAME já existe"
  else
    if [[ -n "$(az keyvault list-deleted --query "[?name=='$KEYVAULT_NAME'].name" -o tsv 2>/dev/null)" ]]; then
      morre "Key Vault $KEYVAULT_NAME está em soft-delete: 'az keyvault purge -n $KEYVAULT_NAME' ou troque o nome"
    fi
    run az keyvault create -g "$CUSTOMER_RG_NAME" -n "$KEYVAULT_NAME" -l "$LOCATION" \
      --enable-rbac-authorization true -o none
    ok "Key Vault $KEYVAULT_NAME criado (RBAC)"
  fi
  # Quem roda o script precisa criar a chave: Key Vault Crypto Officer no vault
  [[ -n "${DEPLOYER_OID:-}" ]] || morre "object id de quem está logado desconhecido: rode a etapa 'verificar' junto"
  atribuir "$DEPLOYER_OID" "$ROLE_KV_CRYPTO_OFFICER" "$(id_de keyvault)" "você (Crypto Officer)" "$DEPLOYER_TYPE"

  if existe az keyvault key show --vault-name "$KEYVAULT_NAME" -n "$KMS_KEY_NAME"; then ok "chave $KMS_KEY_NAME já existe"
  elif (( DRY )); then echo "  [dry-run] az keyvault key create --vault-name $KEYVAULT_NAME -n $KMS_KEY_NAME --kty RSA --size 2048"
  else
    # o papel recém-atribuído leva alguns minutos para valer no data plane do Key Vault
    com_retry az keyvault key create --vault-name "$KEYVAULT_NAME" -n "$KMS_KEY_NAME" --kty RSA --size 2048 -o none \
      || morre "não foi possível criar a chave $KMS_KEY_NAME"
    ok "chave $KMS_KEY_NAME criada (RSA 2048)"
  fi
}

atribuir() {   # $1 principalId, $2 role GUID, $3 scope, $4 rótulo, $5 tipo (padrão ServicePrincipal)
  local pid=$1 role=$2 scope=$3 rotulo=$4 tipo=${5:-ServicePrincipal} n
  if [[ "$pid" == "<"* || "$scope" == "<"* ]]; then
    (( DRY )) || morre "$rotulo: identidade ou recurso não encontrado (rode as etapas anteriores)"
    echo "  [dry-run] $rotulo  (recurso ainda não existe)"; return
  fi
  n=$(az role assignment list --scope "$scope" --role "$role" -o json 2>/dev/null \
        | jq --arg p "$pid" --arg s "${scope,,}" '[.[] | select(.principalId==$p and (.scope|ascii_downcase)==$s)] | length' \
        || echo 0)
  if (( n > 0 )); then ok "$rotulo já atribuído"; return; fi
  if (( DRY )); then echo "  [dry-run] az role assignment create --role $role --assignee-object-id $pid --scope …/${scope##*/}  ($rotulo)"; return; fi
  com_retry az role assignment create --role "$role" --assignee-object-id "$pid" \
    --assignee-principal-type "$tipo" --scope "$scope" -o none \
    || morre "falha ao atribuir: $rotulo"
  ok "$rotulo"
}

papeis() {
  titulo "Atribuições de papel"
  local VNET NSG KV SMI s
  VNET=$(id_de vnet); NSG=$(id_de nsg)
  pid() { mi_campo "$1" principalId; }

  # Identidade → papel → escopo (conforme o Bicep oficial do ARO HCP)
  atribuir "$(pid cp-cluster-api-azure)"        $ROLE_CLUSTER_API_PROVIDER     "$VNET" "cp-cluster-api-azure: Cluster API Provider @ VNet"
  atribuir "$(pid cp-control-plane)"            $ROLE_CONTROL_PLANE_OPERATOR   "$VNET" "cp-control-plane: Control Plane Operator @ VNet"
  atribuir "$(pid cp-control-plane)"            $ROLE_CONTROL_PLANE_OPERATOR   "$NSG"  "cp-control-plane: Control Plane Operator @ NSG"
  atribuir "$(pid cp-cloud-controller-manager)" $ROLE_CLOUD_CONTROLLER_MANAGER "$VNET" "cp-cloud-controller-manager: Cloud Controller Manager @ VNet"
  atribuir "$(pid cp-cloud-controller-manager)" $ROLE_CLOUD_CONTROLLER_MANAGER "$NSG"  "cp-cloud-controller-manager: Cloud Controller Manager @ NSG"
  atribuir "$(pid cp-ingress)"                  $ROLE_INGRESS_OPERATOR         "$VNET" "cp-ingress: Ingress Operator @ VNet"
  atribuir "$(pid cp-file-csi-driver)"          $ROLE_FILE_STORAGE_OPERATOR    "$VNET" "cp-file-csi-driver: File Storage Operator @ VNet"
  atribuir "$(pid cp-file-csi-driver)"          $ROLE_FILE_STORAGE_OPERATOR    "$NSG"  "cp-file-csi-driver: File Storage Operator @ NSG"
  atribuir "$(pid cp-image-registry)"           $ROLE_IMAGE_REGISTRY_OPERATOR  "$VNET" "cp-image-registry: Image Registry Operator @ VNet"
  atribuir "$(pid cp-cloud-network-config)"     $ROLE_NETWORK_OPERATOR         "$VNET" "cp-cloud-network-config: Network Operator @ VNet"
  atribuir "$(pid dp-file-csi-driver)"          $ROLE_FILE_STORAGE_OPERATOR    "$VNET" "dp-file-csi-driver: File Storage Operator @ VNet"
  atribuir "$(pid dp-file-csi-driver)"          $ROLE_FILE_STORAGE_OPERATOR    "$NSG"  "dp-file-csi-driver: File Storage Operator @ NSG"
  atribuir "$(pid dp-image-registry)"           $ROLE_IMAGE_REGISTRY_OPERATOR  "$VNET" "dp-image-registry: Image Registry Operator @ VNet"

  if [[ "$KMS_ENABLED" == "true" ]]; then
    KV=$(id_de keyvault)
    atribuir "$(pid cp-kms)" $ROLE_KV_CRYPTO_USER "$KV" "cp-kms: Key Vault Crypto User @ Key Vault"
  fi

  # Service managed identity: rede, Reader nas identidades de control plane,
  # Federated Credential nas de data plane
  SMI=$(pid service-managed-identity)
  atribuir "$SMI" $ROLE_HCP_SERVICE_MI "$VNET" "service-managed-identity: HCP Service MI @ VNet"
  atribuir "$SMI" $ROLE_HCP_SERVICE_MI "$NSG"  "service-managed-identity: HCP Service MI @ NSG"
  for s in "${CP_OPERADORES[@]/#/cp-}"; do
    atribuir "$SMI" $ROLE_READER "$(mi_campo "$s" id)" "service-managed-identity: Reader @ $s"
  done
  for s in "${DP_OPERADORES[@]/#/dp-}"; do
    atribuir "$SMI" $ROLE_FEDERATED_CREDENTIAL "$(mi_campo "$s" id)" "service-managed-identity: Federated Credential @ $s"
  done
}

saida() {
  titulo "Saída: $SAIDA_ENV"
  local s kv_ver="" kid=""
  # versão = último segmento do kid (sem awk: a imagem do Job não o tem)
  [[ "$KMS_ENABLED" == "true" ]] && kid=$(az keyvault key show --vault-name "$KEYVAULT_NAME" -n "$KMS_KEY_NAME" \
      --query key.kid -o tsv 2>/dev/null || true)
  kv_ver=${kid##*/}
  {
    echo "# Gerado por devops/aro-hcp/prereqs-azure.sh em $(date -Iseconds). Não versionar."
    echo "SUBSCRIPTION_ID=\"${SUBSCRIPTION_ID:-$(az account show --query id -o tsv)}\""
    echo "LOCATION=\"$LOCATION\""
    echo "CLUSTER_NAME=\"$CLUSTER_NAME\""
    echo "CUSTOMER_RG_NAME=\"$CUSTOMER_RG_NAME\""
    echo "VNET_ID=\"$(id_de vnet)\""
    echo "NSG_ID=\"$(id_de nsg)\""
    echo "SUBNET_ID=\"$(id_de subnet)\""
    echo "VNET_INTEGRATION_SUBNET_ID=\"$(id_de integration)\""
    for s in "${CP_OPERADORES[@]/#/cp-}" "${DP_OPERADORES[@]/#/dp-}" service-managed-identity; do
      echo "$(mi_var "$s")_MI_ID=\"$(mi_campo "$s" id)\""
    done
    if [[ "$KMS_ENABLED" == "true" ]]; then
      echo "KEYVAULT_NAME=\"$KEYVAULT_NAME\""
      echo "KMS_KEY_NAME=\"$KMS_KEY_NAME\""
      echo "KMS_KEY_VERSION=\"${kv_ver:-<versao-da-chave>}\""
    fi
  } > "$SAIDA_ENV.tmp"
  if (( DRY )); then cat "$SAIDA_ENV.tmp"; rm -f "$SAIDA_ENV.tmp"; else mv "$SAIDA_ENV.tmp" "$SAIDA_ENV"; ok "gravado"; fi

  titulo "Próximo passo"
  echo "  ./devops/aro-hcp/criar-cluster.sh            # cluster $CLUSTER_VERSION + node pool + contexto '$HUB_CONTEXT'"
}

# ---------------------------------------------------------------------------
mkdir -p "$SAIDA_DIR"
(( DRY )) && titulo "DRY-RUN: nada será criado"
garantir_az
[[ "$ETAPA" == az-cli ]] || verificar        # toda etapa (menos az-cli) começa pela verificação
for e in "${ETAPAS[@]}"; do
  case $e in
    providers)   providers ;;
    rede)        rede ;;
    identidades) identidades ;;
    kms)         kms ;;
    papeis)      papeis ;;
    saida)       saida ;;
    tudo)        providers; rede; identidades; kms; papeis; saida ;;
  esac
done
titulo "Fim ($ETAPA)"
