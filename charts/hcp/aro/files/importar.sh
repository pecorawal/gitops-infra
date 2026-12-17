#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  Job `importar`: import do cluster no ACM do hub, idempotente.
#    1. se o ManagedCluster já está Available, imprime "já importado" e sai (sem tocar no Azure);
#    2. senão: login (login-az.sh), credencial admin temporária (request-credential) e o
#       auto-import-secret no namespace do cluster, que o ACM consome para instalar o klusterlet;
#    3. apaga o kubeconfig temporário (trap).
#
#  Os `oc` do hub usam o ServiceAccount do pod, com KUBECONFIG fora do ambiente (`env -u`): o
#  kubeconfig do cluster novo só é lido pelo `--from-file`, nunca é a configuração do `oc`.
#  O YAML do Secret (que contém o kubeconfig) passa só pelo pipe, nunca por stdout/stderr/log:
#  a saída do `oc apply` é descartada, pois em erro ela repete o corpo do Secret.
#
#  Variáveis: ARO_HCP_ENV e as de login-az.sh (só usadas quando falta importar).
# ---------------------------------------------------------------------------
set -euo pipefail   # sem set -x: o kubeconfig não pode ir para o log
AQUI=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")

ok()    { printf '  ✔ %s\n' "$*"; }
morre() { printf '  ✘ %s\n' "$*" >&2; exit 1; }

[[ -n "${ARO_HCP_ENV:-}" ]] || morre "variável ARO_HCP_ENV vazia"
# shellcheck disable=SC1090
source "$ARO_HCP_ENV"        # CLUSTER_NAME, CUSTOMER_RG_NAME

hub() { env -u KUBECONFIG oc "$@"; }

DISPONIVEL=$(hub get managedcluster "$CLUSTER_NAME" \
  -o jsonpath='{.status.conditions[?(@.type=="ManagedClusterConditionAvailable")].status}') \
  || morre "não consegui ler o ManagedCluster $CLUSTER_NAME no hub"
if [[ "$DISPONIVEL" == True ]]; then
  ok "cluster $CLUSTER_NAME já importado no ACM (ManagedClusterConditionAvailable=True)"
  exit 0
fi

source "$AQUI/login-az.sh"   # login do SP e conferência do tenant (exit 2 se outro tenant)

umask 077
# SEGREDOS_DIR: emptyDir em memória do Job; nada de kubeconfig/segredo no disco do nó se o pod morrer
TMPD=$(mktemp -d "${SEGREDOS_DIR:-${TMPDIR:-/tmp}}/aro-hcp.XXXXXXXX")
trap 'rm -rf "$TMPD"' EXIT
KCFG="$TMPD/kubeconfig"

az aro hcp cluster request-credential -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" --admin \
  --context "aro-$CLUSTER_NAME" --file "$KCFG" -o none
[[ -s "$KCFG" ]] || morre "request-credential não gravou o kubeconfig de $CLUSTER_NAME"

# apply server-side (sem cópia em last-applied) e saída descartada: se o patch falha, o oc imprime
# o corpo (com o kubeconfig) no stderr, então a mensagem de erro é genérica.
hub create secret generic auto-import-secret -n "$CLUSTER_NAME" \
  --from-file=kubeconfig="$KCFG" --from-literal=autoImportRetry=5 \
  --dry-run=client -o yaml | hub apply --server-side --force-conflicts -f - >/dev/null 2>&1 \
  || morre "não consegui aplicar o auto-import-secret em $CLUSTER_NAME (saída do oc omitida: contém o kubeconfig)"
ok "auto-import-secret aplicado em $CLUSTER_NAME: o ACM importa o cluster em instantes"
