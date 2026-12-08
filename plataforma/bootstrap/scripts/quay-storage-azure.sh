#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  Storage do Quay no hub: storage account do Azure + Secret quay-config-bundle
#
#  O QuayRegistry (plataforma/operadores/quay) usa objectstorage não gerenciado: as imagens
#  vão para um container do Azure Blob. Este script:
#    1. cria a storage account e o container (idempotente);
#    2. monta o config.yaml do Quay com a chave da conta;
#    3. grava o Secret quay-config-bundle em quay-enterprise, direto no cluster.
#  A chave NÃO passa pelo Git nem por arquivo em disco.
#
#    ./plataforma/bootstrap/scripts/quay-storage-azure.sh --dry-run
#    ./plataforma/bootstrap/scripts/quay-storage-azure.sh
#
#  Parâmetros: devops/aro-hcp/aro-hcp.env (região, RG, contexto do hub) e, opcionais:
#    QUAY_STORAGE_ACCOUNT  nome global, 3-24 letras minúsculas e números
#    QUAY_CONTAINER        padrão: quay
#    QUAY_SUPERUSER        padrão: quayadmin (criado depois, ver plataforma/README.md)
# ---------------------------------------------------------------------------
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
ENV_FILE=${ARO_HCP_ENV:-devops/aro-hcp/aro-hcp.env}
if [[ ! -f "$ENV_FILE" ]]; then
  printf '  \033[31m✘\033[0m %s não existe: cp devops/aro-hcp/aro-hcp.env.example devops/aro-hcp/aro-hcp.env e preencha\n' "$ENV_FILE" >&2; exit 1
fi
if grep -qE '^[A-Z0-9_]+="?PLACEHOLDER' "$ENV_FILE"; then
  printf '  \033[31m✘\033[0m %s ainda tem PLACEHOLDER em: %s\n' "$ENV_FILE" \
    "$(grep -oE '^[A-Z0-9_]+="?PLACEHOLDER' "$ENV_FILE" | cut -d= -f1 | tr '\n' ' ')" >&2; exit 1
fi
# shellcheck source=../../../devops/aro-hcp/aro-hcp.env.example
source "$ENV_FILE"
DRY=0; [[ " $* " == *" --dry-run "* ]] && DRY=1
# shellcheck source=../../../devops/aro-hcp/lib-az.sh
source devops/aro-hcp/lib-az.sh

CONTA=${QUAY_STORAGE_ACCOUNT:-stquay$(echo "$CLUSTER_NAME" | tr -cd 'a-z0-9' | cut -c1-18)}
CONTAINER=${QUAY_CONTAINER:-quay}
SUPERUSER=${QUAY_SUPERUSER:-quayadmin}
NS=quay-enterprise
SECRET=quay-config-bundle
OC=(oc --context "$HUB_CONTEXT")

(( DRY )) && titulo "DRY-RUN: nada será criado"
garantir_az
existe az account show || morre "sem login no Azure: rode 'az login'"
existe "${OC[@]}" whoami || morre "sem acesso ao contexto '$HUB_CONTEXT': ./devops/aro-hcp/criar-cluster.sh acesso"
[[ "$CONTA" =~ ^[a-z0-9]{3,24}$ ]] || morre "nome de storage account inválido: $CONTA"

titulo "Storage account $CONTA ($CUSTOMER_RG_NAME, $LOCATION)"
if existe az storage account show -g "$CUSTOMER_RG_NAME" -n "$CONTA"; then ok "já existe"
else
  [[ "$(az storage account check-name -n "$CONTA" --query nameAvailable -o tsv)" == true ]] \
    || morre "o nome $CONTA já é usado por outra conta no Azure: defina QUAY_STORAGE_ACCOUNT"
  run az storage account create -g "$CUSTOMER_RG_NAME" -n "$CONTA" -l "$LOCATION" \
    --sku Standard_LRS --kind StorageV2 --min-tls-version TLS1_2 \
    --allow-blob-public-access false -o none
  ok "criada (Standard_LRS, sem acesso público a blobs)"
fi

if (( DRY )); then
  echo "  [dry-run] container '$CONTAINER' e Secret $NS/$SECRET (config.yaml com a chave da conta)"
  titulo "Fim (dry-run)"; exit 0
fi

CHAVE=$(az storage account keys list -g "$CUSTOMER_RG_NAME" -n "$CONTA" --query '[0].value' -o tsv)
if [[ "$(az storage container exists -n "$CONTAINER" --account-name "$CONTA" --account-key "$CHAVE" --query exists -o tsv)" == true ]]; then
  ok "container $CONTAINER já existe"
else
  az storage container create -n "$CONTAINER" --account-name "$CONTA" --account-key "$CHAVE" -o none
  ok "container $CONTAINER criado"
fi

titulo "Secret $NS/$SECRET"
"${OC[@]}" get ns "$NS" >/dev/null 2>&1 || "${OC[@]}" create ns "$NS" >/dev/null
# config.yaml mínimo: o operador completa o resto (banco, redis, rota, TLS).
cat <<YAML | "${OC[@]}" create secret generic "$SECRET" -n "$NS" \
  --from-file=config.yaml=/dev/stdin --dry-run=client -o yaml | "${OC[@]}" apply -f - >/dev/null
DISTRIBUTED_STORAGE_CONFIG:
  azureStorage:
    - AzureStorage
    - azure_account_name: $CONTA
      azure_container: $CONTAINER
      storage_path: /datastorage/registry
      azure_account_key: $CHAVE
DISTRIBUTED_STORAGE_DEFAULT_LOCATIONS: []
DISTRIBUTED_STORAGE_PREFERENCE:
  - azureStorage
FEATURE_USER_INITIALIZE: true
SUPER_USERS:
  - $SUPERUSER
YAML
ok "gravado (superusuário: $SUPERUSER)"
titulo "Fim: ligue operadores.quay.enabled em plataforma/catalogo/values.yaml e commite"
