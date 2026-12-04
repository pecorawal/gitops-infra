# Hub: a plataforma do cluster-raiz

Este diretório leva o cluster-raiz (o ARO HCP criado em [`devops/aro-hcp/`](../../devops/aro-hcp/README.md))
a **hub**: OpenShift GitOps, OpenShift Pipelines, ACM, ACS e Quay. Tudo, menos o próprio GitOps, é
instalado **pelo Argo CD a partir do Git**, e cada componente liga ou desliga com um `enabled` no
[`values.yaml`](values.yaml).

```
 à mão, uma vez                          pelo Argo CD (Git)
 ─────────────────                       ─────────────────────────────────────────────────────
 0 pull secret da Red Hat
 1 00-gitops-operator.yaml ──▶ Argo CD
 2 01-argocd-rbac.yaml
 3 scripts/quay-storage-azure.sh (só se for usar o Quay)
 4 02-root-hub.yaml ─────────▶ hub-platform (charts/hub-platform + values.yaml)
                                 ├─ hub-gitops     Subscription do GitOps (passa a ser do Git)
                                 ├─ hub-pipelines  OpenShift Pipelines
                                 ├─ hub-acm        ACM + MultiClusterHub
                                 ├─ hub-acs        ACS: Central + o hub como SecuredCluster
                                 └─ hub-quay       Quay: QuayRegistry com storage no Azure Blob
```

## Versões

As do catálogo do OpenShift **4.22** em dez/2026. O catálogo de cada versão do OpenShift só lista
operadores compatíveis com ela, então o canal mais novo dele é o mais novo compatível.

| Componente | Pacote | Canal | Versão |
|---|---|---|---|
| OpenShift GitOps | `openshift-gitops-operator` | `gitops-1.22` | 1.22.5 |
| OpenShift Pipelines | `openshift-pipelines-operator-rh` | `pipelines-1.24` | 1.24.4 |
| Advanced Cluster Management | `advanced-cluster-management` | `release-5.0` | 5.0.1 (instala o multicluster engine 5.0) |
| Advanced Cluster Security | `rhacs-operator` | `rhacs-5.0` | 5.0.1 |
| Quay | `quay-operator` | `stable-5.0` | 5.0.0 |

Os canais são fixados por versão, e não `latest`/`stable`: subir de versão menor é uma mudança no Git.
Para ver o que o catálogo do seu cluster oferece:

```bash
for p in openshift-gitops-operator openshift-pipelines-operator-rh advanced-cluster-management rhacs-operator quay-operator; do
  echo "== $p"
  oc --context hub get packagemanifest "$p" -n openshift-marketplace \
    -o jsonpath='{range .status.channels[*]}{.name}{"\t"}{.currentCSV}{"\n"}{end}'
done
```

## Arquivos

| Arquivo | O que é | Quem aplica |
|---|---|---|
| [`00-gitops-operator.yaml`](00-gitops-operator.yaml) | Namespace, OperatorGroup e Subscription do GitOps | você, uma vez |
| [`01-argocd-rbac.yaml`](01-argocd-rbac.yaml) | `cluster-admin` para o application-controller do Argo CD | você, uma vez |
| [`02-root-hub.yaml`](02-root-hub.yaml) | Application raiz `hub-platform` | você, uma vez |
| [`values.yaml`](values.yaml) | **Liga/desliga e versões de cada componente** | Git |
| [`scripts/quay-storage-azure.sh`](scripts/quay-storage-azure.sh) | Storage account + Secret de configuração do Quay | você, antes de ligar o Quay |
| [`../../charts/hub-platform/`](../../charts/hub-platform) | App-of-apps: uma Application por componente ligado | Argo CD |
| `../../charts/hub-<componente>/` | Operador e CRs de cada componente | Argo CD |

---

## Passos para o sucesso do hub

### Pré-requisitos

- Cluster-raiz criado e com o contexto `hub` válido (credencial admin de 24 h):
  `./devops/aro-hcp/criar-cluster.sh acesso`.
