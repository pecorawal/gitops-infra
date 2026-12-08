# Guia de demonstração: as políticas mínimas funcionando em Build, Deploy e Runtime

Roteiro para mostrar, ao vivo, que cada fase do ACS faz o que promete. Cada passo traz o comando, o
resultado **esperado** (copiado de uma execução real em ACS 5.0.1) e onde ver a mesma coisa no
console do ACS.

Tempo: ~30 min. Tudo roda num namespace descartável, `bm-demo`.

| Parte | O que prova | Evidência |
|---|---|---|
| [0](#0-preparação) | Ambiente pronto | 43 políticas aceitas pelo Central |
| [1](#1-retrato-antes) | Retrato "antes" | `kpis.json` da coleta inicial |
| [2](#2-ligar-o-enforce-só-no-namespace-da-demo) | Enforce ligado com segurança | Overlay `demo` aplicado |
| [3](#3-build-o-pipeline-quebra) | **Build:** imagem ruim quebra o pipeline | `roxctl image check` com exit ≠ 0 |
| [4](#4-deploy-o-cluster-recusa) | **Deploy:** manifesto ruim não entra no cluster | Admission Controller nega; violação *Attempted* |
| [5](#5-runtime-o-acs-mata-o-pod) | **Runtime:** comportamento ruim mata o pod | Evento *StackRox enforcement*, pod recriado |
| [6](#6-inform--enforce-a-diferença) | Inform × Enforce | O mesmo manifesto entra em Inform |
| [7](#7-retrato-depois-e-comparativo) | Medição | `comparativo.md` |
| [8](#8-limpeza) | Ambiente de volta ao normal | |

---

## 0. Preparação

Na raiz do repositório, com `oc` logado no cluster do **Central** e com `roxctl` e `jq` instalados:

```bash
git switch devops   # as políticas mínimas ficam em seguranca/acs/policies/minimas

export ROX_ENDPOINT=$(oc get route central -n stackrox -o jsonpath='{.spec.host}'):443
# Token: ACS console → Platform Configuration → Integrations → API Token → Generate.
# Papel "Admin" para o passo 0 (desabilitar originais); "Analyst" basta para o resto.
export ROX_API_TOKEN=<token>
# Em laboratório com certificado autoassinado, acrescente --insecure-skip-tls-verify ao roxctl
# e -k aos scripts.
```

Aplique as políticas (se ainda não estiverem) e confirme que o Central aceitou as 43:

```bash
oc apply -k seguranca/acs/policies/minimas/politicas/fases/1-inform
oc get securitypolicy -n stackrox -l baseline-minimo/id -o json \
  | jq '[.items[] | select(.status.conditions[]? | .type=="AcceptedByCentral" and .status=="True")] | length'
# 43

./seguranca/acs/policies/minimas/scripts/desabilitar-originais.sh --dry-run   # quantas defaults serão desabilitadas
./seguranca/acs/policies/minimas/scripts/desabilitar-originais.sh             # evita violação em dobro
```

**No console:** *Platform Configuration → Policy Management*, filtro *Policy Category:
Baseline-Minimo*. As 43 aparecem com o cadeado de política declarativa (gerida por código, só
leitura).

## 1. Retrato "antes"

```bash
./seguranca/acs/policies/minimas/kpis/acs-baseline-kpis.sh -o kpi-antes
less kpi-antes/resumo.md
```

Repare em: **BM-06** (rollout de enforce em 0%), **ENF-01..05** zerados, **BM-07** (defaults
clonadas ainda habilitadas: deve ser 0 depois do passo 0) e a tabela por política, com as violações
de cada clone e da default original.

## 2. Ligar o enforce só no namespace da demo

O overlay `demo` liga **todo** o enforce (build, deploy e runtime), mas restringe o escopo das 43
políticas ao namespace `bm-demo`. Nada fora dele é bloqueado ou morto.

```bash
oc apply -f seguranca/acs/policies/minimas/demo/00-namespace.yaml
oc apply -k seguranca/acs/policies/minimas/politicas/fases/demo
```

> ⚠ **Exceção: o build.** O `roxctl image check` não tem namespace. Enquanto o overlay `demo`
> estiver aplicado, **qualquer** pipeline que consulte este Central quebra em B1a, B2–B5. Num Central
> compartilhado com esteiras reais, faça a parte 3 rápido e volte ao `1-inform` (parte 8).

Espere uns 15 s para o Central propagar a mudança ao Sensor e ao Admission Controller.

## 3. Build: o pipeline quebra

Este é o comando que a esteira roda (qualquer CI). O código de saída é o que reprova o build.

```bash
check() { roxctl image check --image "$1" --categories Baseline-Minimo -o table; echo "exit=$?"; }

check registry.access.redhat.com/ubi9/ubi-minimal:9.5             # controle: passa
check registry.access.redhat.com/ubi9/ubi:latest                   # B4
check docker.io/library/nginx:1.25                                 # B5 + B1a
check ghcr.io/christophetd/log4shell-vulnerable-app:latest         # B2, B3, B1a, B4, B5
```

| Imagem | Esperado | Por quê |
|---|---|---|
| `ubi-minimal:9.5` | `exit=0`, algumas linhas sem `X` | Viola só políticas em Inform (B7, B8a, B9…): avisa, não quebra |
| `ubi9/ubi:latest` | `exit=1`, **BM-B4 - Latest tag** com `X` | Tag mutável |
| `nginx:1.25` (docker.io) | `exit=1`, **BM-B5** e **BM-B1a** com `X` | Registry fora da lista aprovada e CVE Critical corrigível |
| `log4shell-vulnerable-app` | `exit=1`, **BM-B1a, B2, B3, B4, B5** | Log4Shell + Spring4Shell, tag latest, registry não aprovado |

A coluna **BREAKS BUILD** (`X`) separa o que quebra do que só avisa:

```text
|   BM-B4 - Latest tag              |   LOW    |      X       | ...
| BM-B8a - Red Hat Package Manager  |   LOW    |      -       | ...
ERROR:  failed policies found: 1 policies violated that are failing the check
```

A primeira consulta de uma imagem nova demora (o Scanner baixa e analisa). Se aparecer `image
enrichment error`, o `roxctl` tenta de novo sozinho.

**Shift-left do deploy** (o mesmo gate, sobre o YAML, antes de aplicar):

```bash
roxctl deployment check --file seguranca/acs/policies/minimas/demo/deploy/01-ok.yaml          --categories Baseline-Minimo -o table; echo "exit=$?"   # 0
roxctl deployment check --file seguranca/acs/policies/minimas/demo/deploy/02-privilegiado.yaml --categories Baseline-Minimo -o table; echo "exit=$?"   # 1: D1 e D2
```

> **No console não aparece nada da parte 3**, e isso é esperado: `roxctl ... check` avalia, mas não
> grava violação no Central. A evidência do gate de build é o log do pipeline. Guarde-o com
> `-o json` ou `-o sarif`.

## 4. Deploy: o cluster recusa

Agora sem pipeline: um `oc apply` direto, como faria quem tentasse contornar a esteira.

```bash
cd seguranca/acs/policies/minimas/demo/deploy
oc apply -f 01-ok.yaml              # created: o controle
oc apply -f 02-privilegiado.yaml    # NEGADO: BM-D1 Privileged Container (+ BM-D2)
oc apply -f 03-segredo-env.yaml     # NEGADO: BM-D5 Segredo em variavel de ambiente
oc apply -f 04-host-network.yaml    # NEGADO: BM-D3a Host network
oc apply -f 06-escalation.yaml      # NEGADO: BM-D2 Privilege escalation permitida
oc apply -f 05-latest.yaml          # created: B4 só tem enforce no BUILD; aqui gera só alerta
cd -
```

Saída de um bloqueio (o próprio API server devolve a explicação e a remediação):

```text
Error from server (Failed currently enforced policies from RHACS): error when creating "03-segredo-env.yaml":
admission webhook "policyeval.stackrox.io" denied the request:
The attempted operation violated one or more enforced policies, described below:

Policy: BM-D5 - Segredo em variavel de ambiente
- Remediation:
    ↳ Migrate your secrets from environment variables to orchestrator secrets ...
- Violations:
    - Environment variable 'DB_PASSWORD' is present in container 'app'

In case of emergency, add the annotation {"admission.stackrox.io/break-glass": "ticket-1234"} ...
```

Pontos para comentar:

- **02** também cita D2: container privilegiado implica escalation. **06** mostra que só *omitir*
  `allowPrivilegeEscalation: false` já é barrado. Essa é a política de maior impacto no rollout
  (veja a contagem de D2 no relatório "antes").
- O `Warning: would violate PodSecurity` que aparece antes é do próprio OpenShift (Pod Security
  Admission, que só avisa). Quem **nega** é o ACS.
- **05** entra: o enforce de B4 é no build. O deploy gera alerta, e o KPI BM-10 passa a contar
  esse workload.

**Break-glass:** o deploy emergencial passa, mas fica registrado.

```bash
oc apply -f seguranca/acs/policies/minimas/demo/deploy/07-break-glass.yaml   # created
oc get deploy app-break-glass -n bm-demo                            # 1/1: o ACS não escala para zero
```

**No console:**

- *Violations*, filtro *Violation State: Attempted*: cada `oc apply` negado, com a política e o
  usuário.
- *Violations*, policy **Emergency Deployment Annotation**: o `app-break-glass`, com o ticket
  `CHG-0000-demo`.

## 5. Runtime: o ACS mata o pod

O Collector vê cada processo que roda no container. Primeiro, políticas em **Inform** (só alertam):

```bash
oc exec -n bm-demo deploy/app-ok -- microdnf --version
# o comando roda; o ACS registra BM-R5a (gerenciador de pacotes) e BM-R6a (exec em pod)
```

Agora uma política em **enforce**: Netcat (R3a). A imagem da demo não tem `nc`, mas o ACS avalia
pelo **nome do processo**. Copiar um binário inofensivo com esse nome basta:

```bash
oc get pod -n bm-demo -l app=app-ok                       # anote o nome do pod
oc exec -n bm-demo deploy/app-ok -- sh -c 'cp /usr/bin/sleep /tmp/nc && /tmp/nc 60'
# command terminated with exit code 137      ← o pod foi morto no meio do comando
oc get pod -n bm-demo -l app=app-ok                       # outro nome: o ReplicaSet recriou
oc get events -n bm-demo --field-selector reason='StackRox enforcement'
# Warning  StackRox enforcement  deployment/app-ok  A pod (app-ok-…) violated StackRox policy "BM-R3a - Netcat" and was killed
```

Variações, pelo mesmo truque (todas testadas): `/tmp/nmap` (R3b), `/tmp/iptables` (R4b), `/tmp/xmrig` (R2). O R1
(shell iniciado por Java) precisa de uma aplicação Java de verdade.

**No console:**

- *Violations*, filtro *Lifecycle Stage: Runtime*: BM-R3a com *Enforcement: Kill Pod* e a árvore de
  processos (`sh` → `/tmp/nc`).
- *Risk → app-ok → Process Discovery*: os processos observados, que alimentam o process baseline
  (R8a).

## 6. Inform × Enforce: a diferença

O mesmo manifesto barrado na parte 4 **entra** quando a política está em Inform:

```bash
oc apply -k seguranca/acs/policies/minimas/politicas/fases/1-inform     # tudo de volta a Inform
sleep 15
oc apply -f seguranca/acs/policies/minimas/demo/deploy/03-segredo-env.yaml   # created (D5 só alerta)
```

E o `roxctl image check` da `ubi9/ubi:latest` (parte 3) volta a sair com `exit=0`.

Esse é o rollout: **observar** (Inform) até as violações terem dono, e então trocar de overlay
(`2-enforce-build` → `3-enforce-deploy` → `4-enforce-runtime`). Por GitOps, a troca é um PR que muda
o `path` da Application em `seguranca/acs/policies/minimas/argocd/10-application.yaml`.

## 7. Retrato "depois" e comparativo

```bash
./seguranca/acs/policies/minimas/kpis/acs-baseline-kpis.sh -o kpi-depois -c kpi-antes
less kpi-depois/comparativo.md
```

Os valores abaixo vieram de uma execução real com o overlay `demo` ainda aplicado. Coletando depois
da parte 6, BM-03..06 voltam a 0.

| KPI | Antes | Depois | Leitura |
|---|---:|---:|---|
| BM-03/04/05 Enforce em build/deploy/runtime | 0/0/0 | 5/8/7 | O enforce está ligado nas 20 políticas-alvo |
| BM-06 % do rollout concluído | 0% | 100% | |
| ENF-01 Deploys barrados (janela) | 0 | 10 | Inclui as tentativas da parte 4 (cada `apply` conta) |
| ENF-03 Pods mortos em runtime | 0 | 1 | Parte 5 |
| ENF-05 Deploys por break-glass | 0 | 1 | Parte 4, para revisão |
| BM-10 Workloads que o gate de build barraria | 0 | 1 | O `app-latest` |

A tabela **"As políticas mínimas: clone e default original"** do `resumo.md` mostra, política por
política, se está implantada, se está em enforce, quantas violações tem e se a default original ainda
está habilitada.

## 8. Limpeza

```bash
oc apply -k seguranca/acs/policies/minimas/politicas/fases/1-inform    # garante tudo em Inform (se pulou a parte 6)
oc delete namespace bm-demo
```

As violações do `bm-demo` passam a *Resolved* no Central quando os deployments somem. As tentativas
negadas (*Attempted*) ficam no histórico, e o ENF-02 continua contando.

---

### Se algo não acontecer como esperado

| Sintoma | Causa provável | Verificar |
|---|---|---|
| `oc apply` de 02–06 é aceito | Overlay `demo` não aplicado, ou o Admission Controller ainda não recebeu a política | `oc get securitypolicy -n stackrox bm-d1-privileged-container -o jsonpath='{.spec.enforcementActions}'`; espere 15–30 s |
| Nenhum deploy é negado, nunca | Admission Controller desligado ou sem enforce | KPI PRT-01/PRT-02; no ACS: *Platform Configuration → Clusters → (cluster) → Admission controller* |
| O pod não é morto na parte 5 | Collector não está rodando no nó | `oc get ds collector -n stackrox` |
| `roxctl image check` sai com 0 na `:latest` | Overlay ainda em `1-inform` | `oc get securitypolicy -n stackrox bm-b4-latest-tag -o jsonpath='{.spec.enforcementActions}'` |
| Violação aparece em dobro (clone e original) | As defaults não foram desabilitadas | `desabilitar-originais.sh`; o KPI BM-07 deve ser 0 |
| `AcceptedByCentral=False` numa política | Nome de default mudou (upgrade do ACS) ou critério inválido | `oc describe securitypolicy <nome> -n stackrox`; regenere com `gerar-politicas.py` |
