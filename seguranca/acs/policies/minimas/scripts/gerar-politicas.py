#!/usr/bin/env python3
"""
Gera politicas/base/*.yaml (CRs SecurityPolicy) a partir de politicas/catalogo.yaml.

Cada item com "base" é um CLONE da política default do ACS: o script lê a default
(da API do Central ou de um diretório com o JSON exportado), troca o nome para
"BM-<id> - <nome>", acrescenta a categoria Baseline-Minimo e as exclusões de
plataforma, aplica o "override" do catálogo e grava o CR. Itens com "custom" são
escritos direto do catálogo. Todas saem em modo Inform (enforcementActions vazio).

Uso:
  # direto do Central (token com papel Analyst ou superior)
  ROX_ENDPOINT=central-stackrox.apps.<cluster>:443 ROX_API_TOKEN=<token> \
    ./seguranca/acs/policies/minimas/scripts/gerar-politicas.py [-k]

  # de um diretório com as defaults exportadas (um JSON por política, de /v1/policies/<id>)
  ./seguranca/acs/policies/minimas/scripts/gerar-politicas.py --defaults /caminho/defaults

Requer python3 e PyYAML. Rode de novo a cada versão nova do ACS: as defaults mudam.
"""
import argparse
import json
import os
import re
import ssl
import sys
import urllib.request
from pathlib import Path

import yaml

RAIZ = Path(__file__).resolve().parent.parent
CATALOGO = RAIZ / "politicas" / "catalogo.yaml"
SAIDA = RAIZ / "politicas" / "base"
KPIS = RAIZ / "kpis" / "acs-baseline-kpis.sh"
CATEGORIA = "Baseline-Minimo"

# Namespaces de plataforma: fora do escopo de todas as políticas (regra 3 do documento).
# Cada exclusão tem nome, que aparece no console do ACS como justificativa.
EXCLUSOES_PLATAFORMA = [
    ("Plataforma: namespaces openshift-*", "openshift-.*"),
    ("Plataforma: namespace openshift", "openshift"),
    ("Plataforma: namespaces kube-*", "kube-.*"),
    ("Plataforma: ACS (stackrox)", "stackrox"),
    ("Plataforma: operador do ACS", "rhacs-operator"),
    ("Plataforma: ACM", "open-cluster-management.*"),
    ("Plataforma: multicluster engine", "multicluster-engine"),
    ("Plataforma: Hive", "hive"),
    ("Plataforma: HyperShift (ACM)", "hypershift"),
]

FASE = {"B": "build", "D": "deploy", "R": "runtime"}


def ler_defaults(args):
    defaults = {}
    if args.defaults:
        for f in Path(args.defaults).glob("*.json"):
            p = json.loads(f.read_text())
            defaults[p["name"]] = p
        return defaults
    endpoint = os.environ.get("ROX_ENDPOINT")
    token = os.environ.get("ROX_API_TOKEN")
    if not endpoint or not token:
        sys.exit("defina ROX_ENDPOINT e ROX_API_TOKEN, ou use --defaults DIR")
    base = endpoint if endpoint.startswith("http") else f"https://{endpoint}"
    ctx = ssl._create_unverified_context() if args.k else ssl.create_default_context()

    def get(path):
        req = urllib.request.Request(base + path, headers={"Authorization": f"Bearer {token}"})
        with urllib.request.urlopen(req, context=ctx, timeout=60) as r:
            return json.load(r)

    for p in get("/v1/policies")["policies"]:
        if p.get("isDefault"):
            defaults[p["name"]] = get(f"/v1/policies/{p['id']}")
    return defaults


def limpar(o):
    """Tira campos vazios/falsos que o CR não precisa (deixa o YAML legível)."""
    if isinstance(o, dict):
        return {k: limpar(v) for k, v in o.items() if v not in (None, "", [], {}, False) or k in ("sectionName",)}
    if isinstance(o, list):
        return [limpar(v) for v in o]
    return o


def exclusoes(default_excl, event_source):
    out = []
    for e in default_excl or []:
        dep = e.get("deployment") or {}
        scope = {k: v for k, v in (dep.get("scope") or {}).items() if k in ("namespace", "label") and v}
        item = {"name": e.get("name")}
        if dep.get("name") or scope:
            item["deployment"] = {k: v for k, v in (("name", dep.get("name")), ("scope", scope)) if v}
        if (e.get("image") or {}).get("name"):
            item["image"] = {"name": e["image"]["name"]}
        if len(item) > 1:
            out.append(item)
    # Eventos de audit log (acesso a secrets) não levam a exclusão de plataforma:
    # é justamente na plataforma que eles importam.
    if event_source != "AUDIT_LOG_EVENT":
        for nome, ns in EXCLUSOES_PLATAFORMA:
            out.append({"name": nome, "deployment": {"scope": {"namespace": ns}}})
    return out


