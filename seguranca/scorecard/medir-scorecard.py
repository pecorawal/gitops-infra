#!/usr/bin/env python3
# ---------------------------------------------------------------------------
#  Scorecard ACS · medição por momento (linha de base → acompanhamento)
#
#  Varre TODAS as políticas customizadas do ACS Central (as que o cliente criou
#  na própria taxonomia; as nativas do ACS ficam fora), lê tudo o que está
#  violando essas regras e calcula cada KPI do Scorecard ACS (alpha) conforme a
#  coluna "Como calcular", agrupado por Business Objective.
#
#    Momento 0 (hoje, linha de base):
#      ./medir-scorecard.py medir --cliente "BNB" --momento 0 --ns-producao 'bnb-.*-prd'
#    Momento 1 (ex.: 30 dias depois, mesmos parâmetros):
#      ./medir-scorecard.py medir --cliente "BNB" --momento 1 --ns-producao 'bnb-.*-prd'
#      ./medir-scorecard.py comparar --cliente "BNB"
#    Só listar as políticas customizadas e o que cada uma alimenta:
#      ./medir-scorecard.py politicas
#
#  Taxonomia do cliente: por padrão entram todas as políticas customizadas.
#  Se a taxonomia tiver prefixo no nome, restrinja com --filtro '^BNB-'.
#  As categorias do ACS de cada política aparecem como agrupamento.
#
#  Autenticação no Central: o script PERGUNTA o endpoint e a credencial. Token
#  e senha são lidos sem eco (como 'read -s') e não ficam no histórico do shell.
#  Primeiro pede o API Token (papel Analyst); Enter em branco pede a senha do admin.
#  Para execução não interativa (CI), as variáveis continuam valendo:
#    ROX_ENDPOINT, ROX_API_TOKEN ou ROX_ADMIN_PASSWORD
#    ROX_CA_CERT=<PEM>  valida o certificado do Central (padrão: não valida, como curl -k)
#  oc (opcional) — OC_CONTEXT=<contexto do hub>: inventário de clusters do ACM
#  (RSK-01), Compliance Operator (fallback do RSK-08) e SecurityPolicy CR (EST-02).
#
#  Requisitos: python3 ≥ 3.8. PyYAML só para o EST-02 (--politicas-dir).
# ---------------------------------------------------------------------------
import argparse
import base64
import csv
import datetime as dt
import getpass
import glob
import html
import io
import json
import os
import re
import ssl
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

# ── Catálogo do Scorecard ACS (alpha) ───────────────────────────────────────
BO = {
    "EFC": ("Eficiência de Custo", "Gastamos menos, em dinheiro e em esforço da equipe, para operar a frota?"),
    "REC": ("Crescimento de Receita", "Quão rápido entregamos e mantemos no ar os serviços que geram receita?"),
    "RSK": ("Mitigação de Risco", "Quão expostos estamos a incidentes, vulnerabilidades e falhas de compliance?"),
    "EST": ("Melhorias Estratégicas", "A plataforma sustenta o crescimento sem depender de pessoas-chave ou de um único provedor?"),
}

CAPACIDADES = {
    "C01": "Consolidação das ferramentas de segurança de contêiner", "C02": "Priorização por risco",
    "C03": "Evidência de compliance automática", "C04": "Segurança no pipeline de CI",
    "C05": "Exceções com prazo e aprovação", "C06": "Gestão de vulnerabilidades em escala",
    "C07": "Bloqueio de deploy inseguro na admissão", "C08": "Detecção em runtime e fora do Git",
    "C09": "Segmentação de rede pelo tráfego real", "C10": "Policy as Code de segurança",
    "C11": "Cobertura uniforme em Kubernetes híbrido", "C12": "Plataforma suportada em vez de ferramenta caseira",
}

# id: (nome, como calcular, categoria/fonte, capacidades, direção, unidade, coleta)
CATALOGO = {
    "EFC-01": ("Ferramentas consolidadas", "Nº e custo anual (licença + manutenção) das ferramentas de segurança de contêiner substituídas", "Contratos / CMDB", "C01 C12", "↑", "R$/ano", "manual"),
    "EFC-02": ("Custo evitado de construção interna", "FTEs necessários para desenvolver e manter funções equivalentes às da plataforma", "Estimativa: tabela função → quem assume", "C12", "↑", "FTE", "manual"),
    "EFC-03": ("Esforço de triagem de vulnerabilidades", "Horas-pessoa por mês para triar e priorizar CVEs", "Timesheet", "C02 C06", "↓", "h/mês", "manual"),
    "EFC-04": ("Esforço de auditoria", "Horas-pessoa para coletar e entregar evidências", "Timesheet", "C03", "↓", "h", "manual"),
    "REC-01": ("Tempo de aprovação de segurança", "Dias em fila de revisão de segurança/compliance antes do go-live", "ITSM", "C04 C05", "↓", "dias", "manual"),
    "REC-02": ("Builds aprovados na primeira execução", "Builds que passam no roxctl image check na primeira execução ÷ total de builds", "Logs do pipeline; ACS Violations (enforcement)", "C04", "↑", "%", "manual"),
    "REC-03": ("Releases adiadas por segurança", "Releases adiadas por vulnerabilidade sem exceção registrada, por mês", "ITSM + exceções do ACS", "C05 C07", "↓", "nº/mês", "manual"),
    "RSK-01": ("Cobertura de segurança", "Clusters com Secured Cluster saudável ÷ total de clusters", "ACS Clusters × inventário de clusters", "C11", "↑", "%", "auto"),
    "RSK-02": ("Deploys inseguros barrados", "Builds reprovados pelo roxctl + deploys bloqueados pelo admission controller, por mês", "Logs do pipeline; ACS Violations (enforcement)", "C04 C07", "↑", "nº/mês", "auto"),
    "RSK-03": ("Shift-left de segurança", "Violações em build + deploy ÷ total de violações (build + deploy + runtime)", "ACS Violations por lifecycle stage", "C04", "↑", "%", "auto"),
    "RSK-04": ("CVEs críticas corrigíveis em produção", "Nº de CVEs críticas/importantes com correção disponível em workloads de produção", "ACS Vulnerability Management; relatórios agendados", "C06", "↓", "nº", "auto"),
    "RSK-05": ("Tempo para remediar CVE crítica", "Média de dias entre a detecção e o deploy da imagem corrigida", "Relatórios do ACS + histórico de deploy", "C02 C06", "↓", "dias", "auto"),
    "RSK-06": ("Mudanças fora do Git", "Nº de ações diretas detectadas (exec, edição manual, acesso a Secret) por mês", "ACS Violations (runtime e audit log)", "C08", "↓", "nº/mês", "auto"),
    "RSK-07": ("Deployments sem NetworkPolicy", "Deployments de produção sem NetworkPolicy aplicada ÷ total de deployments de produção", "ACS Network Graph", "C09", "↓", "%", "auto"),
    "RSK-08": ("Conformidade com benchmarks", "Controles aprovados ÷ controles avaliados nos perfis CIS, NIST ou PCI-DSS", "ACS Compliance", "C03 C11", "↑", "%", "auto"),
    "RSK-09": ("Exceções vencidas em produção", "CVEs com exceção vencida ainda presentes em workloads de produção", "ACS Vulnerability Management (exceções)", "C05", "↓", "nº", "auto"),
    "RSK-10": ("Tempo de resposta a auditoria", "Dias entre a solicitação e a entrega das evidências", "GRC / ITSM", "C03", "↓", "dias", "manual"),
    "EST-01": ("Políticas geridas como código", "Políticas de segurança ativas geridas pelo Git ÷ total de políticas ativas", "ACS + Git", "C10", "↑", "%", "auto"),
    "EST-02": ("Tempo para adotar um novo padrão", "Dias entre publicar a política no Git e 100% dos clusters avaliando a nova versão", "Git + ACS", "C10", "↓", "dias", "auto"),
    "EST-03": ("Consistência em nuvem híbrida", "% dos clusters de cada ambiente (on-prem, cada nuvem) com o mesmo conjunto de políticas ativo", "ACS Clusters e Compliance por cluster", "C11", "↑", "%", "manual"),
    "EST-04": ("Dependência de automação caseira", "Nº de processos críticos de plataforma mantidos só por código interno, e nº de pessoas que dominam cada um", "Inventário interno", "C12", "↓", "nº", "manual"),
}

