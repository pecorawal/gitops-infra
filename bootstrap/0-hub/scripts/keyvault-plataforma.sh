#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  Key Vault da plataforma: onde ficam os segredos dos clusters ARO HCP
#
#  O chart charts/hcp/aro lê, pelo ESO (ClusterSecretStore azure-kv-plataforma):
#    sp-<apelido>     JSON {tenantId, subscriptionId, clientId, clientSecret} do SP
#    entra-<cluster>  client secret da app do Entra ID (gravado pelo Job do cluster)
#
#  Este script, idempotente:
#    1. cria ou reaproveita o resource group e o cofre (modo RBAC, sem access policies);
#    2. dá "Key Vault Secrets User" ao SP do ESO (--eso-sp: só lê);
#    3. dá "Key Vault Secrets Officer" a cada SP de cluster (--sp: grava entra-<cluster>).
#  Não manipula nenhum segredo nem imprime valores: só ids de aplicações.
#  Gravar o JSON sp-<apelido> fica com quem administra o cofre:
#    az keyvault secret set --vault-name <cofre> -n sp-<apelido> --file <json> (apague o arquivo depois)
#
#    ./bootstrap/0-hub/scripts/keyvault-plataforma.sh -n kv-plataforma -g rg-plataforma \
#        -l canadacentral --eso-sp <appId-do-eso> --sp <appId-do-sp> [--sp <outro>] [--purge-protection] [--dry-run]
#
#  --purge-protection  liga a proteção contra purge do cofre. Opcional e IRREVERSÍVEL: depois dela,
#                      um cofre apagado segura o nome por 90 dias e os segredos apagados não
#                      podem ser purgados (atrapalha recriar clusters de teste em série).
#                      O soft-delete do Azure fica ligado de qualquer forma.
#
#  O nome do cofre e global no Azure: 3-24 caracteres, letras, números e hifens.
# ---------------------------------------------------------------------------
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
DRY=0; PURGE=0; COFRE=""; RG=""; LOCAL=""; ESO_SP=""; SPS=()
usa() { sed -n '2,/^# ----*$/p' "$0" | sed -n '2,$p' | sed 's/^# \{0,2\}//' | head -n -1; }
while (( $# )); do
  case "$1" in
    -n) COFRE=${2:-}; shift 2 ;;
    -g) RG=${2:-}; shift 2 ;;
    -l) LOCAL=${2:-}; shift 2 ;;
    --eso-sp) ESO_SP=${2:-}; shift 2 ;;
    --sp) SPS+=("${2:-}"); shift 2 ;;
    --purge-protection) PURGE=1; shift ;;
    --dry-run) DRY=1; shift ;;
    -h|--help) usa; exit 0 ;;
    *) printf '  argumento desconhecido: %s\n' "$1" >&2; usa >&2; exit 1 ;;
  esac
done
# shellcheck source=../../../devops/aro-hcp/lib-az.sh
source devops/aro-hcp/lib-az.sh

[[ -n "$COFRE" && -n "$RG" && -n "$LOCAL" ]] || morre "faltam -n <cofre>, -g <resource group> e -l <região>"
[[ -n "$ESO_SP" ]] || morre "falta --eso-sp <appId do SP que o ESO usa para ler o cofre>"
[[ "$COFRE" =~ ^[a-zA-Z][a-zA-Z0-9-]{1,22}[a-zA-Z0-9]$ ]] || morre "nome de cofre inválido: $COFRE"

(( DRY )) && titulo "DRY-RUN: nada será criado"
garantir_az
existe az account show || morre "sem login no Azure: rode 'az login'"

titulo "Resource group $RG ($LOCAL)"
if existe az group show -n "$RG"; then ok "já existe"
else run az group create -n "$RG" -l "$LOCAL" -o none; ok "criado"; fi

titulo "Key Vault $COFRE (RBAC)"
if existe az keyvault show -g "$RG" -n "$COFRE"; then ok "já existe"
else
  PP=(); (( PURGE )) && PP=(--enable-purge-protection true)
  run az keyvault create -g "$RG" -n "$COFRE" -l "$LOCAL" --enable-rbac-authorization true \
    "${PP[@]+"${PP[@]}"}" -o none
  ok "criado (--enable-rbac-authorization true$( (( PURGE )) && echo ', purge protection ligada'))"
fi
ESCOPO=$(az keyvault show -g "$RG" -n "$COFRE" --query id -o tsv 2>/dev/null || true)
[[ -n "$ESCOPO" ]] || ESCOPO="<id do cofre $COFRE>"   # só no dry-run, com o cofre ainda por criar

# atribuir <appId> <papel>: resolve o object id do SP e atribui o papel no cofre, sem repetir
atribuir() {
  local app=$1 papel=$2 oid
  oid=$(az ad sp show --id "$app" --query id -o tsv 2>/dev/null || true)
  [[ -n "$oid" ]] || morre "SP $app não encontrado no tenant (az ad sp show)"
  if [[ "$ESCOPO" != "<"* ]] && [[ "$(az role assignment list --assignee "$oid" --role "$papel" \
        --scope "$ESCOPO" --query 'length(@)' -o tsv 2>/dev/null || echo 0)" != 0 ]]; then
    ok "$papel já atribuído a $app"; return
  fi
  run az role assignment create --assignee-object-id "$oid" --assignee-principal-type ServicePrincipal \
    --role "$papel" --scope "$ESCOPO" -o none
  ok "$papel -> $app"
}

titulo "Papéis no cofre"
atribuir "$ESO_SP" "Key Vault Secrets User"
for sp in "${SPS[@]+"${SPS[@]}"}"; do atribuir "$sp" "Key Vault Secrets Officer"; done

titulo "Próximos passos"
echo "  1. grave sp-<apelido> no cofre (JSON com tenantId, subscriptionId, clientId, clientSecret)"
echo "  2. no values do ESO: clusterSecretStore.azureKv.vaultUrl=https://$COFRE.vault.azure.net, tenantId e enabled=true"
echo "  3. crie o Secret azure-kv-eso (clientId/clientSecret do SP do ESO), ver plataforma/operadores/eso/values.yaml"
