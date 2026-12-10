# Roteiro da demo — Red Hat GitOps (45 min + 15 min de perguntas)

> Versão em português do [`guion-demo.md`](guion-demo.md), para uso futuro. Os comandos são os mesmos;
> os nomes de arquivos, branches e recursos do lab continuam em espanhol.

**Mensagem central:** o desenvolvedor só faz commit; a plataforma testa, constrói, publica e
implanta, e toda mudança fica no Git.

| Bloco | Tempo | Slides |
|---|---|---|
| Abertura e agenda | 0:00 – 2:00 | 1–2 |
| Metodologia: multirepo, fluxo, repos, Helm, ACM | 2:00 – 13:30 | 3–8 |
| Plataforma: secrets, pipeline, promoção | 13:30 – 18:00 | 9–11 |
| **Demo ao vivo** | **18:00 – 43:00** | 12 |
| Encerramento | 43:00 – 45:00 | 13–14 |
| Perguntas | 45:00 – 60:00 | 14 |

> A versão longa, para os alunos repetirem o lab passo a passo, está em [`guion-lab.md`](guion-lab.md) (em espanhol).

---

## Antes da apresentação (D-1, checklist)

Toda a preparação está na **Parte 0** do `guion-lab.md`. Para a demo, conferir:

- [ ] `crear-secrets.sh hub` e `crear-secrets.sh webhook` executados; webhook com entrega `200` no GitHub.
- [ ] Primeiro build feito: `pagamentos-api-dev` e `checkout-frontend-dev` **Synced/Healthy**.
- [ ] Cluster de prod com a label `puc-lab/entorno=prod`, `entornos/prod/config.yaml` ativo e
      `crear-secrets.sh prod <ctx>` executado; apps de prod geradas (com tag `sin-promocion`).
- [ ] Clone local do `pagamentos-api-app-gitops` na branch `lab`, terminal com fonte grande.
- [ ] Abas abertas: GitHub (3 repos), console OpenShift → Pipelines, Argo CD, frontend dev e prod.

```bash
oc get applications.argoproj.io -n openshift-gitops      # só "applications" resolve para o CRD do ACM
oc get route checkout-frontend -n puc-lab-dev -o jsonpath='https://{.spec.host}{"\n"}'
```

### Reset do `pagamentos-api` em prod (entre ensaios)

```bash
sed -i -E 's|^([[:space:]]+tag:).*|\1 "sin-promocion"|' values/pagamentos-api/values-prod.yaml
git commit -am "prod: retirar pagamentos-api (reset demo)" && git push origin lab
git push origin --delete promocion/pagamentos-api-<tag>      # se sobrou a branch do ensaio
oc --context <prod> delete deploy pagamentos-api -n puc-lab-prod   # o Argo CD recria sem os pods antigos
```

Por que apagar o Deployment: com uma tag inexistente, o rolling update mantém os pods
anteriores no ar (proteção normal). Recriado a partir do Git, fica só a versão sem imagem
e o frontend de prod volta a mostrar *Error de conexión*.

---

## Demo (25 min)

### 1 · Tour: repos e ApplicationSet (3 min)

- `pagamentos-api@lab`: `server.js`, `test/`, `Dockerfile`, `chart/`.
- `gitops-infra@lab`: `values/pagamentos-api/values-dev.yaml` (a tag) e `argocd/appset-aplicaciones.yaml`.
- Argo CD: as Applications `<app>-dev` e `<app>-prod` geradas pelo ApplicationSet.

### 2 · Commit → pipeline → dev (8 min)

```bash
cd pagamentos-api-app-gitops && git pull
sed -i "s/Pago procesado con éxito/Pago aprobado - ¡Hola PUC Chile!/" server.js
git commit -am "feat: mensaje para PUC" && git push origin lab
```

Acompanhar o pipeline (escolha uma opção):

