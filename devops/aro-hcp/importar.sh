#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  Etapa `importar` (./devops/aro-hcp/criar-cluster.sh importar): importa o cluster no ACM do hub,
#  idempotente, com o login atual do `az` e o contexto do hub no kubeconfig da pessoa.
#    1. confere o pull secret da Red Hat (PULL_SECRET_FILE, padrão creds/pull-secret.txt) e o .env,
#       antes de qualquer chamada ao Azure ou ao hub;
#    2. confere o acesso ao hub (ACM_HUB_CONTEXT); se o ManagedCluster já está Available, sai;
#    3. credencial admin temporária do cluster: kube-system/additional-pull-secret, que o ARO HCP
#       junta ao pull secret dos nodes (sem ele o agente do ACM fica em ImagePullBackOff);
#    4. no hub: ManagedCluster (rótulos), KlusterletAddonConfig e auto-import-secret;
#    5. espera o ManagedCluster ficar Available.
#  Pull secret e kubeconfig NUNCA vão para argv, stdout ou stderr: só arquivos 600 num diretório
#  temporário apagado na saída, e pipe para o `oc apply` (com a saída descartada).
#
#  Variáveis do .env (ARO_HCP_ENV): CLUSTER_NAME, CUSTOMER_RG_NAME, HUB_CONTEXT (o do laboratório),
#  ACM_HUB_CONTEXT (hub), ACM_CLUSTERSET (non-pro), ACM_LABELS ("env=lab"; chave=valor separados
#  por espaço). Do ambiente: PULL_SECRET_FILE, IMPORTAR_ESPERA_SEGUNDOS (900),
#  IMPORTAR_ESPERA_INTERVALO (15).
# ---------------------------------------------------------------------------
set -euo pipefail   # sem set -x: kubeconfig e pull secret não podem ir para a tela
if raiz=$(git rev-parse --show-toplevel 2>/dev/null); then cd "$raiz"; fi

ok()    { printf '  ✔ %s\n' "$*"; }
morre() { printf '  ✘ %s\n' "$*" >&2; exit 1; }

ENV_FILE=${ARO_HCP_ENV:-devops/aro-hcp/aro-hcp.env}
[[ -f "$ENV_FILE" ]] || morre "$ENV_FILE não existe"
# shellcheck disable=SC1090
source "$ENV_FILE"

ACM_HUB_CONTEXT=${ACM_HUB_CONTEXT:-hub}
ACM_CLUSTERSET=${ACM_CLUSTERSET:-non-pro}
ACM_LABELS=${ACM_LABELS:-env=lab}
PULL_SECRET_FILE=${PULL_SECRET_FILE:-creds/pull-secret.txt}
ESPERA=${IMPORTAR_ESPERA_SEGUNDOS:-900}
INTERVALO=${IMPORTAR_ESPERA_INTERVALO:-15}

# ---- 1. Conferências locais ----------------------------------------------------
jq -e '.auths | length > 0' "$PULL_SECRET_FILE" >/dev/null 2>&1 \
  || morre "pull secret da Red Hat ausente ou inválido em $PULL_SECRET_FILE: baixe em https://console.redhat.com/openshift/downloads (Pull secret) e salve em creds/pull-secret.txt (chmod 600)"
[[ "${HUB_CONTEXT:-}" != "$ACM_HUB_CONTEXT" ]] \
  || morre "HUB_CONTEXT=$HUB_CONTEXT em $ENV_FILE é o contexto do hub: no .env de um laboratório, HUB_CONTEXT é o nome do próprio laboratório (README, capítulo 10)"