JORNADA = ["EFC-03", "REC-01", "RSK-01", "RSK-02", "RSK-03", "RSK-04", "RSK-08", "EST-01"]

# Valores que não saem do ACS (informe com --valor CHAVE=N)
EXTRAS_CI = {"build_reprovados": "builds reprovados pelo roxctl na janela (RSK-02)",
             "build_violacoes": "violações de build apontadas pelo roxctl na janela (RSK-03)",
             "total_clusters": "clusters do inventário (denominador do RSK-01)"}

EXCLUIR_NS_PADRAO = (r"^(openshift|kube|open-cluster-management|multicluster-engine|hive|hypershift|"
                     r"stackrox|rhacs-operator|redhat|default$)")

# Critérios de política (policySections.policyGroups.fieldName) que indicam o tema
CAMPOS_CVE = {"cve", "fixable", "severity", "cvss", "nvd cvss", "fixed by", "days since cve was published",
              "days since cve was first discovered in image", "days since cve was first discovered in system",
              "image scan age", "unscanned image"}
CAMPOS_K8S = {"kubernetes resource", "kubernetes api verb", "kubernetes resource name", "kubernetes user name",
              "kubernetes user groups", "is impersonated user"}
CAMPOS_REDE = {"has ingress network policy", "has egress network policy", "missing ingress network policy",
               "missing egress network policy"}

ACAO_CURTA = {
    "FAIL_BUILD_ENFORCEMENT": "build", "SCALE_TO_ZERO_ENFORCEMENT": "deploy",
    "UNSATISFIABLE_NODE_CONSTRAINT_ENFORCEMENT": "deploy", "FAIL_DEPLOYMENT_CREATE_ENFORCEMENT": "deploy",
    "FAIL_DEPLOYMENT_UPDATE_ENFORCEMENT": "deploy", "KILL_POD_ENFORCEMENT": "runtime(kill)",
    "FAIL_KUBE_REQUEST_ENFORCEMENT": "runtime(k8s)",
}


def aviso(msg):
    print(f"AVISO: {msg}", file=sys.stderr)


def erro(msg, codigo=2):
    print(f"ERRO: {msg}", file=sys.stderr)
    sys.exit(codigo)


def agora():
    return dt.datetime.now(dt.timezone.utc)


def parse_ts(s):
    if not s:
        return None
    s = re.sub(r"\.\d+", "", str(s)).replace("Z", "+00:00")
    try:
        d = dt.datetime.fromisoformat(s)
    except ValueError:
        return None
    return d if d.tzinfo else d.replace(tzinfo=dt.timezone.utc)


def slug(s):
    return re.sub(r"[^\w]+", "-", s.lower()).strip("-") or "cliente"


def dir_saida(a):
    base = a.saida or os.path.join(os.path.dirname(os.path.abspath(__file__)), "medicoes")
    d = os.path.join(base, slug(a.cliente))
    os.makedirs(d, exist_ok=True)
    return d


# ── ACS Central ─────────────────────────────────────────────────────────────
class CentralErro(Exception):
    def __init__(self, codigo, msg):
        super().__init__(f"HTTP {codigo}: {msg}")
        self.codigo = codigo


def perguntar(texto, secreto=False):
    """Lê do terminal (secreto = sem eco, como 'read -s'); nada vai para o histórico do shell."""
    if not sys.stdin.isatty():
        erro(f"sem terminal interativo para perguntar '{texto.strip(': ')}': defina a variável de ambiente")
    try:
        v = getpass.getpass(texto) if secreto else input(texto)
    except (EOFError, KeyboardInterrupt):
        print(file=sys.stderr)
        erro("cancelado")
    return v.strip()


class Central:
    def __init__(self):
        ep = os.environ.get("ROX_ENDPOINT") or perguntar("Endpoint do ACS Central (ex.: central-rhacs-operator.apps.<hub>:443): ")
        if not ep:
            erro("endpoint do Central não informado")
        self.base = (ep if ep.startswith("http") else f"https://{ep}").rstrip("/")
        tok, pwd = os.environ.get("ROX_API_TOKEN"), os.environ.get("ROX_ADMIN_PASSWORD")
        if not tok and not pwd:
            tok = perguntar("API Token do ACS, papel Analyst (Enter para usar a senha do admin): ", secreto=True)
            if not tok:
                pwd = perguntar("Senha do usuário admin do ACS: ", secreto=True)
        if tok:
            if tok.startswith("sha256~"):
                erro("o token é do OpenShift (sha256~...). Use um API Token do ACS com papel Analyst.")
            self.auth = f"Bearer {tok}"
        elif pwd:
            self.auth = "Basic " + base64.b64encode(f"admin:{pwd}".encode()).decode()
        else:
            erro("nenhuma credencial informada (API Token ou senha do admin)")
        ca = os.environ.get("ROX_CA_CERT")
        self.ctx = ssl.create_default_context(cafile=ca) if ca else ssl._create_unverified_context()

    def get(self, path, params=None, timeout=120):
        url = self.base + path + ("?" + urllib.parse.urlencode(params) if params else "")
        req = urllib.request.Request(url, headers={"Authorization": self.auth, "Accept": "application/json"})
        try:
            with urllib.request.urlopen(req, context=self.ctx, timeout=timeout) as r:
                return json.loads(r.read().decode() or "{}")
        except urllib.error.HTTPError as e:
            raise CentralErro(e.code, e.read()[:200].decode(errors="replace"))
        except (urllib.error.URLError, OSError) as e:
            raise CentralErro(0, str(e))

    def paginado(self, path, chave, query=None, limite=1000, maximo=500000):
        itens, offset = [], 0
        while True:
            params = {"pagination.limit": limite, "pagination.offset": offset}
            if query:
                params["query"] = query
            lote = self.get(path, params).get(chave) or []
            itens += lote
            if len(lote) < limite or len(itens) >= maximo:
                return itens
            offset += limite

    def checar(self):
        try:
            self.get("/v1/alerts", {"pagination.limit": 1})
        except CentralErro as e:
            causas = {0: f"Central inacessível em {self.base}",
                      401: "credencial recusada (token expirado/revogado ou senha errada)",
                      403: "credencial sem leitura de violações: use API Token com papel Analyst"}
            erro(causas.get(e.codigo, str(e)))


