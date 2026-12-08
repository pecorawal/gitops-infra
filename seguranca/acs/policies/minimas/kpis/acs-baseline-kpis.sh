#!/usr/bin/env bash
# =============================================================================
# acs-baseline-kpis.sh — mede o ACS antes e depois das políticas mínimas
# (Baseline-Minimo, ../politicas/) e compara uma coleta com a anterior.
#
# Somente leitura: apenas GET na API REST do ACS Central. Não altera nada.
# Dependências: bash 4+, curl, jq 1.6+.
#
# Uso:
#   export ROX_ENDPOINT=central-stackrox.apps.<cluster>:443   # ou https://...
#   export ROX_API_TOKEN=<token com papel "Analyst" (leitura em tudo)>
#   ./acs-baseline-kpis.sh -o antes                  # baseline (dia 0)
#   ./acs-baseline-kpis.sh -o fase-2 -c antes        # nova coleta + comparativo
#
# Saída (diretório):
#   resumo.md                 relatório legível: KPIs, as 43 políticas, top violações
#   kpis.csv / kpis.json      KPIs em formato tabular / estruturado
#   baseline-politicas.csv    cada política do baseline: clone e default original
#   comparativo.md / .csv     só com -c: delta contra a coleta anterior
#   raw/                      respostas brutas da API (evidência / auditoria)
# =============================================================================
set -Eeuo pipefail

VERSION="2.0.0"
LIMIT="${ROX_PAGE_LIMIT:-1000}"
MAXPAGES="${ROX_MAX_PAGES:-200}"
DIAS="${ROX_JANELA_DIAS:-7}"
PREFIXO="${ROX_BASELINE_PREFIX:-BM-}"
CATEGORIA="${ROX_BASELINE_CATEGORY:-Baseline-Minimo}"
OUT=""
COMPARE=""
INSECURE=0
CA_CERT="${ROX_CA_CERT:-}"

usage() {
  sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'
  cat <<AJUDA

Opções:
  -o DIR      diretório de saída (padrão: acs-baseline-AAAAMMDD-HHMM)
  -c PATH     compara com coleta anterior (diretório ou kpis.json)
  -d DIAS     janela para eventos recentes: runtime e deploys bloqueados (padrão $DIAS)
  -k          não valida o certificado TLS do Central (laboratório)
  -C ARQ      CA para validar o certificado do Central (ou ROX_CA_CERT)
  -l N        itens por página na API (padrão $LIMIT; ROX_PAGE_LIMIT)
  -h          ajuda

Autenticação: ROX_API_TOKEN (recomendado, papel Analyst) ou, só em laboratório,
ROX_ADMIN_PASSWORD (usuário admin do Central).
Prefixo e categoria do baseline: ROX_BASELINE_PREFIX ($PREFIXO), ROX_BASELINE_CATEGORY ($CATEGORIA).
AJUDA
}

while getopts ":o:c:d:kC:l:h" opt; do
  case "$opt" in
    o) OUT="$OPTARG" ;;
    c) COMPARE="$OPTARG" ;;
    d) DIAS="$OPTARG" ;;
    k) INSECURE=1 ;;
    C) CA_CERT="$OPTARG" ;;
    l) LIMIT="$OPTARG" ;;
    h) usage; exit 0 ;;
    *) usage; exit 2 ;;
  esac
done

log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die()  { log "ERRO: $*"; exit 1; }

for bin in curl jq; do command -v "$bin" >/dev/null || die "'$bin' não encontrado no PATH"; done
[[ -n "${ROX_ENDPOINT:-}" ]] || die "defina ROX_ENDPOINT (ex.: central-stackrox.apps.cluster:443)"
[[ -n "${ROX_API_TOKEN:-}" || -n "${ROX_ADMIN_PASSWORD:-}" ]] \
  || die "defina ROX_API_TOKEN (papel Analyst) ou, em laboratório, ROX_ADMIN_PASSWORD"
[[ "$DIAS" =~ ^[0-9]+$ ]] || die "-d espera um número de dias"

if [[ -n "$COMPARE" ]]; then
  [[ -d "$COMPARE" ]] && COMPARE="$COMPARE/kpis.json"
  [[ -f "$COMPARE" ]] || die "coleta anterior não encontrada: $COMPARE"
fi

