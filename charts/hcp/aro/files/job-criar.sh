#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  Job `criar`: login com o service principal, confere o tenant, prepara o Azure
#  e cria o cluster ARO HCP com o node pool. Roda dentro do pod; as credenciais
#  chegam por variáveis de ambiente (Secret azure-sp) e NUNCA são impressas.
#
#  Variáveis: AZURE_TENANT_ID, AZURE_SUBSCRIPTION_ID, AZURE_CLIENT_ID,
#             AZURE_CLIENT_SECRET, PLATAFORMA_TENANT_ID,
#             ARO_HCP_ENV, ARO_HCP_SAIDA_DIR, ARO_HCP_LIB.
# ---------------------------------------------------------------------------
set -euo pipefail   # sem set -x: o segredo não pode ir para o log
AQUI=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")

for v in AZURE_TENANT_ID AZURE_SUBSCRIPTION_ID AZURE_CLIENT_ID AZURE_CLIENT_SECRET PLATAFORMA_TENANT_ID; do
  [[ -n "${!v:-}" ]] || { echo "  ✘ variável $v vazia" >&2; exit 1; }
done

# --opção=valor: um segredo que começa com "-" não pode ser lido como opção
az login --service-principal --username="$AZURE_CLIENT_ID" --password="$AZURE_CLIENT_SECRET" \
  --tenant="$AZURE_TENANT_ID" -o none
az account set --subscription "$AZURE_SUBSCRIPTION_ID" -o none

if [[ "$AZURE_TENANT_ID" != "$PLATAFORMA_TENANT_ID" ]]; then
  echo "  ✘ credencial de outro tenant ($AZURE_TENANT_ID); a plataforma usa $PLATAFORMA_TENANT_ID" >&2
  exit 2
fi

bash "$AQUI/prereqs-azure.sh"
bash "$AQUI/criar-cluster.sh" cluster nodepool
