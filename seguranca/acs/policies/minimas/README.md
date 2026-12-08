# ACS: políticas mínimas para Build, Deploy e Runtime

Um ponto de partida **seguro e de baixo atrito** para ligar políticas no Red Hat Advanced Cluster
Security (ACS) nas três fases do ciclo de vida, entregue como código (CR `SecurityPolicy`), com
rollout por fase, medição antes e depois e um roteiro para provar que funciona.

O escopo é **só o ACS**. A esteira conversa com ele por `roxctl` (ou pela API REST), que funciona
igual em qualquer CI (Jenkins, Tekton, GitLab CI, Azure DevOps…).

| Quero… | Vá para |
|---|---|
| Entender o catálogo e as regras | [abaixo](#o-catálogo-43-políticas) |
| Aplicar no cluster | [Como aplicar](#como-aplicar) |
| Medir antes e depois | [`kpis/`](kpis/README.md) |
| Demonstrar que funciona (build, deploy, runtime) | [`docs/guia-demonstracao.md`](docs/guia-demonstracao.md) |

Testado em ACS 5.0.1 / OpenShift 4.22 (cluster hub em ARO HCP).

## Onde o ACS atua em cada fase

| Fase | Ponto de controle | Quem avalia | O que o *Enforce* faz |
|---|---|---|---|
| **Build** | `roxctl image check` no pipeline | Central + Scanner | `roxctl` sai com código ≠ 0, e o pipeline falha |
| **Deploy** | Admission Controller (webhook) e `roxctl deployment check` no CD | Sensor / Admission Controller | Rejeita o `create`/`update` no API server; em objeto que já existe, escala para zero |
| **Runtime** | Collector (eBPF) e audit log do Kubernetes | Sensor / Collector | Mata o pod (políticas de processo); eventos de API só alertam |

> **Regra de ouro:** a mesma política vale para todos. A esteira não escolhe quais regras rodam: ela
> pergunta ao Central, que é a fonte única da verdade.

## Estrutura

```
seguranca/acs/policies/minimas/
├── politicas/
│   ├── catalogo.yaml          FONTE DA VERDADE: id, default clonada, modo-alvo, ajustes
│   ├── base/                  43 SecurityPolicy GERADOS a partir do catálogo (todos em Inform)
│   ├── fases/                 overlays kustomize do rollout (cumulativos)
│   │   ├── 1-inform/          semanas 1-2: tudo em Inform
│   │   ├── 2-enforce-build/   semana 3: + FAIL_BUILD em B1a, B2, B3, B4, B5
│   │   ├── 3-enforce-deploy/  semana 4+: + scale-to-zero/admission em D1-D5
│   │   ├── 4-enforce-runtime/ semana 5+: + kill pod em R1-R4
│   │   └── demo/              fase 4 inteira, mas com escopo só no namespace bm-demo
│   └── opcionais/             B6 (assinatura de imagem): depende de pré-requisito
├── scripts/
│   ├── gerar-politicas.py     regenera base/ a partir do catálogo e das defaults do ACS
│   └── desabilitar-originais.sh  desabilita no Central as defaults que foram clonadas
├── argocd/                    Application (e RBAC) para entregar por GitOps
├── kpis/                      acs-baseline-kpis.sh: KPIs antes/depois, por política
├── demo/                      manifestos da demonstração
└── docs/guia-demonstracao.md  roteiro passo a passo
```

## O catálogo: 43 políticas

Cada política é um **clone** de uma default do ACS, chamada `BM-<id> - <nome>`, na categoria
**`Baseline-Minimo`**. A exceção são B5 e B6, que são custom. Os labels `baseline-minimo/fase` e
`baseline-minimo/modo-alvo` em cada CR são o que os overlays usam para ligar o enforce.

### Build: imagem (gate no CI)

| ID | Clone de (default do ACS) | Por que importa | Modo-alvo |
|---|---|---|---|
| B1a | Fixable Severity at least Important, **ajustada para Critical** | CVE crítico com correção disponível: o risco mais barato de eliminar | **Enforce** |
| B1b | Fixable Severity at least Important | Mesmo, para Important | Inform |
| B2 | Log4Shell: log4j Remote Code Execution vulnerability | RCE explorado em massa | **Enforce** |
| B3 | Spring4Shell … and Spring Cloud Function vulnerabilities | Stack Java predominante | **Enforce** |
| B4 | Latest tag | Sem tag imutável não há rastreabilidade nem rollback | **Enforce** |
| B5 | *(custom)* Image Registry fora da lista aprovada | Proveniência mínima | **Enforce** |
| B6 | *(custom, opcional)* Image Signature Verified By | Só roda o que saiu da esteira | Inform → Enforce |
| B7 | 90-Day Image Age | Base desatualizada | Inform |
| B8a–d | Red Hat / Ubuntu / Alpine Package Manager in Image; Curl in Image | Ferramentas de pós-exploração | Inform |
| B9 | Required Image Label, **ajustada para `owner=.+`** | Dono para triagem | Inform |

### Deploy: configuração (Admission Controller)

| ID | Clone de | Por que importa | Modo-alvo |
|---|---|---|---|
| D1 | Privileged Container | Acesso ao nó | **Enforce** |
| D2 | Container with privilege escalation allowed | Virar root dentro do container | **Enforce** ⚠ |
| D3a–c | Docker CIS 5.9/5.20 (host network), 5.15 (host PID), 5.16 (host IPC) | Quebra do isolamento do pod | **Enforce** |
| D4a–b | Mounting Sensitive Host Directories; Mount Container Runtime Socket | Escape para o nó | **Enforce** |
| D5 | Environment Variable Contains Secret | Segredo em texto claro | **Enforce** |
| D6a–b | CAP_SYS_ADMIN capability added; Drop All Capabilities | Capabilities excessivas | Inform → Enforce |
| D7 | Docker CIS 4.1 (container como root) | Processo como root | Inform |
| D8 | Container using read-write root filesystem | Persistência de malware | Inform |
| D9 | No CPU request or memory limit specified | Vizinho barulhento | Inform |
| D10 | Pod Service Account Token Automatically Mounted | Token de API exposto | Inform |
| D11 | Deployments should have at least one ingress Network Policy | Movimento lateral | Inform |

> ⚠ **D2 é a de maior impacto.** O Kubernetes assume `allowPrivilegeEscalation: true` quando o campo
> é omitido. Com D2 em enforce, todo manifesto que não declara `allowPrivilegeEscalation: false` é
> barrado. Antes da fase 3, confira a contagem de D2 no relatório de KPIs e corrija os manifestos.

No OpenShift a SCC `restricted-v2` já impede boa parte de D1–D4. Mesmo assim, vale manter no ACS:
ele dá visibilidade multi-cluster, pega quem recebeu SCC privilegiada e falha **antes**, já na esteira
(`roxctl deployment check`).

### Runtime: comportamento (Collector e audit log)

| ID | Clone de | Por que importa | Modo-alvo |
|---|---|---|---|
| R1 | Shell Spawned by Java Application | Assinatura de RCE em app Java | **Enforce** (kill pod) |
| R2 | Cryptocurrency Mining Process Execution | Comprometimento | **Enforce** |
| R3a–c | Netcat Execution Detected; nmap Execution; Remote File Copy Binary Execution | Recon e exfiltração | **Enforce** |
| R4a–b | Process Targeting Cluster Kubelet Endpoint; iptables Execution | Ataque ao nó e à rede | **Enforce** |
| R5a–c | Red Hat / Ubuntu / Alpine Linux Package Manager Execution | Ninguém instala pacote em produção | Inform → Enforce |
| R6a–b | Kubernetes Actions: Exec into Pod; Port Forward to Pod | Acesso interativo é exceção | Inform (alerta) |
| R7a–b | OpenShift: Kubeadmin Secret Accessed; Central Admin Secret Accessed | Credenciais de alto privilégio | Inform (alerta crítico) |
| R8a–b | Unauthorized Process Execution; Unauthorized Network Flow | O desconhecido (process baseline) | Inform |

### Exclusões

Além das exclusões que a própria default já traz, todo clone exclui os namespaces de plataforma:
`openshift-*`, `openshift`, `kube-*`, `stackrox`, `rhacs-operator`, `open-cluster-management*`,
`multicluster-engine`, `hive` e `hypershift`. Cada exclusão tem nome e justificativa visíveis no
console. A exceção são R7a/R7b: o acesso a secrets **é** justamente na plataforma, então elas não
recebem essas exclusões. A lista fica em `EXCLUSOES_PLATAFORMA`, no `scripts/gerar-politicas.py`.

## Regras de implementação

1. **Clone, não edite** as defaults. Os clones ficam na categoria `Baseline-Minimo`, e a original é
   desabilitada (`scripts/desabilitar-originais.sh`). Upgrades do ACS não sobrescrevem os ajustes, e
   nada é contado em dobro. Algumas defaults já vêm com enforce: *Fixable Severity at least
   Important* quebra o build por padrão.
2. **Inform primeiro, Enforce depois.** O enforce é ligado por fase, trocando de overlay num commit.
3. **Escopo e exclusões explícitos**, com justificativa (ver acima).
4. **Enforcement por fase, nunca tudo de uma vez:** Build → Deploy em não-produção → Deploy em
   produção → Runtime seletivo.
5. **Exceção de CVE é processo, não desligar política.** Use *Vulnerability exception / deferral* do
   ACS (prazo e aprovador) em vez de desabilitar B1. O KPI VUL-09 conta as exceções aprovadas.
6. **Break-glass auditado.** A anotação `admission.stackrox.io/break-glass: "<ticket>"` libera um
   deploy emergencial: o Admission Controller deixa passar e o ACS não escala para zero. A default
   *Emergency Deployment Annotation* registra cada uso, e o KPI ENF-05 conta os usos. Revise
   semanalmente.
7. **Admission Controller bem configurado:** avaliando `create` **e** `update` (KPI PRT-02), com
   *fail-open* ou *fail-closed* decidido conscientemente. Ele não bloqueia `oc exec`; isso é coberto
   por R6.
8. **Esteira agnóstica:** um token de API com o papel *Continuous Integration* e o mesmo `roxctl` em
   qualquer CI.
9. **Notificação proporcional:** notifiers só nas políticas críticas.
10. **RBAC do ACS:** a equipe de segurança é dona das políticas, e os times de aplicação leem as
    violações do próprio escopo.
11. **Policy as code:** este diretório. Políticas declarativas ficam **só-leitura** no console do
    ACS, e mudar exige PR.
12. **O process baseline aprende antes de travar:** 1–2 semanas de tráfego real antes de *lock* e
    antes do enforce em R1/R8.

## Rollout

| Semana | Overlay | O que acontece | Critério para avançar |
|---|---|---|---|
| 0 | n/a | Revisar `catalogo.yaml` (registries de B5, label de B9), token de CI, notifiers. Coletar o KPI "antes" | Catálogo revisado pela segurança |
| 1–2 | `1-inform` + `desabilitar-originais.sh` | Tudo alerta, nada bloqueia; `roxctl` no pipeline **sem** quebrar | Violações mapeadas por squad, com dono |
| 3 | `2-enforce-build` | Pipeline quebra em B1a, B2–B5 | < 5% de builds barrados por falso positivo |
| 4 | `3-enforce-deploy` (em não-produção) | Admission nega D1–D5 | Nenhum deploy legítimo barrado sem exceção |
| 5+ | `3-enforce-deploy` em produção, depois `4-enforce-runtime` | Kill pod em R1–R4 | Baselines estáveis, break-glass testado |

Para não-produção e produção em fases diferentes, use dois Centrals ou restrinja o `scope` do overlay
de enforce ao cluster de não-produção (o overlay `demo/` mostra como restringir).

## Como aplicar

Pré-requisitos: ACS 4.6+ (CR `SecurityPolicy`, `config.stackrox.io/v1alpha1`) e `oc` com permissão
no namespace onde roda o **Central** (`oc get central -A`). Aqui é `stackrox`; se for outro, troque
`namespace:` em `politicas/fases/1-inform/kustomization.yaml`.

```bash
# 1. Políticas em Inform
oc apply -k seguranca/acs/policies/minimas/politicas/fases/1-inform
oc get securitypolicy -n stackrox -l baseline-minimo/id \
  -o custom-columns=NOME:.spec.policyName,ACEITA:'.status.conditions[?(@.type=="AcceptedByCentral")].status'

# 2. Desabilitar as defaults clonadas (token Admin; confira com --dry-run antes)
export ROX_ENDPOINT=central-stackrox.apps.<cluster>:443 ROX_API_TOKEN=<token Admin>
./seguranca/acs/policies/minimas/scripts/desabilitar-originais.sh --dry-run
./seguranca/acs/policies/minimas/scripts/desabilitar-originais.sh

# 3. Avançar de fase (o mesmo comando com outro overlay)
oc apply -k seguranca/acs/policies/minimas/politicas/fases/2-enforce-build
```

**Por GitOps** (recomendado depois da validação): `oc apply -f seguranca/acs/policies/minimas/argocd/`. A
Application aponta para `politicas/fases/1-inform`, e avançar de fase é trocar o `path` num PR.

### Ajustar ou atualizar o catálogo

Não edite `politicas/base/` à mão. Edite `politicas/catalogo.yaml` e regenere:

```bash
# de um Central (token Analyst ou superior); pega as defaults da versão instalada
ROX_ENDPOINT=... ROX_API_TOKEN=... ./seguranca/acs/policies/minimas/scripts/gerar-politicas.py
git diff seguranca/acs/policies/minimas/politicas/base     # revise e abra o PR
```

Rode de novo a cada upgrade do ACS: as defaults mudam (critérios, exclusões, nomes). Se um nome de
`base:` deixar de existir, o script avisa e sai com erro.

### Desfazer

```bash
oc delete -k seguranca/acs/policies/minimas/politicas/fases/1-inform    # remove as 43 do Central
./seguranca/acs/policies/minimas/scripts/desabilitar-originais.sh --reabilitar
```

## Comandos de referência na esteira

```bash
export ROX_ENDPOINT=central-stackrox.apps.<cluster>:443
export ROX_API_TOKEN=<token com papel "Continuous Integration">

# BUILD: avalia a imagem já publicada. Sai com código ≠ 0 se violar política em enforce
roxctl image check --image <registry>/<app>:<tag> --categories Baseline-Minimo --output table

# BUILD: relatório de CVEs (evidência para auditoria)
roxctl image scan --image <registry>/<app>:<tag> --output sarif > scan.sarif

# DEPLOY: avalia o manifesto ANTES de aplicar
roxctl deployment check --file k8s/deployment.yaml --categories Baseline-Minimo --output table
```

O `roxctl` de build e de deploy **não grava violação no Central**. A prova do gate é o log do
pipeline. Guarde a saída (`--output json` ou `sarif`) como artefato do build.

## Primeira semana

- Comece pelo painel **Violations** filtrado por *Policy Category: Baseline-Minimo*: é a lista de
  trabalho.
- Rode `roxctl image check` uma vez em todas as imagens que já estão em produção, para ter o retrato
  inicial. O KPI BM-10 mostra quantos workloads o gate de build barraria hoje.
- Integre o registry interno no ACS (*Platform Configuration → Integrations*). Se só o cluster
  alcança o registry, use *delegated scanning*.
- B6 (assinatura) só depois que a esteira já assinar as imagens.
- Revise semanalmente: violações abertas, exceções vencendo, uso de break-glass (ENF-05).