BASE="${ROX_ENDPOINT%/}"
[[ "$BASE" =~ ^https?:// ]] || BASE="https://$BASE"

CURL_OPTS=(-sS --fail --connect-timeout 15 --max-time 120 --retry 2 -H "Accept: application/json")
if [[ -n "${ROX_API_TOKEN:-}" ]]; then CURL_OPTS+=(-H "Authorization: Bearer $ROX_API_TOKEN")
else CURL_OPTS+=(-u "admin:$ROX_ADMIN_PASSWORD"); fi
(( INSECURE )) && CURL_OPTS+=(-k)
[[ -n "$CA_CERT" ]] && CURL_OPTS+=(--cacert "$CA_CERT")

OUT="${OUT:-acs-baseline-$(date +%Y%m%d-%H%M)}"
RAW="$OUT/raw"
mkdir -p "$RAW/pages" "$RAW/policies"
ERRLOG="$RAW/erros.log"; : > "$ERRLOG"

enc() { jq -rn --arg v "$1" '$v|@uri'; }

# get_to <path> <arquivo>: grava a resposta; em falha grava null e registra aviso
get_to() {
  local path="$1" file="$2" err
  if curl "${CURL_OPTS[@]}" "$BASE$path" -o "$file.tmp" 2>"$file.err" && jq -e . "$file.tmp" >/dev/null 2>&1; then
    mv "$file.tmp" "$file"; rm -f "$file.err"; return 0
  fi
  err="$(head -c 300 "$file.err" 2>/dev/null || true)"
  printf '%s\t%s\n' "$path" "$err" >> "$ERRLOG"
  log "AVISO: $path indisponível (${err:-resposta inválida}) — KPI ficará vazio"
  echo 'null' > "$file"; rm -f "$file.tmp" "$file.err"; return 1
}

count() { get_to "$2?query=$(enc "$3")" "$RAW/count_$1.json" || true; }

# paginate <nome> <path> <query> <chave do array>
paginate() {
  local name="$1" path="$2" q="$3" key="$4" off=0 page=0 n
  rm -f "$RAW/pages/${name}_"*.json
  while :; do
    local f="$RAW/pages/${name}_${page}.json"
    get_to "$path?query=$(enc "$q")&pagination.offset=$off&pagination.limit=$LIMIT" "$f" || break
    n="$(jq --arg k "$key" '(.[$k] // []) | length' "$f")"
    off=$((off + n)); page=$((page + 1))
    (( n < LIMIT )) && break
    (( page >= MAXPAGES )) && { log "AVISO: limite de $MAXPAGES páginas em $name — resultado truncado"; break; }
  done
  if compgen -G "$RAW/pages/${name}_*.json" >/dev/null; then
    jq -s --arg k "$key" '[.[] | select(. != null) | (.[$k] // [])[]]' "$RAW/pages/${name}_"*.json > "$RAW/$name.json"
  else
    echo '[]' > "$RAW/$name.json"
  fi
  log "  $name: $(jq length "$RAW/$name.json") itens"
}

# ----------------------------------------------------------------------------
log "ACS baseline KPIs v$VERSION → $BASE (janela: $DIAS dias)"
get_to /v1/auth/status "$RAW/auth_status.json" || die "Central inacessível ou credencial inválida (veja $ERRLOG)"
get_to /v1/metadata "$RAW/metadata.json" || true

log "Inventário"
get_to /v1/clusters   "$RAW/clusters.json"   || true
get_to /v1/namespaces "$RAW/namespaces.json" || true
count deployments      /v1/deploymentscount ""
count images           /v1/imagescount      ""

log "Vulnerabilidades"
count img_fix_critical  /v1/imagescount      "Fixable:true+Severity:CRITICAL_VULNERABILITY_SEVERITY"
count img_fix_important /v1/imagescount      "Fixable:true+Severity:IMPORTANT_VULNERABILITY_SEVERITY"
count dep_fix_critical  /v1/deploymentscount "Fixable:true+Severity:CRITICAL_VULNERABILITY_SEVERITY"
count img_latest        /v1/imagescount      "Image Tag:latest"
count img_older_90d     /v1/imagescount      "Image Created Time:>90d"
paginate images /v1/images "" images
get_to "/v2/vulnerability-exceptions?query=$(enc 'Request Status:APPROVED')" "$RAW/vuln_exceptions.json" || true

log "Políticas"
get_to /v1/policies "$RAW/policies_list.json" || true
rm -f "$RAW/policies/"*.json
while read -r pid; do
  [[ -n "$pid" ]] && { get_to "/v1/policies/$pid" "$RAW/policies/$pid.json" || true; }
done < <(jq -r '.policies[]?.id' "$RAW/policies_list.json")
if compgen -G "$RAW/policies/*.json" >/dev/null; then
  jq -s '[.[] | select(. != null)]' "$RAW/policies/"*.json > "$RAW/policies.json"
else
  echo '[]' > "$RAW/policies.json"
fi
log "  policies: $(jq length "$RAW/policies.json") itens"

log "Violações"
count alerts_active    /v1/alertscount "Violation State:ACTIVE"
count alerts_resolved  /v1/alertscount "Violation State:RESOLVED"
count alerts_attempted /v1/alertscount "Violation State:ATTEMPTED"
paginate alerts    /v1/alerts "Violation State:ACTIVE"    alerts
# ATTEMPTED = deploy barrado pelo Admission Controller (o objeto nunca chegou a existir)
paginate attempted /v1/alerts "Violation State:ATTEMPTED" alerts

log "Prontidão (integrações)"
get_to /v1/notifiers             "$RAW/notifiers.json"             || true
get_to /v1/imageintegrations     "$RAW/imageintegrations.json"     || true
get_to /v1/signatureintegrations "$RAW/signatureintegrations.json" || true

# ----------------------------------------------------------------------------
log "Calculando KPIs"
slurp() { printf -- '--slurpfile %s %s ' "$1" "$2"; }
# shellcheck disable=SC2046
jq -n \
  --arg central "$BASE" --arg script_version "$VERSION" \
  --arg gerado_em "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg prefixo "$PREFIXO" --arg categoria "$CATEGORIA" --argjson dias "$DIAS" \
  $(slurp meta "$RAW/metadata.json") $(slurp clusters "$RAW/clusters.json") \
  $(slurp ns "$RAW/namespaces.json") $(slurp cdep "$RAW/count_deployments.json") \
  $(slurp cimg "$RAW/count_images.json") $(slurp cfc "$RAW/count_img_fix_critical.json") \
  $(slurp cfi "$RAW/count_img_fix_important.json") $(slurp cdfc "$RAW/count_dep_fix_critical.json") \
  $(slurp clat "$RAW/count_img_latest.json") $(slurp cold "$RAW/count_img_older_90d.json") \
  $(slurp images "$RAW/images.json") $(slurp vex "$RAW/vuln_exceptions.json") \
  $(slurp pol "$RAW/policies.json") $(slurp cact "$RAW/count_alerts_active.json") \
  $(slurp cres "$RAW/count_alerts_resolved.json") $(slurp catt "$RAW/count_alerts_attempted.json") \
  $(slurp alerts "$RAW/alerts.json") $(slurp attempted "$RAW/attempted.json") \
  $(slurp notif "$RAW/notifiers.json") $(slurp iint "$RAW/imageintegrations.json") \
  $(slurp sint "$RAW/signatureintegrations.json") \
'
def cnt(f): (f[0] // null) | if . == null then null else (.count // 0 | tonumber) end;
def pct(a; b): if (a == null or b == null or b == 0) then null else ((a * 1000 / b) | round / 10) end;
def ts: (sub("\\.[0-9]+"; "") | fromdateiso8601)? // null;
def recente: (.time | ts) as $t | $t != null and (now - $t) <= ($dias * 86400);
def k(id; cat; nome; v; u; m): {id: id, categoria: cat, kpi: nome, valor: v, unidade: u, melhor: m};
def enabled: (.disabled // false) | not;
def acts: [(.enforcementActions // [])[] | select(. != "UNSET_ENFORCEMENT")];
def enf_build:   acts | any(. == "FAIL_BUILD_ENFORCEMENT");
def enf_deploy:  acts | any(. == "SCALE_TO_ZERO_ENFORCEMENT" or . == "UNSATISFIABLE_NODE_CONSTRAINT_ENFORCEMENT"
                         or . == "FAIL_DEPLOYMENT_CREATE_ENFORCEMENT" or . == "FAIL_DEPLOYMENT_UPDATE_ENFORCEMENT");
def enf_runtime: acts | any(. == "KILL_POD_ENFORCEMENT" or . == "FAIL_KUBE_REQUEST_ENFORCEMENT");
def enf_fase(f): if f == "BUILD" then enf_build elif f == "DEPLOY" then enf_deploy else enf_runtime end;
def nsof: (.commonEntityInfo.namespace // .deployment.namespace // .resource.namespace // "-");
def clof: (.commonEntityInfo.clusterName // .deployment.clusterName // .resource.clusterName // "-");
def bm_id: (.name // "") | capture("^" + $prefixo + "(?<id>[BDR][0-9]+[a-z]?) ") | .id;
def eh_bm: ((.name // "") | startswith($prefixo));

# As políticas mínimas (../politicas/catalogo.yaml): id → fase, modo-alvo e a default que o clone substitui
def catalogo: [
# >>> GERADO por scripts/gerar-politicas.py a partir de politicas/catalogo.yaml
  {id:"B1a", fase:"BUILD", alvo:"enforce", original:"Fixable Severity at least Important"},
  {id:"B1b", fase:"BUILD", alvo:"inform", original:"Fixable Severity at least Important"},
  {id:"B2", fase:"BUILD", alvo:"enforce", original:"Log4Shell: log4j Remote Code Execution vulnerability"},
  {id:"B3", fase:"BUILD", alvo:"enforce", original:"Spring4Shell (Spring Framework Remote Code Execution) and Spring Cloud Function vulnerabilities"},
  {id:"B4", fase:"BUILD", alvo:"enforce", original:"Latest tag"},
  {id:"B5", fase:"BUILD", alvo:"enforce", original:null},
  {id:"B7", fase:"BUILD", alvo:"inform", original:"90-Day Image Age"},
  {id:"B8a", fase:"BUILD", alvo:"inform", original:"Red Hat Package Manager in Image"},
  {id:"B8b", fase:"BUILD", alvo:"inform", original:"Ubuntu Package Manager in Image"},
  {id:"B8c", fase:"BUILD", alvo:"inform", original:"Alpine Linux Package Manager (apk) in Image"},
  {id:"B8d", fase:"BUILD", alvo:"inform", original:"Curl in Image"},
  {id:"B9", fase:"BUILD", alvo:"inform", original:"Required Image Label"},
  {id:"D1", fase:"DEPLOY", alvo:"enforce", original:"Privileged Container"},
  {id:"D2", fase:"DEPLOY", alvo:"enforce", original:"Container with privilege escalation allowed"},
  {id:"D3a", fase:"DEPLOY", alvo:"enforce", original:"Docker CIS 5.9 and 5.20: Ensure that the host\u0027s network namespace is not shared"},
  {id:"D3b", fase:"DEPLOY", alvo:"enforce", original:"Docker CIS 5.15: Ensure that the host\u0027s process namespace is not shared"},
  {id:"D3c", fase:"DEPLOY", alvo:"enforce", original:"Docker CIS 5.16: Ensure that the host\u0027s IPC namespace is not shared"},
  {id:"D4a", fase:"DEPLOY", alvo:"enforce", original:"Mounting Sensitive Host Directories"},
  {id:"D4b", fase:"DEPLOY", alvo:"enforce", original:"Mount Container Runtime Socket"},
  {id:"D5", fase:"DEPLOY", alvo:"enforce", original:"Environment Variable Contains Secret"},
  {id:"D6a", fase:"DEPLOY", alvo:"inform", original:"CAP_SYS_ADMIN capability added"},
  {id:"D6b", fase:"DEPLOY", alvo:"inform", original:"Drop All Capabilities"},
  {id:"D7", fase:"DEPLOY", alvo:"inform", original:"Docker CIS 4.1: Ensure That a User for the Container Has Been Created"},
  {id:"D8", fase:"DEPLOY", alvo:"inform", original:"Container using read-write root filesystem"},
  {id:"D9", fase:"DEPLOY", alvo:"inform", original:"No CPU request or memory limit specified"},
  {id:"D10", fase:"DEPLOY", alvo:"inform", original:"Pod Service Account Token Automatically Mounted"},
  {id:"D11", fase:"DEPLOY", alvo:"inform", original:"Deployments should have at least one ingress Network Policy"},
  {id:"R1", fase:"RUNTIME", alvo:"enforce", original:"Shell Spawned by Java Application"},
  {id:"R2", fase:"RUNTIME", alvo:"enforce", original:"Cryptocurrency Mining Process Execution"},
  {id:"R3a", fase:"RUNTIME", alvo:"enforce", original:"Netcat Execution Detected"},
  {id:"R3b", fase:"RUNTIME", alvo:"enforce", original:"nmap Execution"},
  {id:"R3c", fase:"RUNTIME", alvo:"enforce", original:"Remote File Copy Binary Execution"},
  {id:"R4a", fase:"RUNTIME", alvo:"enforce", original:"Process Targeting Cluster Kubelet Endpoint"},
  {id:"R4b", fase:"RUNTIME", alvo:"enforce", original:"iptables Execution"},
  {id:"R5a", fase:"RUNTIME", alvo:"inform", original:"Red Hat Package Manager Execution"},
  {id:"R5b", fase:"RUNTIME", alvo:"inform", original:"Ubuntu Package Manager Execution"},
  {id:"R5c", fase:"RUNTIME", alvo:"inform", original:"Alpine Linux Package Manager Execution"},
  {id:"R6a", fase:"RUNTIME", alvo:"inform", original:"Kubernetes Actions: Exec into Pod"},
  {id:"R6b", fase:"RUNTIME", alvo:"inform", original:"Kubernetes Actions: Port Forward to Pod"},
  {id:"R7a", fase:"RUNTIME", alvo:"inform", original:"OpenShift: Kubeadmin Secret Accessed"},
  {id:"R7b", fase:"RUNTIME", alvo:"inform", original:"OpenShift: Central Admin Secret Accessed"},
  {id:"R8a", fase:"RUNTIME", alvo:"inform", original:"Unauthorized Process Execution"},
  {id:"R8b", fase:"RUNTIME", alvo:"inform", original:"Unauthorized Network Flow"}
# <<< fim do bloco gerado
];

($clusters[0].clusters // null)     as $cl
| ($ns[0].namespaces // null)       as $nss
| ($images[0] // [])                as $imgs
| ($pol[0] // [])                   as $pols
| ($alerts[0] // [])                as $al
| ($attempted[0] // [])             as $att
| cnt($cdep)                        as $ndep
| ([$pols[] | select(enabled)])     as $en
| ([$pols[] | select(eh_bm)])       as $bm
| ([$al[] | select(.policy | eh_bm)]) as $bmal
| ([catalogo[] | .original // empty] | unique) as $originais
| ([$al[] | select(.lifecycleStage == "DEPLOY") | .deployment.id // empty] | unique | length) as $dep_viol_deploy
| ([$al[] | .deployment.id // empty] | unique | length) as $dep_viol_any
| ([$al[] | select(.lifecycleStage == "RUNTIME") | select(recente)] | length) as $rt_recente
| ([catalogo[] | select(.fase == "BUILD" and .alvo == "enforce") | .id]) as $build_gate
| ([catalogo[] | select(.alvo == "enforce")]) as $alvo_enf
| ([$al[] | select(.policy.name == "Emergency Deployment Annotation") | .deployment.id // empty] | unique) as $bg
| {
  gerado_em: $gerado_em,
  central: $central,
  versao_acs: ($meta[0].version // null),
  script_version: $script_version,
  janela_dias: $dias,
  kpis: [
    k("INV-01"; "Inventário"; "Clusters protegidos";                 ($cl | if . == null then null else length end); "qtd"; "info"),
    k("INV-02"; "Inventário"; "Clusters com saúde HEALTHY";          ($cl | if . == null then null else [.[] | select(.healthStatus.overallHealthStatus == "HEALTHY")] | length end); "qtd"; "maior"),
    k("INV-03"; "Inventário"; "Namespaces";                          ($nss | if . == null then null else length end); "qtd"; "info"),
    k("INV-04"; "Inventário"; "Deployments";                         $ndep; "qtd"; "info"),
    k("INV-05"; "Inventário"; "Imagens";                             cnt($cimg); "qtd"; "info"),

    k("VUL-01"; "Vulnerabilidades"; "Imagens com CVE Critical corrigível";     cnt($cfc);  "qtd"; "menor"),
    k("VUL-02"; "Vulnerabilidades"; "Imagens com CVE Important corrigível";    cnt($cfi);  "qtd"; "menor"),
    k("VUL-03"; "Vulnerabilidades"; "Deployments com CVE Critical corrigível"; cnt($cdfc); "qtd"; "menor"),
    k("VUL-04"; "Vulnerabilidades"; "% deployments com CVE Critical corrigível"; pct(cnt($cdfc); $ndep); "%"; "menor"),
    k("VUL-05"; "Vulnerabilidades"; "% imagens com ao menos 1 CVE corrigível";
        pct(([$imgs[] | select((.fixableCves // 0) > 0)] | length); ($imgs | length)); "%"; "menor"),
    k("VUL-06"; "Vulnerabilidades"; "Soma de CVEs corrigíveis por imagem";     ([$imgs[] | .fixableCves // 0] | add // 0); "qtd"; "menor"),
    k("VUL-07"; "Vulnerabilidades"; "Imagens com tag latest";                  cnt($clat); "qtd"; "menor"),
    k("VUL-08"; "Vulnerabilidades"; "Imagens com mais de 90 dias";             cnt($cold); "qtd"; "menor"),
    k("VUL-09"; "Vulnerabilidades"; "Exceções de CVE aprovadas";
        ($vex[0] | if . == null then null else ((.exceptions // []) | length) end); "qtd"; "info"),

    k("POL-01"; "Políticas"; "Políticas cadastradas";                ($pols | length); "qtd"; "info"),
    k("POL-02"; "Políticas"; "Políticas habilitadas";                ($en | length); "qtd"; "info"),
    k("POL-03"; "Políticas"; "Políticas customizadas";               ([$pols[] | select((.isDefault // false) | not)] | length); "qtd"; "info"),
    k("POL-04"; "Políticas"; "Habilitadas com enforcement (qualquer fase)"; ([$en[] | select(acts | length > 0)] | length); "qtd"; "maior"),
    k("POL-05"; "Políticas"; "Enforcement em BUILD";                 ([$en[] | select(enf_build)] | length); "qtd"; "maior"),
    k("POL-06"; "Políticas"; "Enforcement em DEPLOY";                ([$en[] | select(enf_deploy)] | length); "qtd"; "maior"),
    k("POL-07"; "Políticas"; "Enforcement em RUNTIME";               ([$en[] | select(enf_runtime)] | length); "qtd"; "maior"),
    k("POL-08"; "Políticas"; "Habilitadas com notifier";             ([$en[] | select((.notifiers // []) | length > 0)] | length); "qtd"; "maior"),
    k("POL-09"; "Políticas"; ("Políticas na categoria " + $categoria); ([$pols[] | select((.categories // []) | index($categoria))] | length); "qtd"; "maior"),
    k("POL-10"; "Políticas"; "Políticas gerenciadas como código (declarativas)"; ([$pols[] | select(.source == "DECLARATIVE")] | length); "qtd"; "maior"),

    k("BM-01"; "Baseline mínimo"; "Políticas do baseline implantadas (de \(catalogo | length))"; ([$bm[] | bm_id] | unique | length); "qtd"; "maior"),
    k("BM-02"; "Baseline mínimo"; "Políticas do baseline habilitadas";  ([$bm[] | select(enabled)] | length); "qtd"; "maior"),
    k("BM-03"; "Baseline mínimo"; "Em enforce no BUILD (alvo: \([catalogo[] | select(.fase=="BUILD" and .alvo=="enforce")] | length))";
        ([$bm[] | select(enabled and enf_build)] | length); "qtd"; "maior"),
    k("BM-04"; "Baseline mínimo"; "Em enforce no DEPLOY (alvo: \([catalogo[] | select(.fase=="DEPLOY" and .alvo=="enforce")] | length))";
        ([$bm[] | select(enabled and enf_deploy)] | length); "qtd"; "maior"),
    k("BM-05"; "Baseline mínimo"; "Em enforce no RUNTIME (alvo: \([catalogo[] | select(.fase=="RUNTIME" and .alvo=="enforce")] | length))";
        ([$bm[] | select(enabled and enf_runtime)] | length); "qtd"; "maior"),
    k("BM-06"; "Baseline mínimo"; "% do rollout de enforce concluído";
        pct(([$alvo_enf[] | .id as $i | .fase as $f | select(any($bm[]; bm_id == $i and enabled and enf_fase($f)))] | length); ($alvo_enf | length)); "%"; "maior"),
    k("BM-07"; "Baseline mínimo"; "Defaults clonadas ainda habilitadas (contagem em dobro)";
        ([$pols[] | select((.isDefault // false) and enabled and (.name as $n | $originais | index($n)))] | length); "qtd"; "menor"),
    k("BM-08"; "Baseline mínimo"; "Violações ativas das políticas do baseline"; ($bmal | length); "qtd"; "menor"),
    k("BM-09"; "Baseline mínimo"; "Workloads com violação de DEPLOY do baseline";
        ([$bmal[] | select(.lifecycleStage == "DEPLOY") | .deployment.id // empty] | unique | length); "qtd"; "menor"),
    k("BM-10"; "Baseline mínimo"; "Workloads rodando imagem que o gate de build barraria";
        ([$bmal[] | select(.policy | bm_id as $i | $build_gate | index($i)) | .deployment.id // empty] | unique | length); "qtd"; "menor"),
    k("BM-11"; "Baseline mínimo"; "Violações RUNTIME do baseline (últimos \($dias) dias)";
        ([$bmal[] | select(.lifecycleStage == "RUNTIME") | select(recente)] | length); "qtd"; "menor"),

    k("ENF-01"; "Enforcement aplicado"; "Deploys barrados pelo Admission Controller (últimos \($dias) dias)";
        ([$att[] | select(recente)] | length); "qtd"; "info"),
    k("ENF-02"; "Enforcement aplicado"; "Deploys barrados (histórico)"; cnt($catt); "qtd"; "info"),
    k("ENF-03"; "Enforcement aplicado"; "Pods mortos pelo ACS em runtime";
        ([$al[] | select(.enforcementAction == "KILL_POD_ENFORCEMENT") | .enforcementCount // 0] | add // 0); "qtd"; "info"),
    k("ENF-04"; "Enforcement aplicado"; "Deployments escalados para zero pelo ACS";
        ([$al[] | select(.enforcementAction == "SCALE_TO_ZERO_ENFORCEMENT" and (.enforcementCount // 0) > 0)
          | .deployment.id // empty | select(. as $d | $bg | index($d) | not)] | unique | length); "qtd"; "info"),
    k("ENF-05"; "Enforcement aplicado"; "Deployments liberados por break-glass (cada um exige ticket)"; ($bg | length); "qtd"; "menor"),

    k("VIO-01"; "Violações"; "Violações ativas (todas as políticas)"; cnt($cact); "qtd"; "menor"),
    k("VIO-02"; "Violações"; "Ativas em BUILD (o roxctl não grava alerta: ver BM-10 e o CI)"; ([$al[] | select(.lifecycleStage == "BUILD")] | length); "qtd"; "info"),
    k("VIO-03"; "Violações"; "Ativas em DEPLOY";                     ([$al[] | select(.lifecycleStage == "DEPLOY")]  | length); "qtd"; "menor"),
    k("VIO-04"; "Violações"; "Ativas em RUNTIME";                    ([$al[] | select(.lifecycleStage == "RUNTIME")] | length); "qtd"; "menor"),
    k("VIO-05"; "Violações"; "Ativas de severidade Critical";        ([$al[] | select(.policy.severity == "CRITICAL_SEVERITY")] | length); "qtd"; "menor"),
    k("VIO-06"; "Violações"; "Ativas de severidade High";            ([$al[] | select(.policy.severity == "HIGH_SEVERITY")]     | length); "qtd"; "menor"),
    k("VIO-07"; "Violações"; "Deployments com ao menos 1 violação ativa"; $dep_viol_any; "qtd"; "menor"),
    k("VIO-08"; "Violações"; "% deployments com violação de DEPLOY"; pct($dep_viol_deploy; $ndep); "%"; "menor"),
    k("VIO-09"; "Violações"; "Violações RUNTIME (últimos \($dias) dias)"; $rt_recente; "qtd"; "menor"),
    k("VIO-10"; "Violações"; "Violações com enforcement aplicado";   ([$al[] | select((.enforcementCount // 0) > 0)] | length); "qtd"; "info"),
    k("VIO-11"; "Violações"; "Namespaces com violação Critical";     ([$al[] | select(.policy.severity == "CRITICAL_SEVERITY") | (clof + "/" + nsof)] | unique | length); "qtd"; "menor"),
    k("VIO-12"; "Violações"; "Violações resolvidas (histórico)";     cnt($cres); "qtd"; "maior"),

    k("PRT-01"; "Prontidão"; "Clusters com Admission Controller ativo";
        ($cl | if . == null then null else [.[] | select((.dynamicConfig.admissionControllerConfig.enabled // .admissionController // false) == true)] | length end); "qtd"; "maior"),
    k("PRT-02"; "Prontidão"; "Clusters avaliando também updates";
        ($cl | if . == null then null else [.[] | select((.dynamicConfig.admissionControllerConfig.enforceOnUpdates // .admissionControllerUpdates // false) == true)] | length end); "qtd"; "maior"),
    k("PRT-03"; "Prontidão"; "Clusters com break-glass desabilitado";
        ($cl | if . == null then null else [.[] | select(.dynamicConfig.admissionControllerConfig.disableBypass == true)] | length end); "qtd"; "info"),
    k("PRT-04"; "Prontidão"; "Notifiers configurados";               ($notif[0] | if . == null then null else ((.notifiers // []) | length) end); "qtd"; "maior"),
    k("PRT-05"; "Prontidão"; "Integrações de registry";              ($iint[0] | if . == null then null else ((.integrations // []) | length) end); "qtd"; "maior"),
    k("PRT-06"; "Prontidão"; "Integrações de assinatura de imagem";  ($sint[0] | if . == null then null else ((.integrations // []) | length) end); "qtd"; "maior")
  ],

  baseline_politicas: [
    catalogo[] as $b
    | [$bm[] | select(bm_id == $b.id)] as $m
    | [$pols[] | select(.isDefault // false) | select(.name == $b.original)] as $o
    | [$bmal[] | select(.policy | bm_id == $b.id)] as $v
    | [$al[] | select(.policy.name == $b.original)] as $vo
    | {
        id: $b.id, fase: $b.fase, modo_alvo: $b.alvo,
        politica: ([$m[].name] | join(" | ")),
        implantada: ($m | length > 0),
        habilitada: ($m | any(enabled)),
        enforce: ($m | any(enabled and enf_fase($b.fase))),
        violacoes_ativas: ($v | length),
        workloads_afetados: ([$v[] | .deployment.id // empty] | unique | length),
        original: ($b.original // "(custom)"),
        original_habilitada: (if $b.original == null then null else ($o | any(enabled)) end),
        violacoes_original: (if $b.original == null then null else ($vo | length) end)
      }
  ],

  top_politicas: (
    [$al | group_by(.policy.name)[] | {politica: .[0].policy.name, fase: .[0].lifecycleStage,
        severidade: (.[0].policy.severity // "-" | sub("_SEVERITY$"; "")), violacoes: length}]
    | sort_by(-.violacoes) | .[:15]),

  top_namespaces: (
    [$al | group_by(clof + "/" + nsof)[] | {cluster: (.[0] | clof), namespace: (.[0] | nsof), violacoes: length,
        criticas: ([.[] | select(.policy.severity == "CRITICAL_SEVERITY")] | length)}]
    | sort_by(-.criticas, -.violacoes) | .[:15]),

  bloqueios_recentes: (
    [$att[] | select(recente) | {quando: .time, politica: .policy.name, cluster: clof, namespace: nsof,
        workload: (.deployment.name // .resource.name // "-")}] | sort_by(.quando) | reverse | .[:20]),

  coleta: {
    imagens_listadas: ($imgs | length),
    violacoes_listadas: ($al | length),
    bloqueios_listados: ($att | length),
    politicas_lidas: ($pols | length)
  }
}' > "$OUT/kpis.json"

# ----------------------------------------------------------------------------
fmt_jq='def f: if . == null then "n/d" elif (type == "number") then (if . == (.|floor) then tostring else (.*10|round/10|tostring) end) else tostring end;
def yn: if . == null then "-" elif . then "sim" else "não" end;'

jq -r "$fmt_jq"'
  "id;categoria;kpi;valor;unidade;melhor",
  (.kpis[] | [.id, .categoria, .kpi, (.valor|f), .unidade, .melhor] | join(";"))' "$OUT/kpis.json" > "$OUT/kpis.csv"

jq -r "$fmt_jq"'
  "id;fase;modo_alvo;implantada;habilitada;enforce;violacoes_ativas;workloads_afetados;politica;original;original_habilitada;violacoes_original",
  (.baseline_politicas[] | [.id, .fase, .modo_alvo, (.implantada|yn), (.habilitada|yn), (.enforce|yn),
     (.violacoes_ativas|tostring), (.workloads_afetados|tostring), .politica, .original,
     (.original_habilitada|yn), (.violacoes_original|f)] | join(";"))' \
  "$OUT/kpis.json" > "$OUT/baseline-politicas.csv"

jq -r "$fmt_jq"'
"# ACS — KPIs do baseline mínimo",
"",
"- **Gerado em:** \(.gerado_em) (UTC) · janela de eventos recentes: \(.janela_dias) dias",
"- **Central:** \(.central) · **Versão ACS:** \(.versao_acs // "n/d")",
"- **Coleta:** \(.coleta.imagens_listadas) imagens, \(.coleta.violacoes_listadas) violações ativas, \(.coleta.bloqueios_listados) deploys barrados, \(.coleta.politicas_lidas) políticas lidas",
"",
(.kpis | group_by(.categoria) | sort_by(.[0].id | {"INV":0,"VUL":1,"POL":2,"BM-":3,"ENF":4,"VIO":5,"PRT":6}[.[0:3]])[] |
  "## \(.[0].categoria)", "", "| ID | KPI | Valor | Melhor |", "|---|---|---:|---|",
  (.[] | "| \(.id) | \(.kpi) | \(.valor|f)\(if .unidade == "%" and .valor != null then "%" else "" end) | \(.melhor) |"), ""),
"## As políticas mínimas — clone e default original", "",
"| ID | Fase | Alvo | Implantada | Enforce | Violações | Workloads | Default original | Original habilitada | Violações da original |",
"|---|---|---|---|---|---:|---:|---|---|---:|",
(.baseline_politicas[] | "| \(.id) | \(.fase) | \(.modo_alvo) | \(.implantada|yn) | \(.enforce|yn) | \(.violacoes_ativas) | \(.workloads_afetados) | \(.original) | \(.original_habilitada|yn) | \(.violacoes_original|f) |"),
"",
"## Deploys barrados pelo Admission Controller (mais recentes)", "",
(if (.bloqueios_recentes | length) == 0 then "_Nenhum na janela._" else
  ("| Quando (UTC) | Política | Cluster | Namespace | Workload |", "|---|---|---|---|---|",
   (.bloqueios_recentes[] | "| \(.quando[0:19]) | \(.politica) | \(.cluster) | \(.namespace) | \(.workload) |")) end),
"",
"## Top políticas por violações ativas", "",
"| Política | Fase | Severidade | Violações |", "|---|---|---|---:|",
(.top_politicas[] | "| \(.politica) | \(.fase) | \(.severidade) | \(.violacoes) |"),
"",
"## Top namespaces (ordenado por violações críticas)", "",
"| Cluster | Namespace | Críticas | Total |", "|---|---|---:|---:|",
(.top_namespaces[] | "| \(.cluster) | \(.namespace) | \(.criticas) | \(.violacoes) |"),
"",
"> `n/d` = endpoint indisponível nesta versão do ACS ou sem permissão do token (ver `raw/erros.log`).",
"> BUILD: o `roxctl image check` não grava violação no Central. A prova do gate de build é o log do CI; BM-10 mostra o que já roda e seria barrado."
' "$OUT/kpis.json" > "$OUT/resumo.md"

# ----------------------------------------------------------------------------
if [[ -n "$COMPARE" ]]; then
  log "Comparando com $COMPARE"
  jq -n --slurpfile a "$COMPARE" --slurpfile b "$OUT/kpis.json" '
    ($a[0]) as $old | ($b[0]) as $new
    | ($old.kpis | map({key: .id, value: .valor}) | from_entries) as $ov
    | {
        anterior: $old.gerado_em, atual: $new.gerado_em,
        kpis: [ $new.kpis[] | . as $k | ($ov[$k.id]) as $o
          | $k + {anterior: $o,
                  delta: (if ($o == null or $k.valor == null) then null else ($k.valor - $o) end)}
          | . + {variacao_pct: (if (.delta == null or .anterior == null or .anterior == 0) then null else ((.delta * 1000 / .anterior) | round / 10) end),
                 tendencia: (if .delta == null or .melhor == "info" then "-"
                             elif .delta == 0 then "estável"
                             elif ((.melhor == "menor" and .delta < 0) or (.melhor == "maior" and .delta > 0)) then "melhorou"
                             else "piorou" end)} ]
      }' > "$OUT/comparativo.json"

  jq -r "$fmt_jq"'
    "id;kpi;anterior;atual;delta;variacao_pct;tendencia",
    (.kpis[] | [.id, .kpi, (.anterior|f), (.valor|f), (.delta|f), (.variacao_pct|f), .tendencia] | join(";"))' \
    "$OUT/comparativo.json" > "$OUT/comparativo.csv"

  jq -r "$fmt_jq"'
    "# ACS — Comparativo de KPIs", "",
    "- **Anterior:** \(.anterior)", "- **Atual:** \(.atual)", "",
    "| ID | KPI | Antes | Depois | Δ | Δ % | Tendência |", "|---|---|---:|---:|---:|---:|---|",
    (.kpis[] | "| \(.id) | \(.kpi) | \(.anterior|f) | \(.valor|f) | \(.delta|f) | \(.variacao_pct|f) | \(.tendencia) |"),
    "",
    "Melhoraram: \([.kpis[] | select(.tendencia == "melhorou")] | length) · Pioraram: \([.kpis[] | select(.tendencia == "piorou")] | length) · Estáveis: \([.kpis[] | select(.tendencia == "estável")] | length)"
  ' "$OUT/comparativo.json" > "$OUT/comparativo.md"
fi

warn=$(wc -l < "$ERRLOG")
log "Concluído → $OUT/ (resumo.md, kpis.csv, baseline-politicas.csv${COMPARE:+, comparativo.md})"
(( warn > 0 )) && log "$warn endpoint(s) indisponível(is) — detalhes em $ERRLOG"
exit 0