def atualizar_kpis(catalogo):
    """Reescreve o catálogo embutido (jq) no script de KPIs, entre os marcadores."""
    ini = "# >>> GERADO por scripts/gerar-politicas.py a partir de politicas/catalogo.yaml\n"
    fim = "# <<< fim do bloco gerado\n"
    t = KPIS.read_text()
    a, b = t.index(ini) + len(ini), t.index(fim)
    linhas = []
    for i in catalogo:
        orig = json.dumps(i["base"]) if "base" in i else "null"
        # o programa jq está entre aspas simples no bash: apóstrofo vira \u0027
        linhas.append('  {id:"%s", fase:"%s", alvo:"%s", original:%s}' % (
            i["id"], FASE[i["id"][0]].upper(), i["modo_alvo"], orig.replace("'", "\\u0027")))
    KPIS.write_text(t[:a] + ",\n".join(linhas) + "\n" + t[b:])


def slug(s):
    return re.sub(r"[^a-z0-9]+", "-", s.lower()).strip("-")[:63].strip("-")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--defaults", help="diretório com o JSON das políticas default")
    ap.add_argument("-k", action="store_true", help="não valida o TLS do Central (laboratório)")
    args = ap.parse_args()

    catalogo = yaml.safe_load(CATALOGO.read_text())
    defaults = ler_defaults(args)
    SAIDA.mkdir(parents=True, exist_ok=True)
    for f in SAIDA.glob("bm-*.yaml"):
        f.unlink()

    arquivos, faltando = [], []
    for item in catalogo:
        pid, fase = item["id"], FASE[item["id"][0]]
        if "base" in item:
            d = defaults.get(item["base"])
            if not d:
                faltando.append(f"{pid}: '{item['base']}'")
                continue
            spec = {
                "description": d.get("description"),
                "rationale": d.get("rationale"),
                "remediation": d.get("remediation"),
                "categories": [CATEGORIA] + [c for c in d.get("categories", []) if c != CATEGORIA],
                "lifecycleStages": d.get("lifecycleStages"),
                "eventSource": d.get("eventSource") if d.get("eventSource") != "NOT_APPLICABLE" else None,
                "severity": d.get("severity"),
                "policySections": d.get("policySections"),
                "mitreAttackVectors": d.get("mitreAttackVectors"),
                "exclusions": exclusoes(d.get("exclusions"), d.get("eventSource")),
            }
            spec.update(item.get("override", {}))
            origem = f"clone de \"{item['base']}\" (default do ACS)"
        else:
            spec = dict(item["custom"])
            spec["categories"] = [CATEGORIA] + [c for c in spec.get("categories", []) if c != CATEGORIA]
            spec["exclusions"] = exclusoes([], spec.get("eventSource"))
            origem = "política custom"
        spec.pop("disabled", None)
        nome = f"BM-{pid} - {item['nome']}"
        cr = {
            "apiVersion": "config.stackrox.io/v1alpha1",
            "kind": "SecurityPolicy",
            "metadata": {
                "name": slug(f"bm-{pid}-{item['nome']}"),
                "labels": {
                    "baseline-minimo/id": pid.lower(),
                    "baseline-minimo/fase": fase,
                    "baseline-minimo/modo-alvo": item["modo_alvo"],
                },
            },
            "spec": {"policyName": nome, **limpar(spec), "enforcementActions": []},
        }
        arq = SAIDA / f"{cr['metadata']['name']}.yaml"
        cabec = (f"# {pid} · {fase.upper()} · modo-alvo: {item['modo_alvo']} · {origem}\n"
                 "# GERADO por scripts/gerar-politicas.py a partir de politicas/catalogo.yaml: não edite à mão.\n")
        arq.write_text(cabec + yaml.safe_dump(cr, sort_keys=False, allow_unicode=True, width=110))
        arquivos.append(arq.name)

    kust = {"apiVersion": "kustomize.config.k8s.io/v1beta1", "kind": "Kustomization",
            "resources": sorted(arquivos)}
    (SAIDA / "kustomization.yaml").write_text(
        "# GERADO por scripts/gerar-politicas.py. O namespace (onde roda o Central) é\n"
        "# definido nos overlays de politicas/fases/.\n" + yaml.safe_dump(kust, sort_keys=False))
    atualizar_kpis(catalogo)
    print(f"{len(arquivos)} políticas geradas em {SAIDA.relative_to(RAIZ.parent)}; catálogo atualizado em {KPIS.relative_to(RAIZ.parent)}")
    if faltando:
        print("NÃO ENCONTRADAS nesta versão do ACS (confira o nome em 'base'):", *faltando, sep="\n  ")
        sys.exit(1)


if __name__ == "__main__":
    main()