class OC:
    def __init__(self):
        self.ctx = os.environ.get("OC_CONTEXT")
        self.ok = subprocess.run(["which", "oc"], capture_output=True).returncode == 0

    def json(self, *args, timeout=60):
        if not self.ok:
            return None
        cmd = ["oc"] + ([f"--context={self.ctx}"] if self.ctx else []) + list(args) + ["-o", "json"]
        try:
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
            return json.loads(r.stdout) if r.returncode == 0 and r.stdout else None
        except (subprocess.TimeoutExpired, OSError, json.JSONDecodeError):
            return None


# ── Políticas customizadas ──────────────────────────────────────────────────
def campos(det):
    return {(g.get("fieldName") or "").lower()
            for s in det.get("policySections") or [] for g in s.get("policyGroups") or []}


def kpis_da_politica(det):
    """Quais KPIs a política alimenta, lido da própria política (estágio, categoria, critérios)."""
    k = ["RSK-03", "EST-01"]
    cats = {c.lower() for c in det.get("categories") or []}
    f = campos(det)
    estagios = det.get("lifecycleStages") or []
    acoes = [a for a in det.get("enforcementActions") or [] if a != "UNSET_ENFORCEMENT"]
    if acoes and ("BUILD" in estagios or "DEPLOY" in estagios):
        k.append("RSK-02")
    if "vulnerability management" in cats or f & CAMPOS_CVE:
        k.append("RSK-05")
    if "RUNTIME" in estagios and ("kubernetes events" in cats or det.get("eventSource") == "AUDIT_LOG_EVENT"
                                  or f & CAMPOS_K8S):
        k.append("RSK-06")
    if f & CAMPOS_REDE or "network policy" in det.get("name", "").lower():
        k.append("RSK-07")
    return sorted(set(k))


def varrer_politicas(central, filtro=None):
    todas = central.get("/v1/policies").get("policies") or []
    rx = re.compile(filtro) if filtro else None
    custom = [p for p in todas if not p.get("isDefault") and (not rx or rx.search(p["name"]))]
    res = []
    for p in sorted(custom, key=lambda x: x["name"]):
        det = central.get(f"/v1/policies/{p['id']}")
        acoes = [a for a in det.get("enforcementActions") or [] if a != "UNSET_ENFORCEMENT"]
        res.append({
            "id": det["id"], "nome": det["name"],
            "categorias": det.get("categories") or [],
            "habilitada": not det.get("disabled", False),
            "declarativa": det.get("source") == "DECLARATIVE",
            "origem": "Git (declarativa)" if det.get("source") == "DECLARATIVE" else "Console/API",
            "severidade": (det.get("severity") or "").replace("_SEVERITY", ""),
            "estagios": det.get("lifecycleStages") or [],
            "event_source": det.get("eventSource"),
            "modo": "bloqueio" if acoes else "alerta",
            "acoes": sorted({ACAO_CURTA.get(a, a) for a in acoes}),
            "kpis": kpis_da_politica(det),
        })
    return res, todas


