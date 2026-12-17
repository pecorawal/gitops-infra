#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  Funções comuns de devops/aro-hcp/*.sh: saída colorida, dry-run e o Azure CLI
#  (garantir_az instala ou atualiza para >= AZ_MIN_VERSION; ver prereqs-azure.sh).
#  Para ser carregado com `source`; espera DRY definido (0 ou 1).
# ---------------------------------------------------------------------------
# shellcheck disable=SC2034  # AZ_VER é lido por quem carrega este arquivo
AZ_MIN_VERSION="2.93.0"
AZ_VENV=${AZ_VENV:-${XDG_DATA_HOME:-$HOME/.local/share}/azure-cli-venv}
AZ_BIN=""
# Todas as chamadas `az` do script passam por aqui: usa o binário escolhido em garantir_az
az() { command "${AZ_BIN:-az}" "$@"; }

titulo() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
ok()     { printf '  \033[32m✔\033[0m %s\n' "$*"; }
aviso()  { printf '  \033[33m!\033[0m %s\n' "$*"; }
erro()   { printf '  \033[31m✘\033[0m %s\n' "$*" >&2; }
morre()  { erro "$*"; SAIDA_PREVISTA=1; exit 1; }

# Qualquer saída com erro que não passou por morre() (ex.: set -e num comando
# que falhou) ganha uma mensagem, em vez de o script terminar calado.
# shellcheck disable=SC2034  # lido pelo trap EXIT abaixo
SAIDA_PREVISTA=0
# shellcheck disable=SC2154  # rc é atribuído dentro do próprio trap
trap 'rc=$?; if (( rc != 0 && ! SAIDA_PREVISTA )); then
        erro "parou inesperadamente (código $rc) em: $BASH_COMMAND"
        erro "isto é um bug do script: rode de novo com  bash -x $0 ...  e guarde a saída"
      fi' EXIT
run()    { if (( DRY )); then echo "  [dry-run] $*"; else "$@"; fi; }
existe() { "$@" >/dev/null 2>&1; }

versao_ok() { [[ "$(printf '%s\n%s\n' "$AZ_MIN_VERSION" "$1" | sort -V | head -1)" == "$AZ_MIN_VERSION" ]]; }
versao_de() { "$1" version --query '"azure-cli"' -o tsv 2>/dev/null || echo 0; }

# Primeiro az suficiente: venv do script, depois o do PATH (type -P: `command -v az` devolveria a função az)
achar_az() {
  local c v
  for c in "$AZ_VENV/bin/az" "$(type -P az 2>/dev/null || true)"; do
    [[ -n "$c" && -x "$c" ]] || continue
    v=$(versao_de "$c")
    if versao_ok "$v"; then AZ_BIN=$c; AZ_VER=$v; return 0; fi
  done
  return 1
}

# Como instalar/atualizar neste sistema: brew | deb | rpm-ms | venv
metodo_az() {
  if [[ "$(uname -s)" == Darwin ]]; then echo brew
  elif command -v apt-get >/dev/null; then echo deb
  elif command -v rpm >/dev/null && rpm -q azure-cli >/dev/null 2>&1 \
       && [[ "$(rpm -q --qf '%{VENDOR}' azure-cli)" == Microsoft* ]]; then echo rpm-ms
  else echo venv; fi
}

instalar_az_venv() {
  command -v python3 >/dev/null || morre "python3 não encontrado (necessário para instalar o az no venv)"
  python3 -c 'import sys; sys.exit(sys.version_info < (3, 10))' \
    || morre "python3 $(python3 -V 2>&1) é antigo: o azure-cli precisa de 3.10 ou mais"
  echo "  instalando azure-cli>=$AZ_MIN_VERSION em $AZ_VENV (alguns minutos)"
  [[ -x "$AZ_VENV/bin/pip" ]] || python3 -m venv "$AZ_VENV" \
    || morre "falha no 'python3 -m venv' (instale o pacote python3-venv / python3-virtualenv)"
  "$AZ_VENV/bin/pip" install -q --disable-pip-version-check --upgrade pip
  "$AZ_VENV/bin/pip" install -q --disable-pip-version-check --upgrade "azure-cli>=$AZ_MIN_VERSION"
}

