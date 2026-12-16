# Bootstrap: por onde um ambiente começa

Tudo o que se aplica **à mão** está aqui, uma pasta por etapa e na ordem em que um ambiente sobe.
Depois que a raiz de uma etapa é aplicada, o resto vem do Git pelo Argo CD.

```
bootstrap/
├── 0-hub/                     transforma o cluster-raiz em hub
│   ├── 00-gitops-operator.yaml    instala o OpenShift GitOps
│   ├── 01-argocd-rbac.yaml        cluster-admin para o Argo CD
│   ├── 02-raiz-plataforma.yaml    raiz → plataforma/catalogo (ACM, ACS, Quay, Pipelines, ESO)
│   └── scripts/                   o que cria recurso fora do cluster (storage do Quay)
├── 1-clusters/                deploy de clusters: provisionar (Hive/ACM) e importar
│   ├── raiz/                      aplicado à mão
│   │   ├── 00-rbac-acm.yaml           RBAC do Argo CD sobre ACM/Hive (antes do root-main)
│   │   ├── root-main.yaml             raiz → 1-clusters/manifestos/ (branch main)
│   │   ├── root-clusters.yaml         alternativa ao root-main: use um OU outro
│   │   └── provision-standalone.yaml  Application avulsa, só para diagnóstico
│   └── manifestos/                lido pela raiz: GitOpsCluster, ApplicationSets, ClusterSets, Placements
└── 2-aplicacoes/              deploy de aplicações
    ├── root-apps.yaml             raiz → workloads/ (branch main)
    ├── root-devops.yaml           raiz da esteira → devops/gitops/argocd (branch devops)
    └── seguranca/                 políticas do ACS e app de demo (branch seguranca)
```

## Ordem

| Etapa | O que se aplica à mão | Guia |
|---|---|---|
| — | O cluster-raiz (ARO HCP), criado pelos scripts | [`devops/aro-hcp/`](../devops/aro-hcp/README.md) |
| 0 | `0-hub/00`, `01`, o script do Quay (se ligado) e `02` | [`plataforma/`](../plataforma/README.md) |
| 1 | `1-clusters/raiz/00-rbac-acm.yaml` e depois `root-main.yaml` | [`docs/main/`](../docs/main/00-visao-geral.md) |
| 2 | As raízes de `2-aplicacoes/` que o ambiente usa | [`devops/`](../devops/README.md), [`seguranca/`](../seguranca/README.md) |

```bash
# 0. hub
oc apply -f bootstrap/0-hub/00-gitops-operator.yaml
oc apply -f bootstrap/0-hub/01-argocd-rbac.yaml
oc apply -f bootstrap/0-hub/02-raiz-plataforma.yaml

# 1. clusters
oc apply -f bootstrap/1-clusters/raiz/00-rbac-acm.yaml
oc apply -f bootstrap/1-clusters/raiz/root-main.yaml

# 2. aplicações (as que o ambiente usa)
oc apply -f bootstrap/2-aplicacoes/root-devops.yaml
```

Cada raiz aponta para a branch em que o seu conteúdo vive (`targetRevision`): `main` para clusters
e `workloads/`, `devops` para a plataforma e a esteira, e `seguranca` para as políticas do ACS.

## Antes do merge para a `main`

A Application `main-bootstrap` que já está no hub foi aplicada com `path: bootstrap` e
`recurse: true`. Depois do merge, ela passaria a ler **tudo** em `bootstrap/`, incluindo `0-hub/` e
as raízes, e criaria, por exemplo, a `acm-clusters-managed` e a `provision-standalone`. Por isso,
**logo antes** do merge, reaplique a raiz com o caminho novo (`bootstrap/1-clusters/manifestos`) e
faça o merge em seguida. Nesse intervalo a `main-bootstrap` fica com erro de *path does not exist*,
porque a `main` ainda não tem a pasta. O Argo CD não apaga nada quando não consegue gerar os
manifestos.

```bash
oc --context hub apply -f bootstrap/1-clusters/raiz/root-main.yaml
oc --context hub get applications.argoproj.io main-bootstrap -n openshift-gitops \
  -o jsonpath='{.spec.source.path}{"\n"}'      # bootstrap/1-clusters/manifestos
```

Se o hub usa `acm-clusters-managed` (`root-clusters.yaml`) em vez da `main-bootstrap`, faça o mesmo
com esse arquivo.