# ── Medição ─────────────────────────────────────────────────────────────────
class Medicao:
    def __init__(self, a, central, oc, extras):
        self.a, self.central, self.oc, self.extras = a, central, oc, extras
        self.janela = a.janela
        self.desde = agora() - dt.timedelta(days=self.janela)
        self.ns_prod = a.ns_producao
        self.excluir = re.compile(a.excluir_ns) if a.excluir_ns else None
        self.kpis, self.avisos = {}, []

    def avisar(self, msg):
        self.avisos.append(msg)
        aviso(msg)

    def kpi(self, kid, valor, detalhe, origem="auto", exibir=None):
        un = CATALOGO[kid][5]
        self.kpis[kid] = {"valor": valor, "exibir": exibir or fmt(valor, un), "unidade": un,
                          "detalhe": detalhe, "origem": origem}

    def nd(self, kid, motivo):
        self.kpis[kid] = {"valor": None, "exibir": "n/d", "unidade": CATALOGO[kid][5], "detalhe": motivo, "origem": "n/d"}

    def extra(self, chave):
        v = self.extras.get(chave)
        try:
            return None if v in (None, "") else float(v)
        except ValueError:
            return None

    def por_mes(self, n):
        return n * 30.0 / self.janela

    def pol_kpi(self, kid):
        return {p["id"] for p in self.politicas if kid in p["kpis"]}

    def executar(self):
        self.politicas, self.todas = varrer_politicas(self.central, self.a.filtro)
        if not self.politicas:
            self.avisar("nenhuma política customizada encontrada" + (f" com --filtro '{self.a.filtro}'" if self.a.filtro else ""))
        ids = {p["id"] for p in self.politicas}
        print(f"  {len(self.politicas)} políticas customizadas; lendo violações…", file=sys.stderr)
        try:
            alertas = self.central.paginado("/v1/alerts", "alerts", "Violation State:ACTIVE,ATTEMPTED,RESOLVED")
        except CentralErro as e:
            self.avisar(f"não foi possível ler violações ({e})")
            alertas = []

        def ns(a):
            return (a.get("commonEntityInfo") or {}).get("namespace") or (a.get("deployment") or {}).get("namespace") or ""
        self.alertas = [a for a in alertas if (a.get("policy") or {}).get("id") in ids
                        and not (self.excluir and self.excluir.search(ns(a)))]
        self.janela_alertas = [a for a in self.alertas if (parse_ts(a.get("time")) or agora()) >= self.desde]
        self.contar()
        for f in (self.rsk01, self.rsk02, self.rsk03, self.rsk04, self.rsk05, self.rsk06,
                  self.rsk07, self.rsk08, self.rsk09, self.est01, self.est02):
            kid = f.__name__.upper()[:3] + "-" + f.__name__[3:]
            try:
                f()
            except Exception as e:  # um KPI com problema não derruba a medição
                self.nd(kid, f"erro na coleta: {e}")
                self.avisar(f"{kid}: {e}")
        self.manuais()
        return self.resultado()

    def contar(self):
        for p in self.politicas:
            todas = [a for a in self.alertas if a["policy"]["id"] == p["id"]]
            jan = [a for a in self.janela_alertas if a["policy"]["id"] == p["id"]]
            p["violacoes"] = {
                "ativas_agora": sum(a.get("state") == "ACTIVE" for a in todas),
                "janela": len(jan),
                "barradas": sum(a.get("state") == "ATTEMPTED" for a in jan),
                "resolvidas": sum(a.get("state") == "RESOLVED" for a in jan),
                "deploy": sum(a.get("lifecycleStage") == "DEPLOY" for a in jan),
                "runtime": sum(a.get("lifecycleStage") == "RUNTIME" for a in jan),
                "namespaces": len({(a.get("commonEntityInfo") or {}).get("namespace") for a in todas}),
            }

    # -- KPIs automáticos (coluna "Como calcular")
    def rsk01(self):
        clusters = self.central.get("/v1/clusters").get("clusters") or []
        ok = [c for c in clusters if (c.get("healthStatus") or {}).get("overallHealthStatus") == "HEALTHY"]
        total, fonte = self.extra("total_clusters"), "inventário informado"
        if not total:
            mc = self.oc.json("get", "managedclusters")
            if mc and mc.get("items"):
                total, fonte = len(mc["items"]), "ManagedClusters do ACM"
        if not total:
            total, fonte = len(clusters), "clusters do próprio ACS"
            self.avisar("RSK-01 sem inventário (informe --valor total_clusters=N ou OC_CONTEXT do hub): "
                        "o denominador é o próprio ACS e tende a 100%")
        if not total:
            return self.nd("RSK-01", "nenhum cluster no ACS nem no inventário")
        ruins = [c["name"] for c in clusters if c not in ok]
        self.kpi("RSK-01", 100.0 * len(ok) / total,
                 f"{len(ok)} Secured Clusters saudáveis ÷ {int(total)} clusters ({fonte})"
                 + (f"; não saudáveis: {', '.join(ruins[:5])}" if ruins else ""))

    def rsk02(self):
        deploy = sum(1 for a in self.janela_alertas if a.get("lifecycleStage") == "DEPLOY" and a.get("state") == "ATTEMPTED")
        build = self.extra("build_reprovados")
        det = f"{deploy} deploys recusados pelo admission controller em {self.janela}d"
        if build is None:
            det += "; builds reprovados no CI não informados (--valor build_reprovados=N)"
        else:
            det += f" + {int(build)} builds reprovados pelo roxctl"
        self.kpi("RSK-02", self.por_mes(deploy + (build or 0)), det)

    def rsk03(self):
        deploy = sum(a.get("lifecycleStage") == "DEPLOY" for a in self.janela_alertas)
        runtime = sum(a.get("lifecycleStage") == "RUNTIME" for a in self.janela_alertas)
        build = self.extra("build_violacoes")
        nota = "" if build is not None else "; build do CI não informado (--valor build_violacoes=N)"
        build = build or 0
        total = build + deploy + runtime
        if not total:
            return self.nd("RSK-03", f"nenhuma violação de política customizada em {self.janela}d{nota}")
        self.kpi("RSK-03", 100.0 * (build + deploy) / total,
                 f"(build {int(build)} + deploy {deploy}) ÷ {int(total)} violações (runtime {runtime}), {self.janela}d{nota}")

    def rsk04(self):
        if not self.ns_prod:
            return self.nd("RSK-04", "informe --ns-producao (regex dos namespaces de produção)")
        imagens = self.central.paginado("/v1/images", "images", f"Namespace:r/{self.ns_prod}")
        if not imagens:
            return self.nd("RSK-04", f"nenhuma imagem em namespaces ~ /{self.ns_prod}/")
        freq = {}
        for i, img in enumerate(imagens, 1):
            if i % 25 == 0:
                print(f"  RSK-04: {i}/{len(imagens)} imagens", file=sys.stderr)
            d = self.central.get(f"/v1/images/{img['id']}")
            for comp in (d.get("scan") or {}).get("components") or []:
                for v in comp.get("vulns") or []:
                    if v.get("severity") in ("CRITICAL_VULNERABILITY_SEVERITY", "IMPORTANT_VULNERABILITY_SEVERITY") and v.get("fixedBy"):
                        freq[v["cve"]] = freq.get(v["cve"], 0) + 1
        top = sorted(freq, key=lambda c: -freq[c])[:5]
        self.kpi("RSK-04", len(freq), f"CVEs únicas críticas/importantes com correção em {len(imagens)} imagens de ns ~ /{self.ns_prod}/"
                 + (f"; mais frequentes: {', '.join(top)}" if top else ""))

    def rsk05(self):
        pol = self.pol_kpi("RSK-05")
        if not pol:
            return self.nd("RSK-05", "nenhuma política customizada de CVE (categoria Vulnerability Management ou critério de CVE)")
        dias = []
        for a in self.janela_alertas:
            if a["policy"]["id"] in pol and a.get("state") == "RESOLVED":
                d = self.central.get(f"/v1/alerts/{a['id']}")
                ini, fim = parse_ts(d.get("firstOccurred") or d.get("time")), parse_ts(d.get("resolvedAt") or d.get("time"))
                if ini and fim and fim >= ini:
                    dias.append((fim - ini).total_seconds() / 86400)
        if not dias:
            return self.nd("RSK-05", f"nenhuma violação de CVE resolvida em {self.janela}d ({len(pol)} políticas de CVE)")
        self.kpi("RSK-05", sum(dias) / len(dias), f"média de {len(dias)} violações de CVE resolvidas (detecção → imagem corrigida), {self.janela}d")

    def rsk06(self):
        pol = self.pol_kpi("RSK-06")
        if not pol:
            return self.nd("RSK-06", "nenhuma política customizada de runtime para exec, port-forward ou acesso a Secret")
        n = sum(1 for a in self.janela_alertas if a["policy"]["id"] in pol and a.get("lifecycleStage") == "RUNTIME")
        self.kpi("RSK-06", self.por_mes(n), f"{n} ações diretas detectadas por {len(pol)} políticas em {self.janela}d")

    def rsk07(self):
        pol = self.pol_kpi("RSK-07")
        if not pol:
            return self.nd("RSK-07", "nenhuma política customizada com critério de NetworkPolicy (ex.: 'Has Ingress Network Policy')")
        if not self.ns_prod:
            return self.nd("RSK-07", "informe --ns-producao")
        rx = re.compile(f"^(?:{self.ns_prod})$")
        deps = [d for d in self.central.paginado("/v1/deployments", "deployments", f"Namespace:r/{self.ns_prod}")
                if rx.match(d.get("namespace", ""))]
        if not deps:
            return self.nd("RSK-07", f"nenhum deployment em ns ~ /{self.ns_prod}/")
        sem = {(a.get("deployment") or {}).get("id") for a in self.alertas if a["policy"]["id"] in pol and a.get("state") == "ACTIVE"}
        n = sum(d["id"] in sem for d in deps)
        self.kpi("RSK-07", 100.0 * n / len(deps), f"{n} de {len(deps)} deployments de produção com violação ativa de NetworkPolicy")

    def rsk08(self):
        perfis = [p for p in (self.a.perfis_compliance or "").split(",") if p]
        aprov = aval = 0
        fonte = None
        try:
            st = self.central.get("/v2/compliance/scan/stats/profiles")
            for s in st.get("scanStats") or st.get("scan_stats") or []:
                nome = s.get("profileName") or s.get("profile_name") or ""
                if perfis and not any(p in nome for p in perfis):
                    continue
                for c in s.get("checkStats") or s.get("check_stats") or []:
                    n = int(c.get("count") or 0)
                    aprov += n if c.get("status") == "PASS" else 0
                    aval += n if c.get("status") in ("PASS", "FAIL") else 0
            fonte = "ACS Compliance"
        except CentralErro:
            pass
        if not aval:
            for it in (self.oc.json("get", "compliancecheckresults", "-A") or {}).get("items") or []:
                scan = (it.get("metadata", {}).get("labels") or {}).get("compliance.openshift.io/scan-name", "")
                if perfis and not any(p in scan for p in perfis):
                    continue
                aprov += it.get("status") == "PASS"
                aval += it.get("status") in ("PASS", "FAIL")
            fonte = "Compliance Operator (oc)"
        if not aval:
            return self.nd("RSK-08", "sem resultados de compliance no ACS nem no Compliance Operator")
        self.kpi("RSK-08", 100.0 * aprov / aval, f"{aprov} aprovados ÷ {aval} controles avaliados"
                 + (f" (perfis: {', '.join(perfis)})" if perfis else "") + f"; fonte: {fonte}")

    def rsk09(self):
        try:
            exc = self.central.get("/v2/vulnerability-exceptions").get("exceptions") or []
        except CentralErro as e:
            return self.nd("RSK-09", f"API de exceções indisponível (HTTP {e.codigo})")
        venc = [x for x in exc if x.get("expired") and str(x.get("status", "")).startswith("APPROVED")]
        cves = {c for x in venc for c in x.get("cves") or []}
        self.kpi("RSK-09", len(cves), f"{len(cves)} CVEs em {len(venc)} exceções aprovadas e vencidas (de {len(exc)}); "
                 "confirmar presença em produção")

    def est01(self):
        ativas = [p for p in self.todas if not p.get("disabled")]
        git = [p for p in ativas if p.get("source") == "DECLARATIVE"]
        c_ativas = [p for p in self.politicas if p["habilitada"]]
        c_git = [p for p in c_ativas if p["declarativa"]]
        if not ativas:
            return self.nd("EST-01", "nenhuma política ativa no Central")
        self.kpi("EST-01", 100.0 * len(git) / len(ativas),
                 f"{len(git)} geridas pelo Git ÷ {len(ativas)} políticas ativas no Central; "
                 f"customizadas: {len(c_git)} de {len(c_ativas)}")

    def est02(self):
        d = self.a.politicas_dir
        if not d:
            return self.nd("EST-02", "informe --politicas-dir (SecurityPolicy CRs no Git) e OC_CONTEXT do Central")
        import yaml  # só aqui
        nomes = {p["nome"] for p in self.politicas}
        dias = []
        for f in sorted(glob.glob(os.path.join(d, "*.y*ml"))):
            with open(f, encoding="utf-8") as fh:
                for doc in yaml.safe_load_all(fh):
                    if not doc or doc.get("kind") != "SecurityPolicy" or (doc.get("spec") or {}).get("policyName") not in nomes:
                        continue
                    r = subprocess.run(["git", "-C", d, "log", "-1", "--format=%ct", "--", f], capture_output=True, text=True)
                    if not r.stdout.strip():
                        continue
                    commit = dt.datetime.fromtimestamp(int(r.stdout.strip()), dt.timezone.utc)
                    cr = self.oc.json("-n", self.a.namespace_central, "get", "securitypolicy", doc["metadata"]["name"], "--show-managed-fields")
                    if not cr:
                        continue
                    marcos = [c.get("lastTransitionTime") for c in (cr.get("status") or {}).get("conditions") or []
                              if c.get("type") == "AcceptedByCentral" and c.get("status") == "True"]
                    marcos += [m.get("time") for m in cr["metadata"].get("managedFields") or []]
                    aceita = next((parse_ts(m) for m in marcos if m), None)
                    if aceita and aceita >= commit:
                        dias.append((aceita - commit).total_seconds() / 86400)
        if not dias:
            return self.nd("EST-02", "nenhuma SecurityPolicy customizada do Git aceita no Central (ou oc sem acesso)")
        m = sum(dias) / len(dias)
        exib = f"{m*1440:.0f} min" if m < 1 / 12 else f"{m*24:.1f} h" if m < 1 else None
        self.kpi("EST-02", m, f"commit → aceita no Central, média de {len(dias)} políticas", exibir=exib)

    def manuais(self):
        for kid, v in self.extras.items():
            if kid in CATALOGO:
                try:
                    self.kpi(kid, float(v), "informado", origem="manual")
                except ValueError:
                    self.kpis[kid] = {"valor": None, "exibir": v, "unidade": CATALOGO[kid][5], "detalhe": "informado", "origem": "manual"}
        for kid, c in CATALOGO.items():
            if kid not in self.kpis:
                self.nd(kid, f"manual ({c[2]}): --valor {kid}=N")

    def resultado(self):
        cats = {}
        for p in self.politicas:
            for c in p["categorias"] or ["(sem categoria)"]:
                g = cats.setdefault(c, {"politicas": 0, "bloqueio": 0, "violacoes_janela": 0, "ativas_agora": 0})
                g["politicas"] += 1
                g["bloqueio"] += p["modo"] == "bloqueio"
                g["violacoes_janela"] += p["violacoes"]["janela"]
                g["ativas_agora"] += p["violacoes"]["ativas_agora"]
        try:
            versao = self.central.get("/v1/metadata").get("version")
        except CentralErro:
            versao = None
        pol = self.politicas
        return {
            "versao_formato": 2, "cliente": self.a.cliente, "momento": self.a.momento, "rotulo": self.a.rotulo,
            "coletado_em": agora().isoformat(timespec="seconds"), "janela_dias": self.janela,
            "central": self.central.base, "versao_acs": versao, "filtro": self.a.filtro,
            "ns_producao": self.ns_prod, "excluir_ns": self.a.excluir_ns, "valores_informados": self.extras,
            "resumo": {
                "customizadas": len(pol), "ativas": sum(p["habilitada"] for p in pol),
                "bloqueio": sum(p["modo"] == "bloqueio" and p["habilitada"] for p in pol),
                "no_git": sum(p["declarativa"] for p in pol),
                "com_violacao": sum(p["violacoes"]["ativas_agora"] > 0 for p in pol),
                "violacoes_janela": len(self.janela_alertas),
                "violacoes_ativas": sum(a.get("state") == "ACTIVE" for a in self.alertas),
            },
            "categorias": cats, "politicas": pol, "kpis": self.kpis, "avisos": self.avisos,
        }


