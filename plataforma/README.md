# Plataforma do cluster-raiz

Um **cluster-raiz** é qualquer cluster que recebe, no mínimo, o OpenShift GitOps. Este diretório
leva um cluster recém-criado (o ARO HCP de [`devops/aro-hcp/`](../devops/aro-hcp/README.md), um IPI
ou um ARO clássico) a uma plataforma padrão: depois de instalar o GitOps à mão, **todo o resto é
uma Application do Argo CD**, e cada operador sobe ou não conforme um `true`/`false`.

```
bootstrap/0-hub/             à mão, uma vez por cluster (fora deste diretório: ../bootstrap/README.md)
├── 00-gitops-operator.yaml      instala o OpenShift GitOps
├── 01-argocd-rbac.yaml          cluster-admin para o Argo CD
├── 02-raiz-plataforma.yaml      Application raiz → plataforma/catalogo/
└── scripts/                     o que cria recurso fora do cluster (storage do Quay)

plataforma/
├── catalogo/                  chart guarda-chuva: QUAIS operadores sobem e o canal ESTÁVEL de cada um
│   └── values.yaml                enabled: true/false · canal · syncWave
└── operadores/                um chart por operador: manifestos, instâncias, customizações e versão
    ├── gitops/      Subscription do GitOps (passa a ser do Git)
    ├── pipelines/   OpenShift Pipelines
    ├── acm/         ACM + MultiClusterHub
    ├── acs/         ACS: Central + o próprio cluster como SecuredCluster
    ├── quay/        Quay: QuayRegistry com storage no Azure Blob
    └── eso/         External Secrets Operator + ExternalSecretsConfig
```

```
 à mão, uma vez                               pelo Argo CD (Git)
 ─────────────────                            ─────────────────────────────────────────────
 0 pull secret da Red Hat (ARO HCP)
 1 bootstrap/0-hub/00-gitops-operator.yaml ──▶ Argo CD
 2 bootstrap/0-hub/01-argocd-rbac.yaml
 3 bootstrap/0-hub/scripts/quay-storage-azure.sh (só com o Quay ligado)
 4 bootstrap/0-hub/02-raiz-plataforma.yaml ──▶ plataforma-raiz (catalogo/)
                                           ├─ hub-gitops      operadores/gitops
                                           ├─ hub-pipelines   operadores/pipelines
                                           ├─ hub-acm         operadores/acm
                                           ├─ hub-acs         operadores/acs
                                           ├─ hub-quay        operadores/quay
                                           └─ hub-eso         operadores/eso   (ligado por padrão)
```

### Quem decide o quê

| Quero… | Onde | Campo |
|---|---|---|
| Ligar ou desligar um operador | [`catalogo/values.yaml`](catalogo/values.yaml) | `operadores.<nome>.enabled` |
| Mudar a versão **estável** padrão (vale para todo cluster que usa o catálogo) | [`catalogo/values.yaml`](catalogo/values.yaml) | `operadores.<nome>.canal` |
| Usar **outra versão** num laboratório | `operadores/<nome>/values.yaml` | `operator.channel` (e, para fixar a versão exata, `startingCSV` + `installPlanApproval: Manual`) |
| Mudar instância, recursos, réplicas, customizações | `operadores/<nome>/values.yaml` | os blocos do chart |

**Precedência da versão:** `operator.channel` no `values.yaml` do operador, se preenchido, **sobrepõe**
o `canal` do catálogo. Vazio (o padrão), vale o canal estável do catálogo. Assim o catálogo é a
fonte das versões estáveis, e quem quer simular outra versão muda só o chart daquele operador.

O nome das Applications é `<global.prefixo>-<operador>` (`hub-acm`, …). Neste repositório o
cluster-raiz é o hub, então o prefixo é `hub`.

## Roteiro completo: o que é manual e por quê