garantir_az() {
  titulo "Azure CLI (mínimo $AZ_MIN_VERSION)"
  if achar_az; then ok "azure-cli $AZ_VER em $AZ_BIN"; return; fi

  local atual metodo
  atual=$(type -P az >/dev/null && versao_de "$(type -P az)" || true)
  metodo=$(metodo_az)
  if [[ -n "$atual" ]]; then aviso "azure-cli $atual abaixo do mínimo: atualizando via $metodo"
  else aviso "azure-cli não encontrado: instalando via $metodo"; fi
  [[ "${AZ_AUTO_UPDATE:-true}" == "true" ]] || morre "AZ_AUTO_UPDATE=false: instale/atualize o az e rode de novo"

  if (( DRY )); then
    echo "  [dry-run] instalação via $metodo (venv em $AZ_VENV como reserva)"
    [[ -n "$atual" ]] || morre "dry-run sem az instalado: nada mais a simular"
    aviso "dry-run segue com o az $atual"; return
  fi

  case $metodo in
    brew)   if brew list azure-cli >/dev/null 2>&1; then brew update && brew upgrade azure-cli
            else brew update && brew install azure-cli; fi ;;
    deb)    curl -sL https://aka.ms/InstallAzureCLIDeb | sudo bash ;;
    rpm-ms) sudo "$(command -v dnf || command -v yum)" upgrade -y azure-cli ;;
    venv)   instalar_az_venv ;;
  esac || aviso "instalação via $metodo falhou"

  # Pacote do sistema ainda abaixo do mínimo (ex.: repositório atrasado): venv do usuário
  if ! achar_az && [[ "$metodo" != venv ]]; then
    aviso "via $metodo não chegou a $AZ_MIN_VERSION: usando venv do usuário"
    instalar_az_venv
  fi
  achar_az || morre "não consegui um azure-cli >= $AZ_MIN_VERSION"
  ok "azure-cli $AZ_VER em $AZ_BIN"
  if [[ "$AZ_BIN" == "$AZ_VENV/bin/az" && "$(type -P az 2>/dev/null)" != "$AZ_BIN" ]]; then
    aviso "no seu shell, para usar esta versão: export PATH=\"$AZ_VENV/bin:\$PATH\""
  fi
}

# Quota de vCPUs para um node pool: família do SKU e total regional.
# $1 região, $2 tamanho de VM, $3 réplicas. Retorna 1 se faltar quota ou o SKU não servir.
checar_quota() {
  local loc=$1 size=$2 rep=$3 skus fam vcpus restr usage precisa livre_fam livre_tot r=0
  if ! skus=$(az vm list-skus -l "$loc" --size "$size" --resource-type virtualMachines -o json 2>&1); then
    erro "não consegui ler o SKU $size em $loc: ${skus%%$'\n'*}"; return 1
  fi
  fam=$(jq -r --arg s "$size" '[.[] | select(.name==$s)][0].family // empty' <<<"$skus")
  [[ -n "$fam" ]] || { erro "VM $size não existe em $loc"; return 1; }
  vcpus=$(jq -r --arg s "$size" '[.[] | select(.name==$s)][0].capabilities[] | select(.name=="vCPUs") | .value' <<<"$skus")
  restr=$(jq -r --arg s "$size" '[.[] | select(.name==$s)][0].restrictions | map(.reasonCode) | join(",")' <<<"$skus")
  [[ -z "$restr" ]] || { erro "VM $size restrita para esta subscription em $loc ($restr)"; r=1; }
  precisa=$(( rep * vcpus ))

  if ! usage=$(az vm list-usage -l "$loc" -o json 2>&1); then
    erro "não consegui ler a quota em $loc: ${usage%%$'\n'*}"; return 1
  fi
  livre() { jq -r --arg n "${1,,}" '[.[] | select((.name.value|ascii_downcase)==$n)
            | (.limit|tonumber) - (.currentValue|tonumber)][0] // empty' <<<"$usage"; }
  livre_fam=$(livre "$fam"); livre_tot=$(livre cores)

  local nome valor
  for nome in "$fam" "cores (total regional)"; do
    [[ "$nome" == "$fam" ]] && valor=$livre_fam || valor=$livre_tot
    if [[ -z "$valor" ]]; then aviso "quota $nome sem dado em $loc"
    elif (( valor >= precisa )); then ok "quota $nome: $valor vCPUs livres (precisa $precisa = $rep x $size)"
    else erro "quota $nome: $valor vCPUs livres, precisa $precisa ($rep x $size, $vcpus vCPUs cada): peça aumento no portal (Quotas > Compute, $loc)"; r=1; fi
  done
  return $r
}