# ── Formatação e comparação ─────────────────────────────────────────────────
def fmt(v, un):
    if v is None:
        return "n/d"
    if un == "%":
        return f"{v:.1f}%"
    if un in ("dias", "h", "h/mês", "FTE"):
        return f"{v:.1f} {un}"
    if un == "R$/ano":
        return f"R$ {v:,.0f}/ano".replace(",", ".")
    if un.startswith("nº/"):
        return f"{v:.0f}/mês" if float(v).is_integer() else f"{v:.1f}/mês"
    return f"{v:.0f}" if float(v).is_integer() else f"{v:.1f}"


def variacao(kid, a, b):
    if not a or not b or a["valor"] is None or b["valor"] is None:
        return ""
    d = b["valor"] - a["valor"]
    if CATALOGO[kid][5] == "%":
        return f"{d:+.1f} p.p."
    return f"{d:+.1f}" + (f" ({100*d/abs(a['valor']):+.0f}%)" if a["valor"] else "")


def status(kid, a, b):
    if b is None:
        return "linha de base" if a and a["valor"] is not None else "a coletar"
    if not a or a["valor"] is None or b["valor"] is None:
        return "sem comparação"
    if abs(b["valor"] - a["valor"]) < 1e-9:
        return "estável"
    return "melhorou" if (b["valor"] > a["valor"]) == (CATALOGO[kid][4] == "↑") else "piorou"