O caminho simples é o [`./raiz.sh`](../devops/aro-hcp/README.md#início-rápido-raizsh): ele roda os passos
1 a 11 em ordem, num container, e a última coluna diz qual etapa dele faz cada um. A tabela continua
valendo para quem roda à mão.

Do zero até o hub pronto, estes são **todos** os passos que alguém executa: script, comando ou
clique. O resto acontece sozinho (operadores, Argo CD). A coluna *Por que é manual* explica por que
o passo não está no Git.

| # | Passo | Comando | Por que é manual | Quando | `./raiz.sh` faz? |
|---|---|---|---|---|---|
| 1 | Parâmetros do cluster | `cp devops/aro-hcp/aro-hcp.env.example devops/aro-hcp/aro-hcp.env` e preencher | O arquivo preenchido é do ambiente (região, nomes, faixas de rede): fica fora do Git. Os scripts param enquanto houver `PLACEHOLDER`. | Uma vez | `parametros` |
| 2 | Pré-requisitos do Azure | `./devops/aro-hcp/prereqs-azure.sh` | Ainda não há cluster nem Argo CD: rede, identidades, Key Vault e papéis precisam existir antes. | Uma vez | `azure` |
| 3 | Cluster, node pool e acesso | `./devops/aro-hcp/criar-cluster.sh` | Idem: é o próprio cluster que vai rodar o Argo CD. | Uma vez | `cluster` |
| 4 | Login com o Entra ID | capítulo 6 do [README do ARO HCP](../devops/aro-hcp/README.md#6-integração-com-o-microsoft-entra-id) | Cria objetos no Entra ID corporativo (fora do cluster), muitas vezes por outra equipe. | Uma vez | `entra` |
| 5 | Renovar o acesso admin | `./devops/aro-hcp/criar-cluster.sh acesso` | A credencial admin do ARO HCP expira em **24 h**. | Antes de cada sessão de trabalho como admin | `hub` (renova se expirou) ou `cluster` |
| 6 | Pull secret da Red Hat | `oc create secret … additional-pull-secret` ([passo 0](#0-pull-secret-da-red-hat-obrigatório-no-aro-hcp)) | É credencial pessoal ou da organização: não pode ir para o Git. Sem ela nenhum operador Red Hat instala. | Uma vez | `hub` |
| 7 | Operador do GitOps | `oc apply -f bootstrap/0-hub/00-gitops-operator.yaml` ([passo 1](#1-instalar-o-openshift-gitops)) | Sem Argo CD não há quem instale o Argo CD. | Uma vez | `hub` |
| 8 | Permissão do Argo CD | `oc apply -f bootstrap/0-hub/01-argocd-rbac.yaml` ([passo 2](#2-dar-ao-argo-cd-permissão-de-instalar-a-plataforma)) | Uma ServiceAccount não pode se dar `cluster-admin`: só um humano com `cluster-admin`. | Uma vez | `hub` |
| 9 | Storage do Quay | `./bootstrap/0-hub/scripts/quay-storage-azure.sh` ([passo 3](#3-storage-do-quay-só-se-operadoresquayenabled-true)) | Cria recurso **no Azure** (fora do cluster) e grava a chave da storage account, que não pode ir para o Git. | Uma vez, antes de ligar o Quay | `hub` |
| 10 | Raiz da plataforma | `oc apply -f bootstrap/0-hub/02-raiz-plataforma.yaml` ([passo 4](#4-raiz-da-plataforma)) | É o ponto de partida do Argo CD. Depois dele, tudo é Git. | Uma vez | `hub` |
| 11 | Primeira conta do Quay | **Create Account** com `quayadmin` ([passo 6](#6-primeiro-acesso-a-cada-console)) | O Quay não cria usuário sozinho. Faça logo: até lá, qualquer um com acesso à rota pode criar a conta. | Uma vez, logo após o Quay subir | `quay` |
| 12 | Mais workers (recomendado) | `NP_REPLICAS` no `aro-hcp.env` + `az aro hcp cluster nodepool update -g <rg> --cluster-name <cluster> -n workers --replicas 5` (conferir a quota antes: `prereqs-azure.sh verificar`) | O node pool é recurso do Azure, gerido pelos scripts do ARO HCP, não pelo Argo CD. | Antes de usar o hub de verdade | não |

Tudo o que não está nesta tabela (liga/desliga, versão, parâmetros dos operadores) muda por
**commit** no [`catalogo/values.yaml`](catalogo/values.yaml) ou no `values.yaml` de cada operador.

## Registro da primeira instalação (dez/2026)

O que aconteceu ao seguir este roteiro no cluster-raiz `canadacentral`, 3 × `Standard_D8s_v6`:

| Etapa | Resultado | Tempo |
|---|---|---|
| Operador do GitOps | Travou em `BundleUnpackFailed`: o ARO HCP não tinha o pull secret da Red Hat. Depois do Secret, apagar o job de unpack bastou. | ~1 min após o pull secret |
| Operadores de Pipelines, ACM, ACS e Quay | Instalados pelo Argo CD sem intervenção | ~3 min |
| ACM | MultiClusterHub `Running` | ~9 min |
| ACS | Central e SecuredCluster `Available`. O Job registrou o hub sozinho no Central | ~10 min |
| Quay | `Available=True` ~8 min depois do script do storage. `/health/endtoend` OK (auth, banco, redis, storage) | ~8 min |
| Argo CD | 6 Applications `Synced`/`Healthy`. Uma correção no chart: o Quay 5.0 acrescenta o componente `cache`, que passou a ser declarado | — |

Capacidade com tudo ligado (requests): CPU de 59 a 80% e memória de 48 a 67% por worker. Funciona,
mas sobra pouco para as esteiras: para uso real, 4 ou 5 workers.

## Versões estáveis do catálogo

As do catálogo do OpenShift **4.22** em dez/2026. O catálogo de cada versão do OpenShift só lista
operadores compatíveis com ela, então o canal mais novo dele é o mais novo compatível.

| Componente | Pacote | Canal | Versão |
|---|---|---|---|
| OpenShift GitOps | `openshift-gitops-operator` | `gitops-1.22` | 1.22.5 |
| OpenShift Pipelines | `openshift-pipelines-operator-rh` | `pipelines-1.24` | 1.24.4 |
| Advanced Cluster Management | `advanced-cluster-management` | `release-5.0` | 5.0.1 (instala o multicluster engine 5.0) |
| Advanced Cluster Security | `rhacs-operator` | `rhacs-5.0` | 5.0.1 |
| Quay | `quay-operator` | `stable-5.0` | 5.0.0 |
| External Secrets Operator | `openshift-external-secrets-operator` | `stable-v1` | 1.3.0 |

Os canais são fixados por versão, e não `latest`/`stable`: subir de versão menor é uma mudança no Git.
Para ver o que o catálogo do seu cluster oferece:

```bash
for p in openshift-gitops-operator openshift-pipelines-operator-rh advanced-cluster-management rhacs-operator quay-operator openshift-external-secrets-operator; do
  echo "== $p"
  oc --context hub get packagemanifest "$p" -n openshift-marketplace \
    -o jsonpath='{range .status.channels[*]}{.name}{"\t"}{.currentCSV}{"\n"}{end}'
done
```

## Arquivos

| Arquivo | O que é | Quem aplica |
|---|---|---|
| [`0-hub/00-gitops-operator.yaml`](../bootstrap/0-hub/00-gitops-operator.yaml) | Namespace, OperatorGroup e Subscription do GitOps | você, uma vez |
| [`0-hub/01-argocd-rbac.yaml`](../bootstrap/0-hub/01-argocd-rbac.yaml) | `cluster-admin` para o application-controller do Argo CD | você, uma vez |
| [`0-hub/02-raiz-plataforma.yaml`](../bootstrap/0-hub/02-raiz-plataforma.yaml) | Application raiz `plataforma-raiz` | você, uma vez |
| [`catalogo/values.yaml`](catalogo/values.yaml) | **Liga/desliga e canal estável de cada operador** | Git |
| [`0-hub/scripts/quay-storage-azure.sh`](../bootstrap/0-hub/scripts/quay-storage-azure.sh) | Storage account + Secret de configuração do Quay | você, antes de ligar o Quay |
| [`catalogo/`](catalogo) | App-of-apps: uma Application por operador ligado | Argo CD |
| [`operadores/<operador>/`](operadores) | Operador, CRs e versão de laboratório de cada operador | Argo CD |

---

## Passos para o sucesso do hub

### Pré-requisitos

- Cluster-raiz criado e com o contexto `hub` válido (credencial admin de 24 h):
  `./devops/aro-hcp/criar-cluster.sh acesso`.
- `devops/aro-hcp/aro-hcp.env` preenchido (cópia do `.example`, sem `PLACEHOLDER`). O script do Quay
  lê dele a região, o RG e o contexto do hub.
- `oc`, `az` (≥ 2.93) e `helm` (opcional, para conferir os charts) na estação.
- Os arquivos deste diretório **no GitHub**, na branch que o `02-raiz-plataforma.yaml` aponta (`devops`).
  O Argo CD lê do repositório remoto, não da sua cópia local.
- Capacidade: com os valores reduzidos deste repositório, tudo cabe nos 3 × `Standard_D8s_v6`.
  Para produção (ACM `High`, ACS e Quay com os padrões), use 5 ou mais workers.

### 0. Pull secret da Red Hat (obrigatório no ARO HCP)

O ARO HCP sobe **sem** credencial para `registry.redhat.io`. Sem ela, todo operador Red Hat fica
parado em `BundleUnpackFailed`, e o job de unpack em `openshift-marketplace` mostra
`unable to retrieve auth token: invalid username/password`.

O ARO HCP já traz o mecanismo: o DaemonSet `global-pull-secret-syncer` (em `kube-system`) junta o
Secret `additional-pull-secret` ao pull secret dos nodes.

1. Baixe o seu pull secret em <https://console.redhat.com/openshift/downloads> (*Pull secret*) e
   guarde-o em `creds/` na raiz do repositório. Essa pasta está no `.gitignore`. Em qualquer outro
   lugar do repositório ele **seria versionado**. Fora do repositório é ainda mais seguro.

   ```bash
   mkdir -p creds && mv ~/Downloads/pull-secret.txt creds/ && chmod 600 creds/pull-secret.txt
   git status --short creds/        # não deve listar nada
   ```

2. Crie o Secret (se responder *already exists*, ele já foi criado: siga em frente):

   ```bash
   oc --context hub create secret generic additional-pull-secret -n kube-system \
     --type=kubernetes.io/dockerconfigjson \
     --from-file=.dockerconfigjson=creds/pull-secret.txt
   ```

3. Confira (1 a 2 minutos): os pods do syncer reiniciam a sincronização, e um pull de teste funciona.

   ```bash
   oc --context hub get ds global-pull-secret-syncer -n kube-system
   ```

> O pull secret é pessoal (amarrado à sua conta Red Hat). Não versione o arquivo. Em ambiente de
> cliente, use o pull secret da conta da organização.

### 1. Instalar o OpenShift GitOps

```bash
oc --context hub apply -f bootstrap/0-hub/00-gitops-operator.yaml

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
oc --context hub apply -f bootstrap/0-hub/01-argocd-rbac.yaml
```

### 3. Storage do Quay (só se `operadores.quay.enabled: true`)

O Quay precisa de *object storage*. No ARO HCP não há ODF/NooBaa, então ele usa um container do
**Azure Blob**.

**Por que é um script, e não o Argo CD:** ele cria um recurso no **Azure** (fora do cluster) e
precisa gravar a **chave da storage account**, que não pode ir para o Git. O que ele faz:

1. cria a storage account `stquay<cluster>` no RG do cluster (Standard_LRS, TLS 1.2, sem acesso
   público a blobs) e o container `quay`;
2. lê a chave da conta e monta o `config.yaml` do Quay (storage `AzureStorage`, superusuário
   `quayadmin`);
3. grava o Secret `quay-config-bundle` em `quay-enterprise`, direto no cluster, sem arquivo em disco.

É idempotente: rodar de novo só reescreve o Secret (útil depois de girar a chave da conta). O
QuayRegistry fica em `ConfigInvalid` até o Secret existir e sobe sozinho em seguida.

```bash
./bootstrap/0-hub/scripts/quay-storage-azure.sh --dry-run
./bootstrap/0-hub/scripts/quay-storage-azure.sh
```

| Variável (opcional) | Padrão | |
|---|---|---|
| `QUAY_STORAGE_ACCOUNT` | `stquay<cluster sem hífens>` | Nome global no Azure, 3-24 letras minúsculas e números |
| `QUAY_CONTAINER` | `quay` | |
| `QUAY_SUPERUSER` | `quayadmin` | Usuário que vira administrador do Quay (passo 6) |

> Uma Azure Policy que proíba chave de acesso (*shared key*) em storage accounts impede este modelo.
> Nesse caso, a criação falha com `RequestDisallowedByPolicy` ou o Quay não consegue gravar: peça a
> exceção para esta conta ou use outro storage.

### 3b. Cofre da plataforma e Secret do ESO

O ESO vem **ligado** no catálogo, e o `ClusterSecretStore` `azure-kv-plataforma` lê o Key Vault da
plataforma. Nele ficam os `entra-<cluster>`, gravados pela etapa `entra` dos
[laboratórios ARO HCP](../devops/aro-hcp/README.md#10-laboratórios-outros-clusters). Uma vez (o Secret só pode ser criado depois do passo 4, quando o ESO já criou o namespace
`external-secrets`):

```bash
./bootstrap/0-hub/scripts/keyvault-plataforma.sh -n <cofre> -g <rg> -l <região> \
    --eso-sp <appId-do-eso> --sp <appId-do-sp-do-cluster> [--dry-run]
oc create secret generic azure-kv-eso -n external-secrets \
  --from-literal=clientId=<APP_ID> --from-literal=clientSecret=<SECRET>
```

Depois preencha e ligue `clusterSecretStore.azureKv` (`enabled`, `vaultUrl`, `tenantId`) em
[`operadores/eso/values.yaml`](operadores/eso/values.yaml). O store só atende namespaces com o label
`hcp.gitops/cluster: "true"`. O Secret é a única credencial manual e **não vai para o Git**.

> **Atenção:** com o ESO ligado no catálogo, **enviar a branch `devops` faz a `plataforma-raiz`
> instalar o operador no hub vivo**. Sem clusters ARO HCP por GitOps, desligue-o antes
> (`operadores.eso.enabled: false`).

### 4. Raiz da plataforma

```bash
oc --context hub apply -f bootstrap/0-hub/02-raiz-plataforma.yaml
```

O Argo CD cria a Application `plataforma-raiz`, e ela, uma Application por operador ligado.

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
| `hub-acs` | `oc get central,securedcluster -n stackrox` → `AVAILABLE True` | 10-15 min |
| `hub-quay` | `oc get quayregistry -n quay-enterprise` → `Available=True` | 10 min |
| `hub-eso` (se ligado) | `oc get externalsecretsconfig cluster` → `Ready=True`; pods em `external-secrets` | 3 min |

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
([`devops/aro-hcp/README.md`, 5.2](../devops/aro-hcp/README.md#52-autenticação-dois-oidc-diferentes-e-nenhum-oauth-interno)).
Tudo que no OpenShift comum usa "Log in with OpenShift" precisa de outro caminho:

| Console | Endereço | Primeiro login |
|---|---|---|
| OpenShift (com ACM e Pipelines como plugins) | `https://console-openshift-console.apps.<domínio>` | Usuário do Entra ID (cap. 6 do README do ARO HCP) |
| Argo CD | `oc get route openshift-gitops-server -n openshift-gitops` | Usuário `admin`, senha: `oc extract secret/openshift-gitops-cluster -n openshift-gitops --to=-` |
| ACS | `oc get route central -n stackrox` | Usuário `admin`, senha: `oc extract secret/central-htpasswd -n stackrox --keys=password --to=-` |
| Quay | `oc get route registry-quay -n quay-enterprise` | Crie o usuário `quayadmin` em **Create Account** (ele é superusuário pelo `config.yaml`). **Faça logo que o Quay subir:** até lá, qualquer um com acesso à rota pode criar essa conta. |

O botão "Log in via OpenShift" do Argo CD e o login "OpenShift" do ACS **não funcionam** neste
cluster. O próximo passo natural é ligar os dois ao **Entra ID** por OIDC, com o mesmo modelo de app
registration do capítulo 6 (as redirect URIs de cada console vão no app).

### 7. Ligar e desligar operadores

Edite [`catalogo/values.yaml`](catalogo/values.yaml), commite e envie:

```yaml
operadores:
  quay:
    enabled: false
  eso:
    enabled: true
```

| `global.uninstallOnDisable` | Ao desligar |
|---|---|
| `false` (padrão) | Some só a Application `hub-<operador>`. O operador e tudo o que ele criou **ficam** no cluster. Seguro: nada de dados é apagado por um commit. |
| `true` | O Argo CD apaga tudo o que a Application criou: CRs, Subscription, namespaces. Nunca vale para o `gitops`. |

Desinstalar à mão (com `uninstallOnDisable: false`), sempre **na ordem: CR, depois o operador**:

| Operador | Ordem |
|---|---|
| ACM | `oc delete mch multiclusterhub -n open-cluster-management` → esperar sumir → `oc delete sub,csv --all -n open-cluster-management` → `oc delete ns open-cluster-management` |
| ACS | `oc delete securedcluster,central --all -n stackrox` → `oc delete ns stackrox` → `oc delete sub,csv --all -n rhacs-operator` |
| Quay | `oc delete quayregistry --all -n quay-enterprise` → `oc delete sub quay-operator -n openshift-operators` e o CSV → storage account no Azure |
| Pipelines | `oc delete tektonconfig config` → `oc delete sub openshift-pipelines-operator-rh -n openshift-operators` e o CSV |
| ESO | apagar os `ExternalSecret`/stores dos times → `oc delete externalsecretsconfig cluster` → `oc delete sub,csv --all -n external-secrets-operator` → `oc delete ns external-secrets-operator` |

### 8. Mudar versão ou parâmetros

**Versão estável para todos** (subir o padrão): `canal` no [`catalogo/values.yaml`](catalogo/values.yaml).

```yaml
operadores:
  acm:
    canal: release-5.1            # depois de conferir no packagemanifest
```

**Outra versão só num laboratório**: no `values.yaml` do operador, que sobrepõe o catálogo.

```yaml
# plataforma/operadores/acs/values.yaml
operator:
  channel: rhacs-4.9                    # sobrepõe operadores.acs.canal
  startingCSV: rhacs-operator.v4.9.0    # opcional: versão exata
  installPlanApproval: Manual           # opcional: não sobe sozinho dentro do canal
```

> O OLM não faz *downgrade*: trocar para um canal mais antigo num cluster que já tem a versão
> nova não volta a versão. Para simular uma versão antiga, comece com ela (cluster novo ou operador
> desinstalado) e, com `installPlanApproval: Manual`, aprove o InstallPlan de upgrade quando quiser
> testar a atualização.

**Instâncias e customizações**: os demais blocos do `values.yaml` do operador, por exemplo
`multiClusterHub.availabilityConfig: High` no ACM ou `central.resources: null` no ACS (volta aos
padrões do operador).

Para conferir o que o Argo CD vai aplicar, antes de commitar:

```bash
helm template plataforma-raiz plataforma/catalogo                                  # quais Applications
helm template hub-acs plataforma/operadores/acs --set catalogo.canal=rhacs-5.0     # o que o ACS aplica
```

### 9. Migração da estrutura antiga (`bootstrap/hub` + `charts/hub-*`)

Quem já tinha a raiz `hub-platform` aplicada troca a raiz uma vez. Os nomes das Applications
filhas (`hub-<operador>`) não mudaram e o que elas aplicam é idêntico: só muda o caminho no Git,
sem reinstalar nada.

```bash
oc --context hub apply -f bootstrap/0-hub/02-raiz-plataforma.yaml
oc --context hub apply -f bootstrap/0-hub/01-argocd-rbac.yaml      # só troca um label
# a raiz antiga não tem finalizer: apagá-la não apaga as Applications filhas
oc --context hub delete applications.argoproj.io hub-platform -n openshift-gitops
oc --context hub get applications.argoproj.io -n openshift-gitops     # hub-* Synced/Healthy
```

---

## O que cada chart faz

| Chart | Recursos | Observações |
|---|---|---|
| `catalogo` | Uma `Application` por operador ligado | Repassa ao chart só `catalogo.canal`; o resto é o `values.yaml` do operador. Retry de 30 tentativas e `SkipDryRunOnMissingResource`. |
| `gitops` | Namespace, OperatorGroup, Subscription | A mesma do `00-gitops-operator.yaml`, adotada pelo Argo CD. |
| `pipelines` | Subscription em `openshift-operators` | O operador cria o `TektonConfig` padrão (Pipelines, Triggers, Chains, console plugin, Tasks `git-clone`/`buildah`). |
| `acm` | Namespace, OperatorGroup (OwnNamespace), Subscription, `MultiClusterHub` | `availabilityConfig: Basic` por padrão. |
| `acs` | Operador, `Central`, `SecuredCluster` do próprio hub, Job de registro | O Job pede um *cluster registration secret* à API do Central com a senha do admin e o aplica: o hub se registra sem passo manual. |
| `quay` | Subscription em `openshift-operators`, `QuayRegistry` | `objectstorage` não gerenciado (Azure Blob, passo 3), sem HPA e sem mirror, 1 réplica. Declara o componente `cache`, que o Quay 5.0 acrescenta sozinho. |
| `eso` | Namespace, OperatorGroup (AllNamespaces), Subscription, `ExternalSecretsConfig` `cluster` | Já com a NetworkPolicy de saída 443 do controller (o operador cria deny-all). Stores e ExternalSecrets são dos times: ver [`operadores/eso/README.md`](operadores/eso/README.md). |

Todos usam o mesmo modelo de operador (`templates/_operator.tpl`, igual em cada chart): waves −3
(namespace), −2 (OperatorGroup), −1 (Subscription) e ≥ 1 para os CRs. É ele que resolve a
precedência da versão (`operator.channel` do chart, senão `catalogo.canal`).

Para acrescentar um operador ao catálogo: copie `operadores/pipelines/` (o mais simples) para
`operadores/<novo>/`, ajuste `operator` e os templates, e acrescente o bloco `operadores.<novo>` com
`enabled`, `canal` e `syncWave` no catálogo.

## Problemas conhecidos

| Sintoma | Causa | Solução |
|---|---|---|
| Subscription em `BundleUnpackFailed`, job com `invalid username/password` | Sem pull secret da Red Hat | Passo 0 e depois apagar job e installplan (passo 1). |
| Application `hub-acm`/`hub-acs`/`hub-quay` em `SyncFailed` no começo | CRD ainda não instalado | Esperado. O retry resolve em minutos. |
| `hub-*` com `forbidden … openshift-gitops-argocd-application-controller` | Falta o passo 2 | `oc apply -f bootstrap/0-hub/01-argocd-rbac.yaml` |
| QuayRegistry com `ConfigInvalid` ou pods do Quay reiniciando | Secret `quay-config-bundle` ausente ou storage inacessível | Rodar o passo 3. Conferir que a storage account aceita chave de acesso. |
| Pods `Pending` com `Insufficient cpu`/`memory` | Hub pequeno para tudo ligado | Mais workers (`NP_REPLICAS` no `aro-hcp.env` e `az aro hcp cluster nodepool update`) ou desligar um componente. |
| `oc get applications` responde *No resources found* com o ACM instalado | O ACM tem outro CRD `applications` (`app.k8s.io`) | `oc get applications.argoproj.io -n openshift-gitops` |
| `hub-quay` `OutOfSync`, só o QuayRegistry | O operador acrescentou um componente que o chart não declara (no 5.0: `cache`) | Compare `oc get quayregistry registry -n quay-enterprise -o jsonpath='{.spec.components}'` com o chart e declare o que faltar. |
| Senha do admin do Argo CD ou do ACS não funciona | Senha copiada com quebra de linha | Use os comandos `oc extract` do passo 6, que imprimem só a senha. |
| ACS sem o cluster `hub` no console | Job de registro não terminou | `oc logs job/acs-registro-hub -n stackrox` |
| `hub-<operador>` com `defina operator.channel … ou operadores.<nome>.canal` | Operador sem `canal` no catálogo e sem `operator.channel` no chart | Preencher um dos dois. |
| `hub-eso` Healthy, mas stores em `InvalidProviderConfig` com `context deadline exceeded` | NetworkPolicy deny-all do operador sem a regra de saída | Manter `externalSecretsConfig.networkPolicies` no `values.yaml` do ESO. |

## Depois da plataforma

- **Fluxo `main`** (provisionar clusters IPI e importar clusters): [`bootstrap/1-clusters/raiz/root-main.yaml`](../bootstrap/1-clusters/raiz/root-main.yaml)
  e [`docs/main/`](../docs/main/00-visao-geral.md). O `cluster-admin` do passo 2 já cobre o RBAC
  de `bootstrap/1-clusters/raiz/00-rbac-acm.yaml`.
- **Esteira DevOps** (Pipelines no hub, GitOps via ACM no cluster gerenciado): [`devops/README.md`](../devops/README.md).