# jq: de uma definição de policy (com $ap = parâmetros da atribuição), as condições
# sobre "location" de regras deny → "op<TAB>regiões separadas por vírgula<TAB>tipos"
read -r -d '' JQ_POLICY_LOCALIZACAO <<'JQ' || true
. as $d
| def res(v): if (v|type)=="string" and (v|test("^\\[parameters\\(")) then
                (v|capture("parameters\\('(?<p>[^']+)'\\)").p) as $p
                | (($ap // {})[$p].value // $d.properties.parameters[$p].defaultValue)
              else v end;
($d.properties.policyRule) as $rule
| select((res($rule.then.effect) // "" | ascii_downcase) == "deny")
| ([$rule.if | .. | objects | select(.field=="type") | (.equals // .in // empty)] | flatten | join(",")) as $tipos
| $rule.if | .. | objects | select(.field=="location")
| to_entries[] | select(.key|IN("notIn","in","equals","notEquals"))
| "\(.key)\t\(res(.value) | if type=="array" then map(ascii_downcase)|join(",") else ascii_downcase end)\t\($tipos)"
JQ

# Policies herdadas (subscription e management groups) que negam recursos pela região.
# $1 região, $2 subscription. Lê cada definição com effect deny e procura condições
# sobre "location" (notIn/in/equals/notEquals), resolvendo [parameters('x')] pela
# atribuição ou pelo default. Melhor esforço: ignora policy sets (initiatives) e as
# definições que a conta não consegue ler. Retorna 1 se alguma nega a região.
# A extensão 'aro' do az (az aro hcp cluster create, 1.0.13+) sempre envia
# etcd.dataEncryption = CustomerManaged/KMS: com KMS_ENABLED=false a API recusa a
# criação ("a user-assigned identity for the kms control plane operator is required").
# az >= 2.94.1 exige --key-management-mode no `aro hcp cluster create`; o 2.94.0 não conhece a
# opção. Imprime a opção só quando a CLI a lista no help. O help vai para uma variável, e não
# para um `| grep -q`: com pipefail, o grep sai cedo, o az leva SIGPIPE e a pipeline "falha".
flags_key_management_mode() {
  local h; h=$(az aro hcp cluster create --help 2>/dev/null || true)
  [[ "$h" == *--key-management-mode* ]] && echo "--key-management-mode CustomerManaged"
  return 0
}

exigir_kms_pela_cli() {
  [[ "${KMS_ENABLED:-}" == "true" ]] && return 0
  erro "KMS_ENABLED=$KMS_ENABLED, mas o 'az aro hcp cluster create' atual exige KMS (chave do cliente)."
  erro "A extensão 'aro' $(az extension show -n aro --query version -o tsv 2>/dev/null) força keyManagementMode=CustomerManaged."
  morre "ponha KMS_ENABLED=\"true\" (e KEYVAULT_NAME/KMS_KEY_NAME) no aro-hcp.env e rode prereqs-azure.sh de novo. Ver README 3.5"
}

checar_policy_regiao() {
  local loc=${1,,} sub=$2 atrib linha nome def_id params def r=0 lidas=0 ilegiveis=0
  local errf; errf=$(mktemp)
  # stdout e stderr separados: aviso do az (ou o trace do bash -x) no meio do JSON quebrava o jq
  if ! atrib=$(az rest --method get -o json \
      --url "https://management.azure.com/subscriptions/$sub/providers/Microsoft.Authorization/policyAssignments?\$filter=atScope()&api-version=2023-04-01" 2>"$errf"); then
    aviso "não consegui listar as Azure Policies: $(head -1 "$errf")"; rm -f "$errf"; return 0
  fi
  rm -f "$errf"
  if ! jq -e '.value | type == "array"' >/dev/null 2>&1 <<<"$atrib"; then
    aviso "resposta das Azure Policies ilegível: verificação de região NÃO feita"; return 0
  fi
  while IFS=$'\t' read -r nome def_id params; do
    [[ "$def_id" == */policyDefinitions/* ]] || continue        # initiatives ficam de fora
    if ! def=$(az rest --method get -o json --url "https://management.azure.com${def_id}?api-version=2023-04-01" 2>/dev/null); then
      ilegiveis=$((ilegiveis + 1)); continue
    fi
    lidas=$((lidas + 1))
    # saída: "op<TAB>loc1,loc2,...<TAB>tipos" para cada condição de location de uma policy deny
    while IFS=$'\t' read -r op lista tipos; do
      [[ -n "$op" ]] || continue
      local bloqueia=0
      case $op in
        notIn)     [[ ",$lista," == *",$loc,"* ]] || bloqueia=1 ;;
        in)        [[ ",$lista," == *",$loc,"* ]] && bloqueia=1 ;;
        notEquals) [[ "$lista" == "$loc" ]] || bloqueia=1 ;;
        equals)    [[ "$lista" == "$loc" ]] && bloqueia=1 ;;
      esac
      if (( bloqueia )); then
        erro "Azure Policy '$nome' nega ${tipos:-recursos} em $loc ($op: ${lista//,/ })"; r=1
      fi
    done < <(jq -r --argjson ap "${params:-null}" "$JQ_POLICY_LOCALIZACAO" <<<"$def" 2>/dev/null)
  done < <(jq -r '.value[] | select(.properties.enforcementMode != "DoNotEnforce")
                 | "\(.name)\t\(.properties.policyDefinitionId)\t\(.properties.parameters // {} | tojson)"' <<<"$atrib")
  if (( r == 0 )); then
    ok "nenhuma Azure Policy legível nega $loc ($lidas definições lidas$( (( ilegiveis )) && echo ", $ilegiveis sem permissão de leitura"))"
  fi
  return $r
}