# ── Persistência ────────────────────────────────────────────────────────────
def salvar(a, res):
    pasta = os.path.join(dir_saida(a), f"momento-{res['momento']}_{res['coletado_em'][:10]}")
    os.makedirs(pasta, exist_ok=True)
    with open(os.path.join(pasta, "snapshot.json"), "w", encoding="utf-8") as f:
        json.dump(res, f, ensure_ascii=False, indent=2)
    with open(os.path.join(pasta, "kpis.csv"), "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow(["data", "momento", "business_objective", "kpi", "nome", "como_calcular", "valor", "exibir", "unidade", "origem", "detalhe"])
        for kid, k in res["kpis"].items():
            c = CATALOGO[kid]
            w.writerow([res["coletado_em"][:10], res["momento"], BO[kid[:3]][0], kid, c[0], c[1], k["valor"], k["exibir"], k["unidade"], k["origem"], k["detalhe"]])
    with open(os.path.join(pasta, "politicas.csv"), "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow(["politica", "categorias", "habilitada", "origem", "severidade", "estagios", "modo", "acoes", "kpis",
                    "ativas_agora", "violacoes_janela", "barradas", "resolvidas", "deploy", "runtime"])
        for p in res["politicas"]:
            v = p["violacoes"]
            w.writerow([p["nome"], "; ".join(p["categorias"]), p["habilitada"], p["origem"], p["severidade"], " ".join(p["estagios"]),
                        p["modo"], " ".join(p["acoes"]), " ".join(p["kpis"]), v["ativas_agora"], v["janela"], v["barradas"],
                        v["resolvidas"], v["deploy"], v["runtime"]])
    return pasta


def carregar_momentos(a):
    snaps = {}
    for f in glob.glob(os.path.join(dir_saida(a), "momento-*", "snapshot.json")):
        with open(f, encoding="utf-8") as fh:
            s = json.load(fh)
        m = int(s["momento"])
        if m not in snaps or s["coletado_em"] > snaps[m]["coletado_em"]:
            snaps[m] = s
    return snaps


def par(snaps, de=None, para=None):
    de = 0 if de is None else de
    m0 = snaps.get(de)
    depois = [m for m in snaps if m > de]
    m1 = snaps.get(para) if para is not None else (snaps[max(depois)] if depois else None)
    return m0, m1


# ── Terminal ────────────────────────────────────────────────────────────────
def L(s, n):
    s = str(s)
    return s[: n - 1] + "…" if len(s) > n else s + " " * (n - len(s))


def imprimir_politicas(pols):
    print()
    print(L("Política customizada", 50), L("Categorias", 28), L("Ativa", 6), L("Origem", 18), L("Modo", 9),
          L("Ativas", 7), L("Janela", 7), "KPIs")
    print("-" * 160)
    for p in pols:
        v = p.get("violacoes") or {}
        print(L(p["nome"], 50), L(", ".join(p["categorias"]) or "—", 28), L("sim" if p["habilitada"] else "não", 6),
              L(p["origem"], 18), L(p["modo"], 9), L(v.get("ativas_agora", "-"), 7), L(v.get("janela", "-"), 7), " ".join(p["kpis"]))
    print()


def imprimir_kpis(res):
    r = res["resumo"]
    print(f"\n{res['cliente']} · momento {res['momento']} · {res['coletado_em']} · janela {res['janela_dias']}d · ACS {res.get('versao_acs') or '?'}")
    print(f"Políticas customizadas: {r['customizadas']} (ativas {r['ativas']}, em bloqueio {r['bloqueio']}, no Git {r['no_git']}, "
          f"com violação ativa {r['com_violacao']}) · violações na janela {r['violacoes_janela']} · ativas {r['violacoes_ativas']}")
    for sig, (nome, _) in BO.items():
        print(f"\n{nome}")
        print(L("KPI", 8), L("Nome", 40), L("Valor", 13), L("Origem", 7), "Como calcular → detalhe")
        for kid in (k for k in CATALOGO if k.startswith(sig)):
            k = res["kpis"][kid]
            print(L(kid + ("*" if kid in JORNADA else ""), 8), L(CATALOGO[kid][0], 40), L(k["exibir"], 13), L(k["origem"], 7),
                  f"{CATALOGO[kid][1]} → {k['detalhe']}")
    print("\n* KPI da Jornada de Fundação")


def imprimir_comparacao(m0, m1):
    print(f"\n{m0['cliente']} · momento {m0['momento']} ({m0['coletado_em'][:10]}) × momento {m1['momento']} ({m1['coletado_em'][:10]})")
    for sig, (nome, _) in BO.items():
        print(f"\n{nome}")
        print(L("KPI", 8), L("Nome", 40), L(f"M{m0['momento']}", 13), L(f"M{m1['momento']}", 13), L("Variação", 18), "Status")
        for kid in (k for k in CATALOGO if k.startswith(sig)):
            a, b = m0["kpis"].get(kid), m1["kpis"].get(kid)
            print(L(kid + ("*" if kid in JORNADA else ""), 8), L(CATALOGO[kid][0], 40), L(a["exibir"], 13), L(b["exibir"], 13),
                  L(variacao(kid, a, b), 18), status(kid, a, b))
    r0, r1 = m0["resumo"], m1["resumo"]
    print(f"\nPolíticas customizadas: {r0['customizadas']} → {r1['customizadas']} · em bloqueio {r0['bloqueio']} → {r1['bloqueio']} · "
          f"no Git {r0['no_git']} → {r1['no_git']} · violações ativas {r0['violacoes_ativas']} → {r1['violacoes_ativas']}")
    if m0.get("filtro") != m1.get("filtro") or m0.get("ns_producao") != m1.get("ns_producao") or m0["janela_dias"] != m1["janela_dias"]:
        aviso("os dois momentos usaram filtro, ns de produção ou janela diferentes: a comparação não é direta")
    print()


# ── Jornada de Fundação (MD + HTML) ─────────────────────────────────────────
def gerar_jornada(a, de=None, para=None):
    m0, m1 = par(carregar_momentos(a), de, para)
    if not m0:
        erro("nenhum momento 0 gravado: rode 'medir --momento 0' primeiro")
    pasta = dir_saida(a)
    md, htm = os.path.join(pasta, "jornada-fundacao.md"), os.path.join(pasta, "jornada-fundacao.html")
    with open(md, "w", encoding="utf-8") as f:
        f.write(render_md(m0, m1))
    with open(htm, "w", encoding="utf-8") as f:
        f.write(render_html(m0, m1))
    return md, htm


def info(s):
    return None if not s else f"momento {s['momento']} · {s['coletado_em'][:10]}" + (f" · {s['rotulo']}" if s.get("rotulo") else "")


def linha(kid, m0, m1):
    a, b = m0["kpis"].get(kid), (m1 or {}).get("kpis", {}).get(kid)
    c = CATALOGO[kid]
    return {"id": kid, "nome": c[0], "calc": c[1], "fonte": c[2], "dir": c[4], "coleta": c[6],
            "caps": [(x, CAPACIDADES[x]) for x in c[3].split()], "bo": BO[kid[:3]][0],
            "base": a["exibir"] if a and a["origem"] != "n/d" else "", "det": a["detalhe"] if a else "",
            "atual": b["exibir"] if b and b["origem"] != "n/d" else "", "var": variacao(kid, a, b), "st": status(kid, a, b)}