- `oc`, `az` (≥ 2.93) e `helm` (opcional, para conferir os charts) na estação.
- Os arquivos deste diretório **no GitHub**, na branch que o `02-root-hub.yaml` aponta (`devops`).
  O Argo CD lê do repositório remoto, não da sua cópia local.
- Capacidade: com os valores reduzidos deste repositório, tudo cabe nos 3 × `Standard_D8s_v6`.
  Para produção (ACM `High`, ACS e Quay com os padrões), use 5 ou mais workers.

### 0. Pull secret da Red Hat (obrigatório no ARO HCP)

O ARO HCP sobe **sem** credencial para `registry.redhat.io`. Sem ela, todo operador Red Hat fica
parado em `BundleUnpackFailed`, e o job de unpack em `openshift-marketplace` mostra
`unable to retrieve auth token: invalid username/password`.

O ARO HCP já traz o mecanismo: o DaemonSet `global-pull-secret-syncer` (em `kube-system`) junta o
Secret `additional-pull-secret` ao pull secret dos nodes.

1. Baixe o seu pull secret em <https://console.redhat.com/openshift/downloads> (*Pull secret*).
2. Crie o Secret:

   ```bash
   oc --context hub create secret generic additional-pull-secret -n kube-system \
     --type=kubernetes.io/dockerconfigjson \
     --from-file=.dockerconfigjson=$HOME/Downloads/pull-secret.txt
   ```

3. Confira (1 a 2 minutos): os pods do syncer reiniciam a sincronização, e um pull de teste funciona.

   ```bash
   oc --context hub get ds global-pull-secret-syncer -n kube-system
   ```

> O pull secret é pessoal (amarrado à sua conta Red Hat). Não versione o arquivo. Em ambiente de
> cliente, use o pull secret da conta da organização.

### 1. Instalar o OpenShift GitOps

```bash
oc --context hub apply -f bootstrap/hub/00-gitops-operator.yaml

# espere o operador (1 a 3 minutos) e a instância padrão do Argo CD
oc --context hub get csv -n openshift-gitops-operator -w        # Succeeded
oc --context hub get pods -n openshift-gitops                   # todos Running
```

Se ficar em `BundleUnpackFailed` mesmo depois do passo 0, apague o job travado para o OLM tentar de
novo:

```bash
oc --context hub delete job -n openshift-marketplace --all
oc --context hub delete installplan -n openshift-gitops-operator --all
```

### 2. Dar ao Argo CD permissão de instalar a plataforma

```bash
oc --context hub apply -f bootstrap/hub/01-argocd-rbac.yaml
```

### 3. Storage do Quay (só se `quay.enabled: true`)

O Quay precisa de *object storage*. No ARO HCP não há ODF/NooBaa, então ele usa um container do
**Azure Blob**. O script cria a storage account no RG do cluster e grava, direto no cluster, o
Secret `quay-config-bundle` com o `config.yaml` (a chave da conta não passa pelo Git):

```bash
./bootstrap/hub/scripts/quay-storage-azure.sh --dry-run
./bootstrap/hub/scripts/quay-storage-azure.sh
```

| Variável (opcional) | Padrão | |
|---|---|---|
| `QUAY_STORAGE_ACCOUNT` | `stquay<cluster sem hífens>` | Nome global no Azure, 3-24 letras minúsculas e números |
| `QUAY_CONTAINER` | `quay` | |
| `QUAY_SUPERUSER` | `quayadmin` | Usuário que vira administrador do Quay (passo 6) |

> Uma Azure Policy que proíba chave de acesso (*shared key*) em storage accounts impede este modelo.
> Nesse caso, a criação falha com `RequestDisallowedByPolicy` ou o Quay não consegue gravar: peça a
> exceção para esta conta ou use outro storage.

### 4. Raiz da plataforma

```bash
oc --context hub apply -f bootstrap/hub/02-root-hub.yaml
```

O Argo CD cria a Application `hub-platform`, e ela, uma Application por componente ligado.

### 5. Acompanhar

```bash
oc --context hub get applications.argoproj.io -n openshift-gitops
```

> Use sempre `applications.argoproj.io`. Depois que o ACM sobe, existe outro CRD chamado
> `applications` (`app.k8s.io`, do próprio ACM), e um `oc get applications` passa a mostrar esse,
> respondendo *No resources found*.