- **Console (recomendado para a plateia):** [console do hub](https://console-openshift-console.apps.aro.cluster.p5ls7.canadacentral.aroapp-hcp.io) →
  **Pipelines → Pipelines**, projeto `puc-lab-cicd` → aba **PipelineRuns** → abrir o run novo
  `pagamentos-api-ci-…`. Aparece o grafo das tasks; clique em cada task para ver o log ao vivo.
- **Terminal:** `tkn pipelinerun logs -f --last -n puc-lab-cicd`

Mostrar em ordem: PipelineRun → imagem nova no Quay → commit do bot
`dev: pagamentos-api -> <sha>` no `gitops-infra` → Argo CD sincroniza (forçar *Refresh*) →
o frontend de dev (barra azul) mostra a mensagem e a versão `<sha>`.

> Sugestão: duas abas lado a lado, *PipelineRuns* no console e `pagamentos-api-dev` no Argo CD,
> para mostrar a passagem de CI para CD sem comandos.

> **Plano B** (se o webhook não chegar):
> `oc create -n puc-lab-cicd -f https://raw.githubusercontent.com/pecorawal/pagamentos-api-app-gitops/lab/ci/pipelinerun-manual.yaml`
> (ou no console: aba **PipelineRuns** → menu ⋮ do run `pagamentos-api-ci-manual-…` → **Rerun**; constrói a ponta da `lab`).

### 3 · Teste quebrado: nada é implantado (3 min, opcional se faltar tempo)

```bash
sed -i "s/estado: 'Aprobado'/estado: 'Rechazado'/" server.js
git commit -am "bug: estado incorrecto" && git push origin lab
```

O pipeline falha em `pruebas`: não há imagem, não há commit no GitOps, dev não muda.
Reverter sem esperar: `git revert --no-edit HEAD && git push origin lab`.

### 4 · Rotação do Secret sem restart (3 min)

```bash
oc get pods -n puc-lab-dev                       # anotar RESTARTS
./scripts/crear-secrets.sh rotar puc-lab-dev     # digitar um valor novo (sem eco)
```

Atualizar o frontend por ~1 min: a **impressão digital (huella)** muda e os pods são os mesmos.

### 5 · Drift e self-heal (2 min)

```bash
oc scale deploy/checkout-frontend -n puc-lab-dev --replicas=5
oc get deploy checkout-frontend -n puc-lab-dev -w
```

O Argo CD volta para 1 réplica: *o cluster não se administra à mão, administra-se o repositório*.

### 6 · Promoção para prod por PR (4 min)

Antes de começar: o frontend de prod (barra verde) mostra *Error de conexión*, porque o
`pagamentos-api` ainda não foi promovido (o `checkout-frontend` já foi promovido na preparação).

Iniciar a promoção (escolha uma opção):

- **Console:** **Pipelines → Pipelines** → `promocion-prod-pagamentos-api` → **Actions → Start** → **Start**
  (sem preencher nada: a app já vem fixada e a credencial é montada do Secret). Acompanhar o run no grafo; o log de `abrir-pull-request` mostra o link do PR.
- **Terminal:**
  ```bash
  tkn pipeline start promocion-prod-pagamentos-api -n puc-lab-cicd --use-param-defaults --showlog
  ```

Abrir o PR no `gitops-infra`: o diff é **uma linha** (a tag). Merge (*Create a merge commit*) →
Argo CD sincroniza o cluster de prod → o frontend de prod passa a mostrar o pagamento aprovado com
**a mesma versão** da API de dev.

### 7 · Rollback com git revert (2 min)

```bash
git -C gitops-infra pull && git -C gitops-infra revert --no-edit -m 1 <commit-do-merge> && git -C gitops-infra push origin lab
```

`-m 1` vale para PR com *merge commit*; se o PR foi feito com *squash*, tire o `-m 1`.
Prod volta para a versão anterior. O histórico do Git **é** o histórico de deploys.

---

## Depois da demo

Encerramento (slides 13–14) e perguntas. Se perguntarem sobre gestão externa de secrets ou sobre
segurança da imagem no pipeline, tratar como próximos passos (fora do escopo de hoje).