def render_md(m0, m1):
    o = io.StringIO()
    w = o.write
    r = m0["resumo"]
    w(f"# Jornada de Fundação · Scorecard ACS — {m0['cliente']}\n\n")
    w(f"- **Linha de base:** {info(m0)}\n- **Atual:** {info(m1) or 'a coletar (momento 1)'}\n")
    w(f"- **Escopo:** {r['customizadas']} políticas customizadas" + (f" (filtro `{m0['filtro']}`)" if m0.get("filtro") else "")
      + f" · janela {m0['janela_dias']} dias · produção: `{m0.get('ns_producao') or '—'}`\n")
    w("- Metas e responsáveis: preencher com o cliente no workshop de metas.\n\n## KPIs da Jornada\n\n")
    w("| ID | KPI | Capacidade | Business Objective | Linha de base | Meta 6 meses | Meta 12 meses | Atual | Variação | Responsável |\n")
    w("|---|---|---|---|---|---|---|---|---|---|\n")
    for kid in JORNADA:
        l = linha(kid, m0, m1)
        w(f"| {kid} | **{l['nome']}** {l['dir']} | {'<br>'.join(f'{c} {n}' for c, n in l['caps'])} | {l['bo']} | "
          f"{l['base'] or '—'} | | | {l['atual'] or '—'} | {l['var'] or '—'} | |\n")
    for sig, (nome, perg) in BO.items():
        w(f"\n## {nome}\n\n*{perg}*\n\n| ID | KPI | Como calcular | Linha de base | Atual | Status | Detalhe da medição |\n|---|---|---|---|---|---|---|\n")
        for kid in (k for k in CATALOGO if k.startswith(sig)):
            l = linha(kid, m0, m1)
            w(f"| {kid} | {l['nome']} {l['dir']} | {l['calc']} | {l['base'] or '—'} | {l['atual'] or '—'} | {l['st']} | {l['det']} |\n")
    w("\n## Políticas customizadas (linha de base)\n\n| Política | Categorias | Ativa | Origem | Modo | Violações ativas | Na janela | KPIs |\n|---|---|---|---|---|---|---|---|\n")
    for p in m0["politicas"]:
        v = p["violacoes"]
        w(f"| {p['nome']} | {', '.join(p['categorias']) or '—'} | {'sim' if p['habilitada'] else 'não'} | {p['origem']} | {p['modo']} | "
          f"{v['ativas_agora']} | {v['janela']} | {' '.join(p['kpis'])} |\n")
    if m0.get("avisos"):
        w("\n**Avisos da coleta:**\n\n" + "".join(f"- {x}\n" for x in m0["avisos"]))
    return o.getvalue()


CSS = """
:root{--red:#ee0000;--ink:#151515;--mut:#6a6e73;--line:#d2d2d2;--soft:#f5f5f5;--ok:#3e8635;--bad:#c9190b}
*{box-sizing:border-box}body{font:14px/1.45 "Red Hat Text",system-ui,sans-serif;color:var(--ink);margin:0}
main{max-width:1280px;margin:0 auto;padding:32px 28px 64px}header{border-left:6px solid var(--red);padding:4px 0 4px 16px;margin-bottom:24px}
h1{font:600 26px/1.2 "Red Hat Display",system-ui,sans-serif;margin:0 0 4px}h2{font:600 19px "Red Hat Display",system-ui,sans-serif;margin:36px 0 4px}
.q{color:var(--mut);margin:0 0 12px}.sub{color:var(--mut)}.meta{display:flex;gap:12px;flex-wrap:wrap;margin-top:16px}
.card{background:var(--soft);border-radius:6px;padding:10px 14px}.card b{display:block;font-size:12px;color:var(--mut);font-weight:500;text-transform:uppercase;letter-spacing:.04em}
table{width:100%;border-collapse:collapse;font-size:13px;margin-top:8px}th{background:var(--soft);text-align:left;font-weight:600;padding:8px;border-bottom:2px solid var(--line);vertical-align:bottom}
td{padding:8px;border-bottom:1px solid var(--line);vertical-align:top}td.n{font-variant-numeric:tabular-nums;white-space:nowrap}td:nth-child(2){min-width:180px}
.fill{background:repeating-linear-gradient(45deg,#fafafa,#fafafa 6px,#f0f0f0 6px,#f0f0f0 12px)}
.id{font-weight:600;white-space:nowrap}.cap{display:block;font-size:12px;color:var(--mut)}.cap b{color:var(--ink)}
.chip{display:inline-block;border-radius:10px;padding:1px 8px;font-size:12px;white-space:nowrap;background:var(--soft);color:var(--mut)}
.chip.ok{background:#f3faf2;color:var(--ok)}.chip.bad{background:#faeae8;color:var(--bad)}.chip.base{background:#e7f1fa;color:#004080}
.s{font-size:12px;color:var(--mut)}ul.av{color:#795600}footer{margin-top:40px;color:var(--mut);font-size:12px}
@media print{main{padding:0}tr{break-inside:avoid}}
"""


def chip(st):
    c = {"melhorou": "ok", "piorou": "bad", "linha de base": "base"}.get(st, "")
    return f'<span class="chip {c}">{html.escape(st)}</span>'


