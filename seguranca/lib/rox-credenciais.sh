# shellcheck shell=bash
# ---------------------------------------------------------------------------
#  Credenciais do ACS Central sem expor segredo — para usar com 'source'.
#
#    source "$(dirname "$0")/../lib/rox-credenciais.sh"
#    rox_credenciais Analyst            # pergunta o que faltar (papel sugerido no prompt)
#    rox_curl -sk "https://$ROX_ENDPOINT/v1/alerts"
#
#  - Endpoint: ROX_ENDPOINT ou pergunta com 'read -p'.
#  - Credencial: ROX_API_TOKEN / ROX_ADMIN_PASSWORD ou pergunta com 'read -s'
#    (sem eco; Enter em branco no token pede a senha do admin). Nada vai para o
#    histórico do shell. Prompts saem no stderr: '--csv > arquivo' fica limpo.
#  - rox_curl entrega a credencial ao curl por arquivo de config (-K <(...)),
#    não pela linha de comando: o segredo não aparece em 'ps'.
#  - Sem terminal (CI) e sem as variáveis: erro, sem ficar esperando entrada.
#  - As variáveis são exportadas só para os processos filhos (roxctl as lê).
# ---------------------------------------------------------------------------

rox_credenciais() {
  local papel="${1:-Analyst}"
  if [[ -z "${ROX_ENDPOINT:-}" ]]; then
    [[ -t 0 ]] || { echo "ERRO: sem terminal para perguntar o endpoint: defina ROX_ENDPOINT" >&2; return 2; }
    read -r -p "Endpoint do ACS Central (ex.: central-rhacs-operator.apps.<hub>:443): " ROX_ENDPOINT
  fi
  ROX_ENDPOINT="${ROX_ENDPOINT#https://}"; ROX_ENDPOINT="${ROX_ENDPOINT%/}"
  [[ -n "$ROX_ENDPOINT" ]] || { echo "ERRO: endpoint do Central não informado" >&2; return 2; }

  if [[ -z "${ROX_API_TOKEN:-}" && -z "${ROX_ADMIN_PASSWORD:-}" ]]; then
    [[ -t 0 ]] || { echo "ERRO: sem terminal para perguntar a credencial: defina ROX_API_TOKEN" >&2; return 2; }
    read -r -s -p "API Token do ACS, papel $papel (Enter para usar a senha do admin): " ROX_API_TOKEN; echo >&2
    if [[ -z "$ROX_API_TOKEN" ]]; then
      read -r -s -p "Senha do usuário admin do ACS: " ROX_ADMIN_PASSWORD; echo >&2
    fi
  fi
  if [[ "${ROX_API_TOKEN:-}" == sha256~* ]]; then
    echo "ERRO: o token é do OpenShift (sha256~...). Use um API Token do ACS com papel $papel." >&2; return 2
  fi
  [[ -n "${ROX_API_TOKEN:-}${ROX_ADMIN_PASSWORD:-}" ]] || { echo "ERRO: nenhuma credencial informada" >&2; return 2; }

  export ROX_ENDPOINT
  if [[ -n "${ROX_API_TOKEN:-}" ]]; then export ROX_API_TOKEN; unset ROX_ADMIN_PASSWORD
  else export ROX_ADMIN_PASSWORD; unset ROX_API_TOKEN; fi
}

# Linha de config do curl com a credencial (aspas e barras escapadas).
_rox_auth_cfg() {
  local v chave
  if [[ -n "${ROX_API_TOKEN:-}" ]]; then chave=header; v="Authorization: Bearer $ROX_API_TOKEN"
  else chave=user; v="admin:$ROX_ADMIN_PASSWORD"; fi
  v="${v//\\/\\\\}"; v="${v//\"/\\\"}"
  printf '%s = "%s"\n' "$chave" "$v"
}

rox_curl() { curl -K <(_rox_auth_cfg) "$@"; }