declare -A ROTULOS=()
for par in $ACM_LABELS; do
  [[ "$par" =~ ^([A-Za-z0-9]([-A-Za-z0-9_./]*[A-Za-z0-9])?)=([A-Za-z0-9]([-A-Za-z0-9_.]*[A-Za-z0-9])?)?$ ]] \
    || morre "rótulo inválido em ACM_LABELS: $par (use chave=valor separados por espaço)"
  ROTULOS[${par%%=*}]=${par#*=}
done
# os fixos vencem
ROTULOS[cluster.open-cluster-management.io/clusterset]=$ACM_CLUSTERSET
ROTULOS[cloud]=Azure
ROTULOS[vendor]=OpenShift
ROTULOS[apps.open-cluster-management.io/replicate-to-argocd]=true

hub() { oc --context="$ACM_HUB_CONTEXT" "$@"; }

# ---- 2. Hub ---------------------------------------------------------------------
hub whoami >/dev/null 2>&1 \
  || morre "sem acesso ao hub (contexto $ACM_HUB_CONTEXT): renove com ARO_HCP_ENV=devops/aro-hcp/aro-hcp.env ./devops/aro-hcp/criar-cluster.sh acesso"
disponivel() {
  [[ "$(hub get managedcluster "$CLUSTER_NAME" \
    -o jsonpath='{.status.conditions[?(@.type=="ManagedClusterConditionAvailable")].status}' 2>/dev/null || true)" == True ]]
}
if disponivel; then
  ok "cluster $CLUSTER_NAME já importado no ACM (Available)"
  exit 0
fi

# ---- 3. Pull secret no cluster novo ------------------------------------------------
umask 077
TMPD=$(mktemp -d "${TMPDIR:-/tmp}/aro-hcp.XXXXXXXX")
trap 'rm -rf "$TMPD"' EXIT
KCFG="$TMPD/kubeconfig"
CTX="aro-$CLUSTER_NAME"
spoke() { oc --kubeconfig="$KCFG" --context="$CTX" "$@"; }
az aro hcp cluster request-credential -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" --admin \
  --context "$CTX" --file "$KCFG" -o none
[[ -s "$KCFG" ]] || morre "request-credential não gravou o kubeconfig de $CLUSTER_NAME"

spoke create secret generic additional-pull-secret -n kube-system --type=kubernetes.io/dockerconfigjson \
  --from-file=.dockerconfigjson="$PULL_SECRET_FILE" --dry-run=client -o yaml \
  | spoke apply --server-side --force-conflicts -f - >/dev/null 2>&1 \
  || morre "não consegui aplicar kube-system/additional-pull-secret em $CLUSTER_NAME (saída do oc omitida: contém o pull secret)"
ok "pull secret da Red Hat aplicado em $CLUSTER_NAME (kube-system/additional-pull-secret)"

# ---- 4. ManagedCluster, addons e auto-import no hub ---------------------------------
{
  echo "apiVersion: cluster.open-cluster-management.io/v1"
  echo "kind: ManagedCluster"
  echo "metadata:"
  echo "  name: $CLUSTER_NAME"
  echo "  labels:"
  for k in "${!ROTULOS[@]}"; do printf '    %s: "%s"\n' "$k" "${ROTULOS[$k]}"; done
  echo "spec:"
  echo "  hubAcceptsClient: true"
} | hub apply -f - >/dev/null || morre "não consegui aplicar o ManagedCluster $CLUSTER_NAME no hub"
ok "ManagedCluster $CLUSTER_NAME aplicado"

# o ACM cria o namespace do cluster logo depois do ManagedCluster
for _ in $(seq 1 24); do hub get ns "$CLUSTER_NAME" -o name >/dev/null 2>&1 && break; sleep 5; done
hub get ns "$CLUSTER_NAME" -o name >/dev/null 2>&1 || morre "o ACM não criou o namespace $CLUSTER_NAME no hub"

hub apply -f - >/dev/null <<EOF || morre "não consegui aplicar o KlusterletAddonConfig $CLUSTER_NAME"
apiVersion: agent.open-cluster-management.io/v1
kind: KlusterletAddonConfig
metadata:
  name: $CLUSTER_NAME
  namespace: $CLUSTER_NAME
spec:
  clusterName: $CLUSTER_NAME
  clusterNamespace: $CLUSTER_NAME
  clusterLabels:
    cloud: Azure
    vendor: OpenShift
  applicationManager:
    enabled: true
  policyController:
    enabled: true
  searchCollector:
    enabled: true
  certPolicyController:
    enabled: true
EOF

# apply server-side (sem cópia em last-applied) e saída descartada: se o patch falha, o oc imprime
# o corpo (com o kubeconfig) no stderr, então a mensagem de erro é genérica.
hub create secret generic auto-import-secret -n "$CLUSTER_NAME" \
  --from-file=kubeconfig="$KCFG" --from-literal=autoImportRetry=5 --dry-run=client -o yaml \
  | hub apply --server-side --force-conflicts -f - >/dev/null 2>&1 \
  || morre "não consegui aplicar o auto-import-secret em $CLUSTER_NAME (saída do oc omitida: contém o kubeconfig)"
ok "auto-import-secret aplicado: o ACM instala o agente no cluster"

# ---- 5. Espera ------------------------------------------------------------------------
inicio=$SECONDS
until disponivel; do
  (( SECONDS - inicio < ESPERA )) \
    || morre "$CLUSTER_NAME não ficou Available em ${ESPERA}s: veja 'oc -n open-cluster-management-agent get pods' no cluster (criar-cluster.sh acesso com o .env dele)"
  sleep "$INTERVALO"
done
ok "cluster $CLUSTER_NAME importado no ACM (Available)"
