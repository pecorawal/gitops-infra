#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  Login dos Jobs (carregado com `source` por job-criar.sh e entra-id.sh):
#  service principal do Secret azure-sp, subscription e conferência do tenant.
#  As credenciais NUNCA são impressas. Tenant diferente do da plataforma: exit 2.
#
#  Variáveis: AZURE_TENANT_ID, AZURE_SUBSCRIPTION_ID, AZURE_CLIENT_ID,
#             AZURE_CLIENT_SECRET, PLATAFORMA_TENANT_ID.
# ---------------------------------------------------------------------------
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
