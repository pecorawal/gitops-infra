#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  Cluster raiz em um comando: ARO HCP -> hub com GitOps e a plataforma.
#  Só precisa de podman. As ferramentas (az, extensão aro, oc, jq) vêm numa imagem
#  construída aqui mesmo na primeira vez (devops/aro-hcp/container/Containerfile).
#
#    ./raiz.sh                 tudo, do .env ao hub pronto (pode rodar de novo: o que existe é pulado)
#    ./raiz.sh <etapa>...      só algumas etapas (lista: ./raiz.sh ajuda)
#    ./raiz.sh --dry-run       só lê e mostra o que faria
#
#  Antes da primeira vez: o pull secret da Red Hat em creds/pull-secret.txt
#  (https://console.redhat.com/openshift/downloads). Guia: devops/aro-hcp/README.md, Início rápido.
#
#  O que o container vê: este repositório (/repo), o seu ~/.kube (o contexto do hub fica
#  disponível na sua estação) e o volume podman "raiz-azure" (o login do az, entre execuções).
#  Esquecer o login do az: podman volume rm raiz-azure
# ---------------------------------------------------------------------------
set -euo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"

IMAGEM=localhost/raiz-ferramentas
CONTAINERFILE=devops/aro-hcp/container/Containerfile

command -v podman >/dev/null \
  || { echo "  ✘ podman não encontrado: instale (Fedora/RHEL: sudo dnf install podman; macOS: brew install podman)" >&2; exit 1; }

# a tag é o hash do Containerfile: mudou o arquivo, a imagem é refeita sozinha
VERSAO=$(sha256sum "$CONTAINERFILE" | cut -c1-12)
if ! podman image exists "$IMAGEM:$VERSAO"; then
  echo "== construindo a imagem de ferramentas ($IMAGEM:$VERSAO, alguns minutos só na primeira vez)"
  podman build -q -t "$IMAGEM:$VERSAO" --label "raiz.versao=$VERSAO" \
    -f "$CONTAINERFILE" "$(dirname "$CONTAINERFILE")" >/dev/null
fi

mkdir -p "$HOME/.kube" creds
chmod 700 creds
TTY=(); [[ -t 0 && -t 1 ]] && TTY=(-t)

# label=disable: o SELinux não reetiqueta o repositório nem o ~/.kube do usuário
exec podman run --rm -i "${TTY[@]}" --userns=keep-id --security-opt label=disable \
  -v "$PWD:/repo" \
  -v "$HOME/.kube:/home/raiz/.kube" \
  -v raiz-azure:/azure \
  -e ARO_HCP_ENV -e AZ_SUBSCRIPTION_ID -e ESPERA_SEGUNDOS -e ESPERA_INTERVALO -e TERM \
  "$IMAGEM:$VERSAO" "$@"