def render_html(m0, m1):
    e = html.escape
    r = m0["resumo"]

    def v(x):
        return f'<td class="n">{e(x)}</td>' if x else '<td class="n">—</td>'
    jor = "".join(
        f'<tr><td class="id">{l["id"]}</td><td><b>{e(l["nome"])}</b> <span class="s">{l["dir"]}</span><span class="cap">{e(l["calc"])}</span></td>'
        f'<td>{"".join(f"<span class=cap><b>{c}</b> {e(n)}</span>" for c, n in l["caps"])}</td><td>{e(l["bo"])}</td>'
        f'{v(l["base"])}<td class="fill"></td><td class="fill"></td>{v(l["atual"])}{v(l["var"])}<td class="fill"></td></tr>'
        for l in (linha(k, m0, m1) for k in JORNADA))
    secoes = ""
    for sig, (nome, perg) in BO.items():
        rows = "".join(
            f'<tr><td class="id">{l["id"]}</td><td><b>{e(l["nome"])}</b> <span class="s">{l["dir"]}</span>'
            f'<span class="cap">{"coleta automática" if l["coleta"] == "auto" else "coleta manual"} · {e(l["fonte"])}</span></td>'
            f'<td>{e(l["calc"])}</td>{v(l["base"])}{v(l["atual"])}<td>{chip(l["st"])}</td><td class="s">{e(l["det"])}</td></tr>'
            for l in (linha(k, m0, m1) for k in CATALOGO if k.startswith(sig)))
        secoes += (f'<h2>{e(nome)}</h2><p class="q">{e(perg)}</p><table><thead><tr><th>ID</th><th>KPI</th><th>Como calcular</th>'
                   f'<th>Linha de base</th><th>Atual</th><th>Status</th><th>Detalhe da medição</th></tr></thead><tbody>{rows}</tbody></table>')
    cats = "".join(f'<tr><td>{e(c)}</td><td class="n">{g["politicas"]}</td><td class="n">{g["bloqueio"]}</td>'
                   f'<td class="n">{g["ativas_agora"]}</td><td class="n">{g["violacoes_janela"]}</td></tr>'
                   for c, g in sorted(m0["categorias"].items()))
    pols = "".join(
        f'<tr><td><b>{e(p["nome"])}</b><span class="cap">{e(", ".join(p["categorias"]))}</span></td><td>{"sim" if p["habilitada"] else "não"}</td>'
        f'<td>{e(p["origem"])}</td><td>{e(p["modo"])}<span class="cap">{e(" ".join(p["acoes"]))}</span></td><td>{e(" ".join(p["estagios"]))}</td>'
        f'<td class="n">{p["violacoes"]["ativas_agora"]}</td><td class="n">{p["violacoes"]["janela"]}</td><td class="n">{p["violacoes"]["barradas"]}</td>'
        f'<td>{e(" ".join(p["kpis"]))}</td></tr>' for p in m0["politicas"])
    av = ("<h2>Avisos da coleta</h2><ul class='av'>" + "".join(f"<li>{e(x)}</li>" for x in m0["avisos"]) + "</ul>") if m0.get("avisos") else ""
    escopo = f'{r["customizadas"]} customizadas' + (f' · filtro {m0["filtro"]}' if m0.get("filtro") else "")
    return f"""<!DOCTYPE html>
<html lang="pt-BR"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Jornada de Fundação · Scorecard ACS — {e(m0['cliente'])}</title><style>{CSS}</style></head><body><main>
<header><h1>Jornada de Fundação · Scorecard ACS</h1><div class="sub">{e(m0['cliente'])} · gerado em {agora().strftime('%d/%m/%Y %H:%M')} UTC</div>
<div class="meta"><div class="card"><b>Linha de base</b>{e(info(m0))}</div><div class="card"><b>Atual</b>{e(info(m1) or 'a coletar (momento 1)')}</div>
<div class="card"><b>Políticas no escopo</b>{e(escopo)}</div><div class="card"><b>Janela</b>{m0['janela_dias']} dias</div>
<div class="card"><b>Violações ativas</b>{r['violacoes_ativas']} em {r['com_violacao']} políticas</div></div></header>
<p class="s">Para começar, 8 KPIs: pelo menos um por Business Objective, quase todos extraídos do próprio ACS. As células hachuradas são para preencher com o cliente.</p>
<h2>KPIs da Jornada</h2><table><thead><tr><th>ID</th><th>KPI</th><th>Capacidade</th><th>Business Objective</th><th>Linha de base</th><th>Meta 6 meses</th>
<th>Meta 12 meses</th><th>Atual</th><th>Variação</th><th>Responsável</th></tr></thead><tbody>{jor}</tbody></table>
{secoes}
<h2>Taxonomia: políticas customizadas por categoria</h2><table><thead><tr><th>Categoria</th><th>Políticas</th><th>Em bloqueio</th><th>Violações ativas</th><th>Violações na janela</th></tr></thead><tbody>{cats}</tbody></table>
<h2>Políticas customizadas (linha de base)</h2><table><thead><tr><th>Política</th><th>Ativa</th><th>Origem</th><th>Modo</th><th>Estágios</th><th>Ativas</th><th>Na janela</th><th>Barradas</th><th>KPIs</th></tr></thead><tbody>{pols}</tbody></table>
{av}<footer>Scorecard ACS (alpha) · KPIs e fórmulas do catálogo do Scorecard ACS · gerado por seguranca/scorecard/medir-scorecard.py</footer>
</main></body></html>
"""


# ── CLI ─────────────────────────────────────────────────────────────────────
def main():
    ap = argparse.ArgumentParser(description="Scorecard ACS · políticas customizadas → KPIs por momento e Jornada de Fundação")
    sub = ap.add_subparsers(dest="cmd", required=True)
    pp = sub.add_parser("politicas", help="lista as políticas customizadas e os KPIs que cada uma alimenta")
    pm = sub.add_parser("medir", help="mede os KPIs e grava o momento")
    pc = sub.add_parser("comparar", help="compara o momento 0 com um posterior")
    pj = sub.add_parser("jornada", help="regera a Jornada de Fundação (MD + HTML)")
    for p in (pp, pm):
        p.add_argument("--filtro", help="regex no nome para recortar a taxonomia do cliente (ex.: '^BNB-'); padrão: todas as customizadas")
    for p in (pm, pc, pj):
        p.add_argument("--cliente", required=True)
        p.add_argument("--saida", help="diretório base das medições (padrão: medicoes/ ao lado do script)")
    for p in (pc, pj):
        p.add_argument("--de", type=int)
        p.add_argument("--para", type=int)
    pm.add_argument("--momento", type=int, required=True, help="0 = linha de base; 1, 2… = acompanhamento")
    pm.add_argument("--rotulo", help="ex.: 'linha de base', '30 dias'")
    pm.add_argument("--janela", type=int, default=30, help="dias de violações considerados (padrão 30)")
    pm.add_argument("--ns-producao", default="", help="regex do ACS para namespaces de produção (RSK-04, RSK-07)")
    pm.add_argument("--excluir-ns", default=EXCLUIR_NS_PADRAO, help="regex de namespaces de plataforma fora da conta ('' = nenhum)")
    pm.add_argument("--perfis-compliance", default="", help="perfis do RSK-08, separados por vírgula (ex.: pci-dss,cis)")
    pm.add_argument("--politicas-dir", help="diretório com SecurityPolicy CRs no Git (EST-02)")
    pm.add_argument("--namespace-central", default="rhacs-operator")
    pm.add_argument("--valor", action="append", default=[], metavar="CHAVE=N",
                    help="valor manual (repetível): EFC-03=40, REC-01=12, build_reprovados=7, build_violacoes=20, total_clusters=12")
    a = ap.parse_args()

    if a.cmd == "politicas":
        c = Central()
        c.checar()
        pols, todas = varrer_politicas(c, a.filtro)
        imprimir_politicas(pols)
        print(f"{len(pols)} customizadas de {len(todas)} políticas no Central.")
        return

    if a.cmd == "medir":
        extras = {}
        for kv in a.valor:
            k, s, v = kv.partition("=")
            if not s or (k.strip() not in CATALOGO and k.strip() not in EXTRAS_CI):
                erro(f"--valor inválido '{kv}': use KPI=N ({', '.join(k for k, c in CATALOGO.items() if c[6] == 'manual')}) "
                     f"ou {', '.join(EXTRAS_CI)}")
            extras[k.strip()] = v.strip()
        c = Central()
        c.checar()
        res = Medicao(a, c, OC(), extras).executar()
        pasta = salvar(a, res)
        imprimir_kpis(res)
        imprimir_politicas(res["politicas"])
        md, htm = gerar_jornada(a)
        print(f"Momento {a.momento} gravado em {pasta}\nJornada de Fundação: {htm}\n                     {md}")
        return

    snaps = carregar_momentos(a)
    if a.cmd == "comparar":
        m0, m1 = par(snaps, a.de, a.para)
        if not m0 or not m1:
            erro(f"preciso de dois momentos gravados; encontrei: {sorted(snaps) or 'nenhum'}")
        imprimir_comparacao(m0, m1)
        md, htm = gerar_jornada(a, a.de, a.para)
        print(f"Jornada atualizada: {htm}")
    else:
        md, htm = gerar_jornada(a, a.de, a.para)
        print(f"Jornada de Fundação: {htm}\n                     {md}")


if __name__ == "__main__":
    main()