| Application | Pronto quando | Tempo |
|---|---|---|
| `hub-gitops` | `Synced` / `Healthy` | 1 min |
| `hub-pipelines` | `oc get tektonconfig config` → `Ready=True` | 5 min |
| `hub-acm` | `oc get mch -n open-cluster-management` → `Running` | 10-15 min |
| `hub-acs` | `oc get central -n stackrox` → `Deployed`; `oc get pods -n stackrox` com `sensor` e `collector` Running | 10-15 min |
| `hub-quay` | `oc get quayregistry -n quay-enterprise` → `Available=True` | 10 min |

Os CRs (MultiClusterHub, Central, QuayRegistry) só existem depois que o operador instala os CRDs. Nas
primeiras tentativas a Application mostra `SyncFailed`/`Retrying`: é esperado. Cada uma tenta de novo
por até 30 vezes.

Checagem de tudo de uma vez:

```bash
oc --context hub get csv -A | grep -E "gitops|pipelines|advanced-cluster|multicluster-engine|rhacs|quay"
oc --context hub get mch -n open-cluster-management
oc --context hub get central,securedcluster -n stackrox
oc --context hub get quayregistry -n quay-enterprise
oc --context hub get tektonconfig config
```

### 6. Primeiro acesso a cada console

No ARO HCP **não existe o OAuth interno** do OpenShift
([`devops/aro-hcp/README.md`, 5.2](../../devops/aro-hcp/README.md#52-autenticação-dois-oidc-diferentes-e-nenhum-oauth-interno)).
Tudo que no OpenShift comum usa "Log in with OpenShift" precisa de outro caminho:

| Console | Endereço | Primeiro login |
|---|---|---|
| OpenShift (com ACM e Pipelines como plugins) | `https://console-openshift-console.apps.<domínio>` | Usuário do Entra ID (cap. 6 do README do ARO HCP) |
| Argo CD | `oc get route openshift-gitops-server -n openshift-gitops` | Usuário `admin`, senha: `oc extract secret/openshift-gitops-cluster -n openshift-gitops --to=-` |
| ACS | `oc get route central -n stackrox` | Usuário `admin`, senha: `oc extract secret/central-htpasswd -n stackrox --keys=password --to=-` |
| Quay | `oc get route registry-quay -n quay-enterprise` | Crie o usuário `quayadmin` em **Create Account** (ele é superusuário pelo `config.yaml`) |

O botão "Log in via OpenShift" do Argo CD e o login "OpenShift" do ACS **não funcionam** neste
cluster. O próximo passo natural é ligar os dois ao **Entra ID** por OIDC, com o mesmo modelo de app
registration do capítulo 6 (as redirect URIs de cada console vão no app).

### 7. Ligar e desligar componentes

Edite [`values.yaml`](values.yaml), commite e envie:

```yaml
quay:
  enabled: false
```

| `global.uninstallOnDisable` | Ao desligar |
|---|---|
| `false` (padrão) | Some só a Application `hub-<componente>`. O operador e tudo o que ele criou **ficam** no cluster. Seguro: nada de dados é apagado por um commit. |
| `true` | O Argo CD apaga tudo o que a Application criou: CRs, Subscription, namespaces. Nunca vale para o `gitops`. |

Desinstalar à mão (com `uninstallOnDisable: false`), sempre **na ordem: CR, depois o operador**:

| Componente | Ordem |
|---|---|
| ACM | `oc delete mch multiclusterhub -n open-cluster-management` → esperar sumir → `oc delete sub,csv --all -n open-cluster-management` → `oc delete ns open-cluster-management` |
| ACS | `oc delete securedcluster,central --all -n stackrox` → `oc delete ns stackrox` → `oc delete sub,csv --all -n rhacs-operator` |
| Quay | `oc delete quayregistry --all -n quay-enterprise` → `oc delete sub quay-operator -n openshift-operators` e o CSV → storage account no Azure |
| Pipelines | `oc delete tektonconfig config` → `oc delete sub openshift-pipelines-operator-rh -n openshift-operators` e o CSV |

### 8. Mudar versão ou parâmetros

Tudo no [`values.yaml`](values.yaml). Cada bloco aceita qualquer campo do `values.yaml` do chart
correspondente (`charts/hub-<componente>/values.yaml`), por exemplo:

```yaml
acm:
  operator:
    channel: release-5.1          # novo canal, depois de conferir no packagemanifest
  multiClusterHub:
    availabilityConfig: High
acs:
  central:
    resources: null               # volta aos padrões do operador
```

Para conferir o que o Argo CD vai aplicar, antes de commitar:

```bash
helm template hub-platform charts/hub-platform -f bootstrap/hub/values.yaml
helm template hub-acs charts/hub-acs --set securedCluster.clusterName=hub
```

---

## O que cada chart faz

| Chart | Recursos | Observações |
|---|---|---|
| `hub-platform` | Uma `Application` por componente ligado | Repassa o bloco do componente como `valuesObject`. Retry de 30 tentativas e `SkipDryRunOnMissingResource`. |
| `hub-gitops` | Namespace, OperatorGroup, Subscription | A mesma do `00-gitops-operator.yaml`, adotada pelo Argo CD. |
| `hub-pipelines` | Subscription em `openshift-operators` | O operador cria o `TektonConfig` padrão (Pipelines, Triggers, Chains, console plugin, Tasks `git-clone`/`buildah`). |
| `hub-acm` | Namespace, OperatorGroup (OwnNamespace), Subscription, `MultiClusterHub` | `availabilityConfig: Basic` por padrão. |
| `hub-acs` | Operador, `Central`, `SecuredCluster` do próprio hub, Job de registro | O Job pede um *cluster registration secret* à API do Central com a senha do admin e o aplica: o hub se registra sem passo manual. |
| `hub-quay` | Subscription em `openshift-operators`, `QuayRegistry` | `objectstorage` não gerenciado (Azure Blob, passo 3), sem HPA e sem mirror, 1 réplica. |

Todos usam o mesmo modelo de operador (`templates/_operator.tpl`): waves −3 (namespace), −2
(OperatorGroup), −1 (Subscription) e ≥ 1 para os CRs.

## Problemas conhecidos

| Sintoma | Causa | Solução |
|---|---|---|
| Subscription em `BundleUnpackFailed`, job com `invalid username/password` | Sem pull secret da Red Hat | Passo 0 e depois apagar job e installplan (passo 1). |
| Application `hub-acm`/`hub-acs`/`hub-quay` em `SyncFailed` no começo | CRD ainda não instalado | Esperado. O retry resolve em minutos. |
| `hub-*` com `forbidden … openshift-gitops-argocd-application-controller` | Falta o passo 2 | `oc apply -f bootstrap/hub/01-argocd-rbac.yaml` |
| QuayRegistry com `ConfigInvalid` ou pods do Quay reiniciando | Secret `quay-config-bundle` ausente ou storage inacessível | Rodar o passo 3. Conferir que a storage account aceita chave de acesso. |
| Pods `Pending` com `Insufficient cpu`/`memory` | Hub pequeno para tudo ligado | Mais workers (`NP_REPLICAS` no `aro-hcp.env` e `az aro hcp cluster nodepool update`) ou desligar um componente. |
| `oc get applications` responde *No resources found* com o ACM instalado | O ACM tem outro CRD `applications` (`app.k8s.io`) | `oc get applications.argoproj.io -n openshift-gitops` |
| ACS sem o cluster `hub` no console | Job de registro não terminou | `oc logs job/acs-registro-hub -n stackrox` |

## Depois do hub

- **Fluxo `main`** (provisionar clusters IPI e importar clusters): [`argocd/root-main.yaml`](../../argocd/root-main.yaml)
  e [`docs/main/`](../../docs/main/00-visao-geral.md). O `cluster-admin` do passo 2 já cobre o RBAC
  de `argocd/00-rbac-acm.yaml`.
- **Esteira DevOps** (Pipelines no hub, GitOps via ACM no cluster gerenciado): [`devops/README.md`](../../devops/README.md).
