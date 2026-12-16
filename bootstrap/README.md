# Bootstrap: por onde um ambiente começa

As raízes que se aplicam **à mão** estão aqui, uma pasta por etapa e na ordem em que um ambiente
sobe. Depois que a raiz de uma etapa é aplicada, o resto vem do Git pelo Argo CD.

Exceção: as políticas mínimas do ACS ficam junto do próprio guia, em
[`seguranca/acs/policies/minimas/argocd/`](../seguranca/acs/policies/minimas/README.md), e são
aplicadas depois da validação descrita lá.

```
bootstrap/
├── 0-hub/                     transforma o cluster-raiz em hub
│   ├── 00-gitops-operator.yaml    instala o OpenShift GitOps
│   ├── 01-argocd-rbac.yaml        cluster-admin para o Argo CD
│   ├── 02-raiz-plataforma.yaml    raiz → plataforma/catalogo (ACM, ACS, Quay, Pipelines, ESO)
│   └── scripts/                   o que cria recurso fora do cluster (storage do Quay, Key Vault da plataforma)
├── 1-clusters/                deploy de clusters: provisionar (Hive/ACM) e importar
│   ├── raiz/                      aplicado à mão
│   │   ├── 00-rbac-acm.yaml           RBAC do Argo CD sobre ACM/Hive (antes do root-main)
│   │   ├── root-main.yaml             raiz → 1-clusters/manifestos/ (branch main)
│   │   ├── root-clusters.yaml         alternativa ao root-main: use um OU outro
│   │   ├── appset-aro-hcp.yaml        ApplicationSet dos clusters ARO HCP (clusters-aro-hcp/, branch devops)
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
| 0 | `0-hub/00`, `01`, o script do Quay (se ligado), o `keyvault-plataforma.sh` e o Secret do ESO (se for criar clusters ARO HCP) e `02` | [`plataforma/`](../plataforma/README.md) |
| 1 | `1-clusters/raiz/00-rbac-acm.yaml`, `root-main.yaml` e, para clusters ARO HCP por Jobs, `appset-aro-hcp.yaml` | [`docs/main/`](../docs/main/00-visao-geral.md), [`charts/hcp/aro/`](../charts/hcp/aro/README.md) |
| 2 | As raízes de `2-aplicacoes/` que o ambiente usa | [`devops/`](../devops/README.md), [`seguranca/`](../seguranca/README.md) |

```bash
# 0. hub
oc apply -f bootstrap/0-hub/00-gitops-operator.yaml
oc apply -f bootstrap/0-hub/01-argocd-rbac.yaml
#    cofre dos segredos dos clusters ARO HCP (ver plataforma/README.md), uma vez:
./bootstrap/0-hub/scripts/keyvault-plataforma.sh -n <cofre> -g <rg> -l <região> --eso-sp <appId-do-eso> --sp <appId-do-sp>
oc apply -f bootstrap/0-hub/02-raiz-plataforma.yaml
#    Secret do ESO, assim que o namespace external-secrets existir (o operador o cria):
oc create secret generic azure-kv-eso -n external-secrets \
  --from-literal=clientId=<APP_ID> --from-literal=clientSecret=<SECRET>

# 1. clusters
oc apply -f bootstrap/1-clusters/raiz/00-rbac-acm.yaml
oc apply -f bootstrap/1-clusters/raiz/root-main.yaml
oc apply -f bootstrap/1-clusters/raiz/appset-aro-hcp.yaml      # clusters ARO HCP (charts/hcp/aro)

# 2. aplicações (as que o ambiente usa)
oc apply -f bootstrap/2-aplicacoes/root-devops.yaml
```

Cada raiz aponta para a branch em que o seu conteúdo vive (`targetRevision`): `main` para clusters
e `workloads/`, `devops` para a plataforma e a esteira, e `seguranca` para as políticas do ACS.

O ESO já vem **ligado** no catálogo (`plataforma/catalogo/values.yaml`). Ao enviar a branch `devops`,
a `plataforma-raiz` que está no hub **instala o operador no hub vivo**. O `ClusterSecretStore`
`azure-kv-plataforma` só é criado depois que `clusterSecretStore.azureKv` é preenchido e ligado em
[`plataforma/operadores/eso/values.yaml`](../plataforma/operadores/eso/values.yaml). O
`appset-aro-hcp.yaml` lê a branch `devops` e fica em `raiz/`, não em `manifestos/`, para a raiz
`main` não o aplicar. Os clusters nascem de `clusters-aro-hcp/<nome>/values.yaml`
([guia do chart](../charts/hcp/aro/README.md)).

## Antes do merge para a `main`

A Application `main-bootstrap` que já está no hub foi aplicada com `path: bootstrap`,
`recurse: true` e sync automático com `prune`. Se a `devops` entrar na `main` sem o procedimento
abaixo, ela passa a ler **tudo** em `bootstrap/`, e as consequências são graves:

- adota `0-hub/`: o Namespace e a Subscription `openshift-gitops-operator` e o ClusterRoleBinding
  `cluster-admin`, que a `hub-gitops` também gerencia;
- cria `root-apps`, `root-devops`, as Applications de `seguranca/`, a `acm-clusters-managed`, que é
  uma segunda raiz brigando pelos mesmos objetos, e a `provision-standalone`;
- lê `1-clusters/raiz/root-main.yaml`, que é a própria definição dela. Com isso ela troca o próprio
  `path` para `manifestos` e **apaga por prune** o que tinha acabado de adotar, incluindo o Namespace
  do operador do GitOps.

Procedimento, nesta ordem:

```bash
# 1. desligar o sync automático da raiz antiga (nada é apagado)
oc --context hub patch applications.argoproj.io main-bootstrap -n openshift-gitops --type json \
  -p '[{"op":"remove","path":"/spec/syncPolicy/automated"}]'
oc --context hub get applications.argoproj.io main-bootstrap -n openshift-gitops \
  -o jsonpath='{.spec.syncPolicy.automated}{"\n"}'          # vazio

# 2. fazer o merge da devops na main

# 3. reaplicar a raiz com o caminho novo; ela volta com o sync automático
oc --context hub apply -f bootstrap/1-clusters/raiz/root-main.yaml
oc --context hub get applications.argoproj.io main-bootstrap -n openshift-gitops \
  -o jsonpath='{.spec.source.path}{"\n"}'                    # bootstrap/1-clusters/manifestos
```

**Só faça o merge (passo 2) se o passo 1 imprimir vazio.** Se o hub usa a `acm-clusters-managed`
(`root-clusters.yaml`) em vez da `main-bootstrap`, faça o mesmo com ela. Esse procedimento também
vai na descrição do PR.
