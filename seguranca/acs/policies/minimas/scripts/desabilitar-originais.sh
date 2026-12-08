#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  Desabilita, no ACS Central, as políticas DEFAULT que foram clonadas para o
#  Baseline-Minimo (regra 1: "clone, não edite; desabilite a original").
#
#  Por que é preciso: sem isso, cada violação aparece duas vezes (original e
#  clone) e algumas defaults já vêm com enforcement ligado (ex.: "Fixable
#  Severity at least Important" bloqueia o build), o que confunde o rollout e
#  a medição.
#
#  As defaults não são apagadas: só ficam "disabled". Reverter com --reabilitar.
#  A lista sai dos próprios CRs gerados (cabeçalho "clone de ..." em politicas/base/).
#
#    export ROX_ENDPOINT=central-stackrox.apps.<cluster>:443
#    export ROX_API_TOKEN=<token com papel Admin: altera políticas>
#    ./seguranca/acs/policies/minimas/scripts/desabilitar-originais.sh --dry-run
#    ./seguranca/acs/policies/minimas/scripts/desabilitar-originais.sh
#    ./seguranca/acs/policies/minimas/scripts/desabilitar-originais.sh --reabilitar
#
#  Opções: --dry-run · --reabilitar · -k (não valida TLS, laboratório)
# ---------------------------------------------------------------------------
set -euo pipefail
cd "$(dirname "$0")/.."
DRY=0; DISABLED=true; INSECURE=()
for a in "$@"; do
  case $a in
    --dry-run) DRY=1 ;;
    --reabilitar) DISABLED=false ;;
    -k) INSECURE=(-k) ;;
    *) sed -n '2,24p' "$0"; exit 2 ;;
  esac
done
for b in curl jq; do command -v "$b" >/dev/null || { echo "falta '$b'" >&2; exit 1; }; done
: "${ROX_ENDPOINT:?defina ROX_ENDPOINT}"
[[ -n "${ROX_API_TOKEN:-}" || -n "${ROX_ADMIN_PASSWORD:-}" ]] || { echo "defina ROX_API_TOKEN (papel Admin) ou, em laboratório, ROX_ADMIN_PASSWORD" >&2; exit 1; }
BASE=${ROX_ENDPOINT%/}; [[ "$BASE" =~ ^https?:// ]] || BASE="https://$BASE"
if [[ -n "${ROX_API_TOKEN:-}" ]]; then AUTH=(-H "Authorization: Bearer $ROX_API_TOKEN"); else AUTH=(-u "admin:$ROX_ADMIN_PASSWORD"); fi
api() { curl -sS --fail "${INSECURE[@]}" "${AUTH[@]}" -H 'Content-Type: application/json' "$@"; }

mapfile -t NOMES < <(grep -h -oE 'clone de "[^"]+"' politicas/base/bm-*.yaml | sed -E 's/clone de "(.*)"/\1/' | sort -u)
LISTA=$(api "$BASE/v1/policies")
acao=$([[ $DISABLED == true ]] && echo desabilitar || echo reabilitar)
echo "${#NOMES[@]} políticas default clonadas: $acao$( ((DRY)) && echo ' (dry-run)')"
mudou=0
for nome in "${NOMES[@]}"; do
  linha=$(jq -r --arg n "$nome" '.policies[] | select(.name == $n and (.isDefault // false)) | "\(.id)\t\(.disabled // false)"' <<<"$LISTA" | head -1)
  if [[ -z "$linha" ]]; then echo "  ! não encontrada: $nome"; continue; fi
  id=${linha%%$'\t'*}; atual=${linha##*$'\t'}
  if [[ "$atual" == "$DISABLED" ]]; then echo "  = $nome"; continue; fi
  if (( DRY )); then echo "  ~ $nome"; continue; fi
  api -X PATCH "$BASE/v1/policies/$id" -d "{\"disabled\": $DISABLED}" >/dev/null
  echo "  ✔ $nome"; mudou=$((mudou + 1))
done
echo "alteradas: $mudou   (= já estava · ~ mudaria · ! não existe nesta versão)"
