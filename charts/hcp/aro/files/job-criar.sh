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

source "$AQUI/login-az.sh"   # login do SP e conferência do tenant

bash "$AQUI/prereqs-azure.sh"
bash "$AQUI/criar-cluster.sh" cluster nodepool
