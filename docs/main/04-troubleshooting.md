# 4. Troubleshooting

## Operator recusado: "AllNamespaces InstallModeType not supported"

Um `OperatorGroup` **sem** `spec.targetNamespaces` significa modo
**AllNamespaces**. Operadores que só suportam `OwnNamespace` são recusados pelo
OLM com essa mensagem, e a `Subscription` fica sem CSV.

Era o caso do **ExternalDNS Operator** (o cert-manager já vinha com
`targetNamespaces` e por isso subia normalmente). Corrigido no chart:

```yaml
spec:
  targetNamespaces:
    - external-dns-operator
  upgradeStrategy: Default
```

O escopo restrito não limita nada aqui: os operandos e os Secrets `azure.json`
ficam todos em `external-dns-operator`, e o CR `ExternalDNS` é **cluster-scoped**.

Verificar:

```bash
oc get operatorgroup -A -o custom-columns=\
NS:.metadata.namespace,NOME:.metadata.name,ALVOS:.spec.targetNamespaces

oc get subscription -n external-dns-operator -o yaml | grep -A10 conditions
oc get csv -n external-dns-operator
```

Se a `Subscription` já estiver travada, o OperatorGroup corrigido não é aplicado
sozinho — remova a `Subscription` para o OLM reavaliar:

```bash
oc delete subscription external-dns-operator -n external-dns-operator
# o ArgoCD recria na próxima sincronização
```

Ao instalar um operador novo (`05-estender.md`, 5.1), consulte os install modes
suportados antes de decidir o escopo:

```bash
oc get packagemanifest <pacote> -n openshift-marketplace \
  -o jsonpath='{range .status.channels[*].currentCSVDesc.installModes[*]}{.type}={.supported}{"\n"}{end}'
```

## "could not unmarshal InstallConfig: error converting YAML to JSON"

O `install-config.yaml` gerado saiu com YAML inválido. Veja exatamente o que o
chart produziu, com numeração de linha para casar com a mensagem de erro:

```bash
helm template x charts/azure-ipi-cluster -f clusters/<cluster>/values.yaml \
  | python3 -c '
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind") == "Secret" and "install-config.yaml" in d.get("stringData", {}):
        ic = d["stringData"]["install-config.yaml"]
        for i, l in enumerate(ic.split("\n"), 1):
            print("%3d| %s" % (i, l))
        yaml.safe_load(ic)
        print(">>> install-config e YAML valido")
'
```

### Causa mais comum: lista onde o chart espera escalar

`did not find expected ',' or ']'` é o parser topando com um `[`. Acontecia
quando `clusterNetwork`, `machineNetwork` ou `serviceNetwork` eram preenchidos no
formato nativo do install-config (lista) em vez de escalar — o Go interpolava a
estrutura como texto e produzia `- cidr: [map[cidr:10.0.0.0/16]]`.

**Os dois formatos passaram a funcionar**, então isto não deve mais ocorrer:

```yaml
# forma curta
networking:
  clusterNetwork: "10.128.0.0/14"
  hostPrefix: 23
  machineNetwork: "10.0.0.0/16"
  serviceNetwork: "172.30.0.0/16"

# forma do install-config -- equivalente
networking:
  clusterNetwork:
    - cidr: 10.128.0.0/14
      hostPrefix: 23
  machineNetwork:
    - cidr: 10.0.0.0/16
  serviceNetwork:
    - 172.30.0.0/16
```

Se ainda falhar, o comando acima aponta a linha. Suspeitos: valor com `:` ou `#`
sem aspas, ou uma tabulação no lugar de espaços no `values.yaml`.

### Depois de corrigir

O Hive não relê o Secret de install-config sozinho num provisionamento que já
falhou. Siga o roteiro de recriação em
[2.8](02-provisionar-cluster.md#28-descomissionar-um-cluster): pausar o ArgoCD,
apagar o `ClusterDeployment`, esperar o deprovision, e só então recriar.

## `clusterdeploymentvalidators` — "Required value: must specify secrets for Azure access"

```
admission webhook "clusterdeploymentvalidators.admission.hive.openshift.io" denied the request:
ClusterDeployment "meu-cluster" is invalid:
  spec.platform.azure.credentialsSecretRef.name: Required value: must specify secrets for Azure access
  spec.provisioning.sshPrivateKeySecretRef.name: Required value: must specify a name for the ssh private key secret
```

**Não é sobre o conteúdo do Secret.** É sobre o manifesto: o chart renderizou os
dois `name:` **vazios**, e o Hive recusa `...SecretRef` presente sem nome.

```yaml
credentialsSecretRef:
  name: ""          # <- é disto que o webhook reclama
```

Verifique o que o chart produz:

```bash
helm template x charts/azure-ipi-cluster -f clusters/<cluster>/values.yaml \
  | grep -A2 -E 'credentialsSecretRef|sshPrivateKeySecretRef|pullSecretRef'
```

Deve sair `<cluster>-azure-creds` e `<cluster>-pull-secret`. Se sair vazio:

| Causa | Como confirmar |
|---|---|
| `clusterName` vazio ou ausente no values | `grep '^clusterName:' clusters/<cluster>/values.yaml` |
| Bloco `provision.credentials` ausente (values de uma versão anterior) | `grep -A3 '  credentials:' clusters/<cluster>/values.yaml` |
| **O ArgoCD está renderizando um chart mais antigo que o values** | veja abaixo |

O terceiro é o mais traiçoeiro: se o `helm template` local acerta e o ArgoCD
erra, os dois estão em revisões diferentes. Charts anteriores liam
`provision.credentialsSecret`, chave que não existe mais — e uma chave inexistente
renderiza como string vazia, sem erro.

```bash
oc get applications.argoproj.io <app> -n openshift-gitops \
  -o jsonpath='revision desejada: {.spec.source.targetRevision}{"\n"}revision sincronizada: {.status.sync.revision}{"\n"}'
git log --oneline -1 origin/main
```

Se a revisão sincronizada for antiga, force o refresh:

```bash
oc annotate applications.argoproj.io <app> -n openshift-gitops \
  argocd.argoproj.io/refresh=hard --overwrite
```

O chart agora **falha na renderização** com mensagem explícita nesse caso, em vez
de emitir vazio e deixar o webhook do Hive reclamar de longe.

### E se a Credential não tiver chave SSH

O webhook também recusa `sshPrivateKeySecretRef` presente com nome vazio. Se você
não tem (ou não quer) acesso SSH aos nós, omita o bloco inteiro:

```yaml
provision:
  credentials:
    sshPrivateKey: false
```

### `copySshKey` × `sshPrivateKey`

Confusão comum, porque os nomes se parecem:

| Valor | Vale para | O que faz |
|---|---|---|
| `copySshKey` | **só** `mode: externalSecret` | inclui `ssh-privatekey` no `ExternalSecret` gerado. **Ignorado** em `mode: existing` |
| `sshPrivateKey` | os **dois** modos | emite ou omite o bloco `sshPrivateKeySecretRef` no `ClusterDeployment` |

Em `mode: existing`, quem copia a chave é o `preparar-credenciais.sh`. Confirme
que ela chegou:

```bash
oc get secret <cluster>-azure-creds -n <cluster> \
  -o go-template='{{range $k,$v := .data}}{{$k}}{{"\n"}}{{end}}'
```

Devem aparecer `osServicePrincipal.json` e `ssh-privatekey`. Se a segunda não
estiver lá, a Credential do ACM não tem chave SSH — use `sshPrivateKey: false`
ou adicione a chave à Credential no console do ACM.

## O namespace é destruído exatamente quando eu sincronizo

Sintoma preciso: o namespace fica de pé por horas, com as credenciais dentro; no
instante em que a Application sincroniza, ele começa a ser destruído e o
provisionamento não anda.

**Não é o ArgoCD.** Um sync manual só executa `apply`; ele não emite `delete`
para um objeto que está no estado desejado. Quem apaga é um **controlador
reagindo** a algo que o sync criou.

### O suspeito: o `ManagedCluster`

No ACM, o namespace de mesmo nome do cluster **pertence ao ciclo de vida do
`ManagedCluster`**. O `managedcluster-import-controller` é dono dele e o apaga
quando o `ManagedCluster` é rejeitado, perde `hubAcceptsClient`, ou entra em
detach. O chart cria o `ManagedCluster` na wave 2 — depois do Namespace (`-5`) e
do `ClusterDeployment` (`0`). Daí a sequência observada.

A causa mais comum de rejeição neste repo é RBAC: sem `update` em
`managedclusters/accept` (grupo sintético `register.open-cluster-management.io`),
o webhook recusa `hubAcceptsClient: true`.

```bash
./docs/main/scripts/verificar-rbac-acm.sh
```

### Bissecar em um sync

`provision.acmImport.enabled: false` faz o chart emitir **só os objetos do
Hive**, deixando o namespace fora do alcance do controlador do ACM:

```yaml
provision:
  acmImport:
    enabled: false
```

| Emitido | `acmImport: true` | `acmImport: false` |
|---|---|---|
| `Namespace`, `Secret`, `ClusterDeployment`, `MachinePool` | sim | sim |
| `ManagedCluster`, `KlusterletAddonConfig` | sim | **não** |

Commite, sincronize e observe:

```bash
oc get namespace <cluster> -w
```

| Resultado | Conclusão |
|---|---|
| Namespace **sobrevive** e o Hive começa a provisionar | Confirmado: era o ACM reagindo ao `ManagedCluster`. Corrija o RBAC e volte `acmImport` para `true`. |
| Namespace **ainda é destruído** | Não é o ACM. Veja quem emitiu o delete, abaixo. |

> Lembre de voltar `acmImport` para `true` depois. Sem o `ManagedCluster` o
> cluster não é importado no ACM nem registrado no ArgoCD, e nenhuma Application
> de day-2 encontra destino.

### Ver quem emitiu o delete

```bash
# eventos do namespace e do ManagedCluster, em ordem
oc get events -A --sort-by=.lastTimestamp \
  | grep -Ei '<cluster>|managedcluster' | tail -30

# o que o ACM diz do ManagedCluster
oc get managedcluster <cluster> -o yaml | grep -A30 'conditions:'

# logs do controlador que é dono do namespace
oc logs -n multicluster-engine -l app=managedcluster-import-controller-v2 --tail=100 \
  | grep -i '<cluster>'
```

## Isolar o provisionamento do bundle (diagnóstico)

Quando não se consegue determinar quem está mexendo no namespace, vale eliminar
camadas. `bootstrap/1-clusters/raiz/provision-standalone.yaml` substitui a cadeia

```
ApplicationSet main-clusters -> bundle-<cluster> -> provision-<cluster>
```

por **uma** Application aplicada à mão, que por construção **não consegue apagar
nada**: sem `syncPolicy.automated`, sem `prune`, sem `selfHeal` e sem
`resources-finalizer`.

```bash
# 1. desligue a esteira normal, para as duas não brigarem pelos mesmos objetos
oc get applications.argoproj.io -n openshift-gitops \
  -o custom-columns=NOME:.metadata.name,FINALIZERS:.metadata.finalizers
#    se alguma provision-* tiver resources-finalizer, remova ANTES de apagar,
#    senão a deleção cascateia e o Hive destrói o cluster na Azure
oc delete applicationsets.argoproj.io main-clusters -n openshift-gitops --ignore-not-found
oc delete applications.argoproj.io bundle-<cluster> provision-<cluster> \
  -n openshift-gitops --ignore-not-found

# 2. recrie as credenciais (o passo 1 pode ter levado o namespace junto)
./docs/main/scripts/preparar-credenciais.sh <cluster>

# 3. aplique a Application avulsa
sed 's/<CLUSTER>/<cluster>/g' bootstrap/1-clusters/raiz/provision-standalone.yaml | oc apply -f -

# 4. sincronize MANUALMENTE (pela console, ou:)
oc patch applications.argoproj.io provision-standalone-<cluster> -n openshift-gitops \
  --type=merge -p '{"operation":{"sync":{"revision":"main"}}}'

# 5. acompanhe
oc get applications.argoproj.io provision-standalone-<cluster> -n openshift-gitops \
  -o jsonpath='{range .status.conditions[*]}{.type}: {.message}{"\n"}{end}'
oc get namespace <cluster> -w
```

### Como ler o resultado

| O que acontece | Conclusão |
|---|---|
| Namespace criado e **permanece** | O culpado estava na cadeia acima. O suspeito é o `prune` do bundle quando o chart renderiza vazio — ou seja, `provision.enabled: false` no values. |
| Namespace **continua sumindo** | Não é o bundle nem o ApplicationSet. Procure fora do ArgoCD: outro operador, ou uma `Policy` do ACM com `remediationAction: enforce` e `complianceType: mustnothave`. |
| Nada é aplicado, sem erro | O chart renderizou vazio: `provision.enabled` continua `false`. Confirme com `helm template x charts/azure-ipi-cluster -f clusters/<cluster>/values.yaml` |
| Erro de comparação | A mensagem do passo 5 diz qual. `no matches for kind ExternalSecret` = `mode: externalSecret` sem o ESO. |

Se o namespace continuar sumindo, veja quem o apagou:

```bash
oc get events -A --field-selector involvedObject.name=<cluster> --sort-by=.lastTimestamp
oc get policies.policy.open-cluster-management.io -A
```

### Voltar ao normal

```bash
oc delete applications.argoproj.io provision-standalone-<cluster> -n openshift-gitops
oc apply -f bootstrap/1-clusters/raiz/root-main.yaml
```

## `oc get application` diz NotFound, mas a console mostra o objeto

O nome curto `application` é **ambíguo** neste cluster. O ACM instala o CRD
`applications.app.k8s.io` (SIG Apps), e o OpenShift GitOps instala
`applications.argoproj.io`. Quando há empate, o `oc` resolve pela ordem do
discovery — e costuma cair no `app.k8s.io`:

```
Error from server (NotFound): applications.app.k8s.io "provision-x" not found
```

O objeto existe; você consultou o recurso errado. Use sempre o nome qualificado:

```bash
oc get applications.argoproj.io -A
oc get applicationsets.argoproj.io -A
oc delete applications.argoproj.io <nome> -n openshift-gitops
```

Conferir a ambiguidade:

```bash
oc api-resources | grep -i '^application'
```

Todos os comandos e scripts deste repositório usam o nome qualificado por causa
disso.

## Apaguei a Application raiz e nada foi embora

Comportamento esperado, não defeito. O ArgoCD só faz **deleção em cascata**
quando a Application tem o finalizer `resources-finalizer.argocd.argoproj.io`.
Nenhuma Application desta esteira tem — de propósito: a cascata da
`provision-<cluster>` destruiria o `ClusterDeployment`, e o Hive deprovisionaria
o cluster na Azure.

Sem o finalizer, apagar uma Application é uma deleção **não-cascata**: some o
objeto `Application`, ficam todos os recursos que ela gerenciava.

E há um agravante: o **`ApplicationSet main-clusters` continua vivo**. Ele é
quem gera os `bundle-<cluster>`, então recria tudo em segundos. Por isso a ordem
importa — o gerador tem que morrer primeiro.

### Limpeza ordenada

```bash
./docs/main/scripts/limpar-argocd.sh              # só lista (dry-run)
./docs/main/scripts/limpar-argocd.sh --confirmar  # executa
```

A ordem que ele segue:

| # | O quê | Por que nessa ordem |
|---|---|---|
| 1 | `ApplicationSet main-clusters` | senão ele recria os `bundle-*` |
| 2 | `provision-*`, `operators-*`, `certs-*`, `ingress-*`, `dns-*` | filhas antes dos pais |
| 3 | `bundle-*` | |
| 4 | `Application main-bootstrap` | a raiz |
| 5 | `GitOpsCluster`, bindings, placements, `Channel`, `ClusterSecretStore` | o que vinha de `bootstrap/1-clusters/manifestos/` |

**O que o script deliberadamente não toca:** `ClusterDeployment`,
`ManagedCluster`, `MachinePool`, `ManagedClusterSet` e os namespaces dos
clusters. Apagar um `ClusterDeployment` faz o Hive **destruir o cluster na
Azure**, e isso nunca deve ser efeito colateral de "resetar o ArgoCD". Os
clusters continuam de pé e são readotados quando você reaplica o root.

Para descomissionar de verdade, é o procedimento explícito de
[2.8](02-provisionar-cluster.md#28-descomissionar-um-cluster).

### Recomeçar

```bash
oc apply -f bootstrap/1-clusters/raiz/00-rbac-acm.yaml
oc apply -f bootstrap/1-clusters/raiz/root-main.yaml
```

### Se uma Application ficar presa

Quase sempre é finalizer de uma versão anterior do chart. **Confira antes de
forçar:**

```bash
oc get applications.argoproj.io <nome> -n openshift-gitops -o jsonpath='{.metadata.finalizers}{"\n"}'
```

Se aparecer `resources-finalizer.argocd.argoproj.io`, remover o finalizer faz o
objeto sumir **sem** disparar cascata — que é justamente o que você quer aqui:

```bash
oc patch applications.argoproj.io <nome> -n openshift-gitops \
  --type=merge -p '{"metadata":{"finalizers":null}}'
```

> Não faça isso em uma Application que você pretende manter: sem o finalizer o
> ArgoCD perde o vínculo de limpeza dela.

## "Resource /Namespace/&lt;cluster&gt; is missing, it might have been deleted"

Essa mensagem do ArgoCD significa **"declarado no Git, ausente no cluster"**. Ela
não diz se o objeto foi apagado ou se nunca chegou a ser criado — e os dois casos
têm causas bem diferentes. Descubra qual é:

```bash
# existe? está terminando?
oc get namespace <cluster> -o jsonpath='{.status.phase} {.metadata.deletionTimestamp}{"\n"}' 2>&1

# alguém apagou? (o evento fica ~1h)
oc get events -A --field-selector reason=Killing,involvedObject.name=<cluster> 2>/dev/null

# o ArgoCD registrou prune/delete no histórico?
oc get applications.argoproj.io provision-<cluster> -n openshift-gitops \
  -o jsonpath='{.status.operationState.message}{"\n"}'
```

### Se nunca foi criado

A sincronização está falhando antes de chegar na wave `-5`. Rode o diagnóstico —
as causas mais comuns são `mode: externalSecret` sem o ESO, `provision.enabled:
false` e `<PREENCHER>` restante:

```bash
./docs/main/scripts/diagnosticar.sh <cluster>
```

### Se foi apagado — era este defeito, corrigido agora

Até o commit anterior, a Application `provision-<cluster>` carregava
`resources-finalizer.argocd.argoproj.io`. A cadeia era:

1. `bundle-<cluster>` sincroniza com `prune: true`;
2. se o bundle deixasse de emitir `provision-<cluster>` — `provision.enabled`
   voltando a `false`, uma edição no values, um erro de renderização — o ArgoCD
   **prunava** essa Application;
3. apagar uma Application **com** `resources-finalizer` dispara **deleção em
   cascata** de tudo que ela gerencia: Namespace, ClusterDeployment, MachinePool,
   ManagedCluster;
4. o Hive, ao ver o `ClusterDeployment` sumir, roda um job de **deprovision** que
   destrói o cluster na Azure.

O `Prune=false` que o Namespace já tinha **não protege disso**. São duas opções
diferentes, e essa é a distinção que faltava:

| Sync option | Protege de |
|---|---|
| `Prune=false` | remoção quando o objeto sai do estado desejado, **durante um sync** |
| `Delete=false` | remoção na **deleção em cascata** da Application |

**Correção aplicada:**

- `resources-finalizer` removido de `provision-<cluster>`. O pior caso agora é
  orfandade — a Application some, o cluster continua de pé — o que se recupera
  reaplicando o values. Antes, o pior caso era perder o cluster.
- `Prune=false,Delete=false` em Namespace, ClusterDeployment, MachinePool,
  ManagedCluster e KlusterletAddonConfig.
- Novo `provision.preserveOnDelete`, que passa `spec.preserveOnDelete: true` ao
  `ClusterDeployment`: mesmo apagado, o Hive não destrói a infraestrutura na
  Azure. Camada extra, opcional.

Se o namespace já foi destruído, recrie as credenciais e deixe o ArgoCD refazer:

```bash
./docs/main/scripts/preparar-credenciais.sh <cluster>
oc annotate applications.argoproj.io provision-<cluster> -n openshift-gitops \
  argocd.argoproj.io/refresh=hard --overwrite
```

Se o cluster chegou a existir na Azure e foi deprovisionado, não há o que
recuperar — o provisionamento recomeça do zero.

### Se o namespace está preso em `Terminating`

```bash
oc get namespace <cluster> -o jsonpath='{.spec.finalizers}{"\n"}'
oc api-resources --verbs=list --namespaced -o name \
  | xargs -n1 oc get -n <cluster> --no-headers --ignore-not-found 2>/dev/null | head
```

Quase sempre é um `ClusterDeployment` com o finalizer do Hive esperando o job de
deprovision terminar. Acompanhe antes de forçar:

```bash
oc logs -n <cluster> -l hive.openshift.io/job-type=deprovision -f
```

## Comecei por aqui: o cluster não sai do lugar

```bash
./docs/main/scripts/diagnosticar.sh <nome-do-cluster>
```

Percorre a cadeia inteira e diz onde ela parou:

```
ApplicationSet -> bundle-<cluster> -> provision-<cluster> -> Namespace
  -> ExternalSecrets -> ClusterDeployment -> ManagedCluster -> registro no ArgoCD
```

As causas que respondem pela maioria dos "não cria nem o namespace", em ordem
de frequência:

### 1. `mode: externalSecret` sem o External Secrets Operator

```bash
oc get crd externalsecrets.external-secrets.io
```

Se não existir e o values estiver com `mode: externalSecret`, **é esta a causa**.
O ArgoCD não consegue nem comparar o estado desejado:

```
Failed to compare desired state to live state: ...
  no matches for kind "ExternalSecret" in version "external-secrets.io/v1"
```

A Application inteira vai a `ComparisonError` e **nada** é aplicado — nem o
`Namespace`, que está no mesmo chart. Daí o "fica parado e não cria nem o
namespace".

Correção:

```yaml
provision:
  credentials:
    mode: existing
```

```bash
./docs/main/scripts/preparar-credenciais.sh <cluster>
git commit -am "credenciais em modo existing" && git push origin main
```

### 2. `provision.enabled` continua `false`

De longe a mais comum. Com o interruptor em `false` o chart **não emite objeto
nenhum** — nem a Application filha, nem o Namespace. E não há erro: o
`bundle-<cluster>` fica verde, com zero recursos, o que parece sucesso.

```bash
grep -A1 '^provision:' clusters/<cluster>/values.yaml
```

```yaml
provision:
  enabled: true      # <-- sem isto, nada acontece
```

Confirme sem sair da sua máquina — saída vazia significa que nada seria aplicado:

```bash
helm template x charts/cluster-bundle -f clusters/<cluster>/values.yaml
```

### 3. Sobrou algum `<PREENCHER>`

Aí a renderização **falha de propósito**, e o Namespace faz parte do mesmo chart
— por isso nem ele é criado:

```
Cluster "meu-cluster-01": 6 valor(es) ainda por preencher em clusters/meu-cluster-01/values.yaml:
  - provision.azure.baseDomainResourceGroupName
  - provision.azure.computeSubnet
  - provision.azure.controlPlaneSubnet
  - provision.azure.networkResourceGroupName
  - provision.credentials.sourceSecret
  - provision.networking.machineNetwork
```

Na interface do ArgoCD isso aparece como `ComparisonError` em
`provision-<cluster>`, e a mensagem fica escondida em `.status.conditions`:

```bash
oc get applications.argoproj.io provision-<cluster> -n openshift-gitops \
  -o jsonpath='{.status.conditions}' | python3 -m json.tool
```

Mais rápido é reproduzir localmente:

```bash
helm template x charts/azure-ipi-cluster -f clusters/<cluster>/values.yaml
```

### 4. O nome do diretório não bate com `clusterName`

O ApplicationSet nomeia a Application pelo **diretório** (`bundle-{{path.basename}}`),
mas os charts usam `clusterName` para namespace e objetos. Se divergirem, você
procura um namespace com um nome e ele é criado com outro.

```bash
basename $(dirname clusters/<cluster>/values.yaml)
grep '^clusterName:' clusters/<cluster>/values.yaml
```

### 5. O commit não está na branch que o generator lê

```bash
oc get applicationsets.argoproj.io main-clusters -n openshift-gitops \
  -o jsonpath='{.spec.generators[0].git.revision}{"\n"}'
git log --oneline -1 origin/main
```

O generator lê `clusters/*/values.yaml` da branch `main`. Um commit em `main`
não é enxergado.

### 6. RBAC

```bash
oc auth can-i create namespaces \
  --as=system:serviceaccount:openshift-gitops:openshift-gitops-argocd-application-controller
```

Se der `no`, é a seção abaixo.

## "one or more synchronization tasks completed unsuccessfully" — `is forbidden`

O sintoma mais comum logo depois de aplicar `root-main.yaml`:

```
channels.apps.open-cluster-management.io is forbidden: User
  "system:serviceaccount:openshift-gitops:openshift-gitops-argocd-application-controller"
  cannot create resource "channels" in namespace "cluster-gitops-repo"

managedclustersets/bind.apps "global-clusters" is forbidden: user ... is not
  allowed to bind cluster set "global-clusters"

managedclustersets.cluster.open-cluster-management.io "global-clusters" is
  forbidden: User ... cannot patch resource "managedclustersets" at the cluster scope
```

**Causa:** o passo [1.6](01-pre-requisitos.md#16-dar-ao-argocd-permissão-sobre-as-apis-do-acm-e-do-hive)
não foi executado. A ServiceAccount do ArgoCD não tem RBAC para as APIs do ACM.

**Correção:**

```bash
oc apply -f bootstrap/1-clusters/raiz/00-rbac-acm.yaml
```

Depois force a re-sincronização (o ArgoCD já está tentando de novo com backoff,
mas isso acelera):

```bash
oc annotate applications.argoproj.io main-bootstrap -n openshift-gitops \
  argocd.argoproj.io/refresh=hard --overwrite
```

Note que os três erros são de naturezas diferentes e todos são cobertos pelo
mesmo `ClusterRole`:

| Erro | Regra que resolve |
|---|---|
| `cannot create resource "channels"` | `apiGroups: [apps.open-cluster-management.io]` |
| `not allowed to bind cluster set` | `resources: [managedclustersets/bind]`, verbo `create` |
| `cannot patch resource "managedclustersets"` | `resources: [managedclustersets]`, verbo `patch` |

O segundo não é um erro de RBAC comum: quem nega é o webhook
`managedclustersetbindingvalidators`, que faz um `SubjectAccessReview` no
subrecurso virtual `managedclustersets/bind`. Dar `patch` em `managedclustersets`
**não** basta — a regra do subrecurso é obrigatória.

### "managedclusters/accept continua sem update" — provavelmente é o comando

Se você checou com:

```bash
oc auth can-i update managedclusters.register.open-cluster-management.io/accept --as="$SA"
```

o `no` é **falso negativo**. Esse comando não checa o que você pensa:

1. o `kubectl` trata o que vem depois da `/` como **nome do objeto**, não como
   subrecurso — a checagem vira "posso dar update no ManagedCluster chamado
   `accept`?", que o `ClusterRole` de fato não permite;
2. com `--subresource=accept`, o restmapper resolve `managedclusters` para o
   grupo real `cluster.open-cluster-management.io` — mas o webhook checa o grupo
   **`register.open-cluster-management.io`**, que é sintético e não existe na API
   de discovery.

Use o script, que monta a `SubjectAccessReview` igual ao webhook:

```bash
./docs/main/scripts/verificar-rbac-acm.sh
```

Ou, na mão:

```bash
oc create -f - -o jsonpath='{.status.allowed}{"\n"}' <<'YAML'
apiVersion: authorization.k8s.io/v1
kind: SubjectAccessReview
spec:
  user: system:serviceaccount:openshift-gitops:openshift-gitops-argocd-application-controller
  groups:
    - system:serviceaccounts
    - system:serviceaccounts:openshift-gitops
    - system:authenticated
  resourceAttributes:
    group: register.open-cluster-management.io
    resource: managedclusters
    subresource: accept
    verb: update
YAML
```

Precisa imprimir `true`.

As três checagens que **só** funcionam por `SubjectAccessReview`:

| Grupo | Recurso | Subrecurso | Verbo | Exigido por |
|---|---|---|---|---|
| `register.open-cluster-management.io` | `managedclusters` | `accept` | `update` | `hubAcceptsClient: true` |
| `cluster.open-cluster-management.io` | `managedclustersets` | `bind` | `create` | `ManagedClusterSetBinding` |
| `cluster.open-cluster-management.io` | `managedclustersets` | `join` | `create` | label `clusterset` no `ManagedCluster` |

(Atributos conferidos em `open-cluster-management-io/ocm`,
`pkg/registration/webhook/v1/managedcluster_validating.go` e
`pkg/registration/webhook/v1beta2/managedclustersetbinding_validating.go`.)

Se a `SubjectAccessReview` realmente retornar `false`, aí sim é RBAC:

### O erro persiste depois de aplicar o RBAC

```bash
SA=system:serviceaccount:openshift-gitops:openshift-gitops-argocd-application-controller
oc auth can-i create managedclustersets.cluster.open-cluster-management.io/bind --as="$SA"
oc get clusterrolebinding openshift-gitops-acm-manager -o yaml
```

Se o `can-i` responde `no` com o binding presente, verifique
`ARGOCD_CLUSTER_CONFIG_NAMESPACES` no Subscription do operador — instâncias fora
dessa lista não recebem permissões de escopo de cluster e o operador pode
reconciliar por cima do binding.

### O `Channel` é mesmo necessário?

`bootstrap/1-clusters/manifestos/channel.yaml` pertence ao modelo de aplicação por *subscription* do
ACM e **não é consumido por nada** neste fluxo, que é todo ArgoCD. Se você não
usa o modelo de subscription do ACM, pode remover `bootstrap/1-clusters/manifestos/channel.yaml` e
`bootstrap/1-clusters/manifestos/00-namespaces.yaml` da branch — um erro a menos e uma permissão a
menos. Foram mantidos por virem do fluxo original em `main`.


## EMERGÊNCIA — o LB do IngressController `default` virou público

**Sintoma:** cluster privado, o IP do Load Balancer do router `default` mudou,
a console ficou inacessível pelo endereço interno.

```bash
oc get ingresscontroller default -n openshift-ingress-operator \
  -o jsonpath='{.spec.endpointPublishingStrategy.loadBalancer.scope}{"\n"}'
oc get svc router-default -n openshift-ingress \
  -o jsonpath='{.metadata.annotations}{"\n"}' | tr ',' '\n' | grep -i internal
```

Se o `scope` estiver `External` (ou vazio), foi isto.

### Recuperação

```bash
# 1. impedir que o ArgoCD reaplique enquanto você conserta
oc patch applications.argoproj.io ingress-<cluster> -n openshift-gitops \
  --type=merge -p '{"spec":{"syncPolicy":{"automated":null}}}'

# 2. restaurar (roda em dry-run primeiro; --confirmar executa)
oc login <api-do-spoke>
./docs/main/scripts/restaurar-ingress-default.sh
./docs/main/scripts/restaurar-ingress-default.sh --confirmar
```

O script faz o patch de `scope` para `Internal` e **deleta o Service
`router-default`** — necessário porque o operator não converte um LB público
existente em interno; ele precisa recriar o Service já com a anotação
`azure-load-balancer-internal`. O IP resultante é **diferente**, então o
registro `*.apps` na Private DNS Zone precisa ser atualizado.

### Causa

A versão anterior de `charts/ingress-controllers/templates/00-default-route-selector.yaml`
declarava **apenas** `spec.routeSelector`, contando com o `ServerSideApply` para
preservar o resto do spec. Basta um caminho de aplicação que grave o objeto
inteiro — client-side apply, o fallback `Replace` do ArgoCD, ou um `oc apply -f`
manual do arquivo — para que `spec.endpointPublishingStrategy` seja apagado. O
ingress-operator então o recria com o padrão dele, que é
`LoadBalancerService` de escopo **External**.

Corrigido: o manifesto passa a declarar `endpointPublishingStrategy` com
`scope` vindo de `ingress.default.scope` (padrão `Internal`), e leva
`Prune=false,Delete=false` além do `ServerSideApply`. Assim o objeto está
correto sob qualquer estratégia de aplicação, e nem um prune nem uma deleção em
cascata da Application podem removê-lo.

## Liguei `enabled: true` e nada acontece

O sintoma é sempre o mesmo: o `bundle-<cluster>` fica **`Synced/Healthy`**, não
há erro em lugar nenhum e a Application filha simplesmente não existe. Isso
acontece porque as filhas são condicionais — sem o `enabled`, não sobra objeto
para ficar `OutOfSync`.

Comece pelo script, que compara o arquivo em disco, o que o Helm lê e o que o
ArgoCD leu de fato:

```bash
./docs/main/scripts/verificar-values.sh <cluster>
```

### Causa 0 — uma linha `---` no meio do `values.yaml`

**A causa mais silenciosa de todas.** `---` inicia um **segundo documento YAML**,
e o Helm carrega apenas o **primeiro**. Tudo abaixo dessa linha é ignorado — sem
erro, sem aviso, sem log.

```yaml
certManager:
  enabled: true
---                    # <-- daqui para baixo o Helm NÃO enxerga nada
ingress:
  enabled: true        # invisível: o chart usa o default do próprio chart (false)
```

O sintoma é duplo e confunde: a Application do bloco perdido **não é criada**
(ou, se já existia, passa a renderizar zero objetos) e o bundle continua
`Synced/Healthy`, porque está coerente com o que conseguiu ler.

> **Se a Application já existia**, o efeito é destrutivo: os objetos que ela
> gerenciava somem do manifesto e o `prune` os **apaga do cluster**. Foi assim
> que o `IngressController/default` de um cluster privado foi deletado — o
> ingress-operator o recriou do zero, com Load Balancer **público** e sem
> `routeSelector`, derrubando o acesso interno à console.

Detecte com o script (passo 1) ou direto:

```bash
grep -n '^---$' clusters/<cluster>/values.yaml
```

Para separar seções visualmente, use **apenas comentários** (`#`). Nunca `---`.

### Causa 1 — o interruptor de topo continuou `false`

Vários blocos têm **dois níveis** de `enabled`, e só o de topo decide se a
Application é criada:

```yaml
ingress:
  enabled: true       # <-- ESTE cria a Application ingress-<cluster>
  private:
    enabled: true     # já vem true no template -- não é o que faltava
  public:
    enabled: true     # idem
```

O mesmo vale para `externalDNS`. Como os aninhados já vêm `true` de fábrica, é
fácil abrir o bloco, ver `true` e concluir que está tudo ligado.

### Causa 2 — chave duplicada no `values.yaml`

Um segundo `ingress:` (ou `certManager:`, `externalDNS:`…) mais abaixo no
arquivo **substitui inteiramente** o primeiro — o YAML aceita sem reclamar e a
última ocorrência vence. Costuma acontecer depois de colar um bloco novo no fim
do arquivo. O passo 1 do script aponta as linhas.

### Causa 3 — o ArgoCD não está lendo o seu `values.yaml`

Compare os passos 2 e 3 do script. Se divergirem, o arquivo do cluster não
entrou no merge e o bundle renderizou os defaults do chart. Confirme qual
arquivo a Application está carregando:

```bash
oc get applications.argoproj.io bundle-<cluster> -n openshift-gitops \
  -o jsonpath='{.spec.source.helm}{"\n"}'
```

`valueFiles` tem que resolver para `../../clusters/<cluster>/values.yaml` e
`global.valuesPath` para `clusters/<cluster>/values.yaml`.

> Desde a correção dos defaults inertes, esse caso **falha alto**: o chart
> `cluster-bundle` aborta o render com `clusterName vazio` ou `INCOERENTE:
> clusterName=... mas global.valuesPath=...`, em vez de renderizar em silêncio o
> values de outro cluster. Se você vê essa mensagem na Application, é aqui.

### Causa 4 — o commit não está na revisão que o generator lê

O ApplicationSet lê a branch `main`. Confirme que o commit chegou lá
(`git log origin/main -1`) e force um refresh:

```bash
oc annotate applications.argoproj.io bundle-<cluster> -n openshift-gitops \
  argocd.argoproj.io/refresh=hard --overwrite
```

## As Applications de day-2 estão em erro "Cluster not found"

**Esperado** enquanto o cluster não terminou de ser provisionado e registrado.
Cada Application filha tem `retry` (5 tentativas, backoff até 10m) e se resolve
sozinha. Se persistir depois do cluster estar `Available`:

```bash
oc get gitopscluster -n openshift-gitops
oc get managedcluster <cluster> --show-labels | grep replicate-to-argocd
oc get secret -n openshift-gitops -l argocd.argoproj.io/secret-type=cluster
```

Sem `apps.open-cluster-management.io/replicate-to-argocd=true` no `ManagedCluster`,
o `GitOpsCluster` não cria o Secret e o ArgoCD não enxerga o cluster.

## O cluster subiu mas nunca aparece no ArgoCD (clusterset)

Depois de `GitOpsCluster` e label `replicate-to-argocd`, o terceiro motivo é o
`ManagedClusterSet`:

```bash
oc get managedcluster <cluster> --show-labels | tr ',' '\n' | grep clusterset
oc get managedclustersetbinding -n openshift-gitops
oc get placementdecision -n openshift-gitops -l cluster.open-cluster-management.io/placement=all-managed-clusters -o yaml
```

| Situação | Causa |
|---|---|
| label `clusterset` ausente | `helm template` foi renderizado antes do mapeamento existir |
| label aponta para um set inexistente | nome errado em `clusterSets.byEnv` — confira com `oc get managedclusterset` |
| set existe, mas sem `ManagedClusterSetBinding` em `openshift-gitops` | falta aplicar `bootstrap/1-clusters/manifestos/03-cluster-set-bindings.yaml` |
| `PlacementDecision` vazia | a Placement não enxerga o set: é sempre um dos dois casos acima |

Uma Placement sem `spec.clusterSets` seleciona a partir de **todos** os sets
vinculados ao seu namespace. Se o binding não existe, o set é invisível para ela
— e o cluster nunca vira destino no ArgoCD.

## O `helm template` falha com "ManagedClusterSet indefinido"

```
ManagedClusterSet indefinido para o cluster "azr-main-prod-01".
  labels.env = "sandbox"
  clusterSets.byEnv nao tem essa chave e clusterSets.default esta vazio.
```

É proposital: sem clusterset o cluster seria provisionado e ficaria órfão do
ArgoCD. Escolha uma saída:

```yaml
labels:
  env: "prod"              # 1. use um env já mapeado
# ou
clusterSets:
  byEnv:
    sandbox: non-pro       # 2. mapeie o env novo
# ou
clusterSet: "non-pro"      # 3. force o set, ignorando o mapa
```

## O ApplicationSet não gerou nada

```bash
oc get applicationsets.argoproj.io main-clusters -n openshift-gitops -o yaml | grep -A20 status
oc logs -n openshift-gitops deploy/openshift-gitops-applicationset-controller
```

Confira: o arquivo é exatamente `clusters/<nome>/values.yaml`, o `revision` do
generator é `main` e a branch foi empurrada.

## Nada é aplicado mesmo com o bundle sincronizado

Provavelmente todos os `enabled` continuam `false`. Confirme localmente:

```bash
helm template x charts/cluster-bundle -f clusters/<cluster>/values.yaml
```

Saída vazia = nenhuma camada habilitada.

## O ClusterDeployment não acha as credenciais (`mode: existing`)

```bash
oc get secret -n <cluster> | grep -E 'azure-creds|pull-secret'
oc get clusterdeployment <cluster> -n <cluster> -o yaml | grep -A20 conditions
```

Se os Secrets não estiverem lá, rode o preparo — é idempotente:

```bash
./docs/main/scripts/preparar-credenciais.sh <cluster>
```

O Hive só lê Secrets do namespace do `ClusterDeployment`; um Secret na
namespace da Credential compartilhada não serve.

Rodar de novo também é como se propaga a **rotação do Service Principal**: o
script sobrescreve os Secrets a partir da Credential atual do ACM.

## As credenciais não aparecem no namespace do cluster (`mode: externalSecret`)

```bash
oc get externalsecret -n <cluster>
oc describe externalsecret <cluster>-azure-creds -n <cluster>
oc get clustersecretstore acm-credentials-hub -o yaml | grep -A5 conditions
oc logs -n <ns-do-eso> deploy/external-secrets -f
```

| `STATUS` do ExternalSecret | Causa |
|---|---|
| `SecretSyncedError` + `key not found` | `sourceSecret` não existe, ou está noutro namespace |
| `SecretSyncedError` + `forbidden` | o `Role` do passo 1.4 não cobre o namespace certo |
| `InvalidProviderConfig` no store | `remoteNamespace` / `caProvider.namespace` divergem do namespace real |
| nada acontece, sem evento | ESO não instalado: `oc get crd externalsecrets.external-secrets.io` |

Os quatro pontos `# <<< NAMESPACE` de `bootstrap/1-clusters/manifestos/05-acm-credentials-store.yaml`
precisam apontar todos para o **mesmo** namespace, e ele precisa ser igual a
`provision.credentials.sourceNamespace` do values do cluster.

Confirme as chaves da Credential de origem — os nomes têm que bater com o que o
template espera (`osServicePrincipal.json`, `pullSecret`, `ssh-privatekey`):

```bash
oc get secret <credential> -n <ns> -o jsonpath='{.data}' | python3 -m json.tool | grep '":'
```

Se a Credential não tiver `ssh-privatekey`, use `copySshKey: false`.

## O ClusterDeployment reclama de secret ausente logo no início

Normal e transitório. O ArgoCD aplica o `ExternalSecret` (wave -3) e o
`ClusterDeployment` (wave 0) em sequência, mas quem materializa o Secret é o ESO,
de forma assíncrona. O Hive reconcilia sozinho assim que o Secret aparece —
questão de segundos. Só investigue se persistir:

```bash
oc get secret -n <cluster> | grep -E 'azure-creds|pull-secret'
```

## O provisionamento falha

```bash
oc get clusterdeployment <cluster> -n <cluster> -o yaml | grep -A30 conditions
oc get pods -n <cluster>
oc logs -n <cluster> -l hive.openshift.io/job-type=provision -c hive
```

Causas frequentes:

| Sintoma | Causa |
|---|---|
| `AuthenticationFailure` | Service Principal sem papel `Contributor`, ou secret expirado |
| erro de quota | cota de vCPU insuficiente na região |
| `subnet not found` | `controlPlaneSubnet`/`computeSubnet` errados, ou VNet noutro RG |
| timeout de bootstrap | `outboundType: UserDefinedRouting` sem rota de saída na subnet |
| `pull secret` inválido | passo 1.4 não executado, ou Secret sem `.dockerconfigjson` |

Para recomeçar do zero: `provision.enabled: false`, commite, espere o Hive limpar,
corrija os valores e volte para `true`.

## O ArgoCD fica revertendo o ClusterDeployment

O Hive escreve em `spec.installed` e `spec.clusterMetadata`. A Application de
provisionamento já traz `ignoreDifferences` para esses campos. Se apareceu campo
novo, adicione em `charts/cluster-bundle/templates/00-provision-app.yaml`.

## O Certificate fica em `False / DoesNotExist`

```bash
oc describe certificate <nome> -n <namespace>
oc get challenges -A
oc logs -n cert-manager deploy/cert-manager -f
```

- **Challenge parado em `pending`** — o Service Principal não tem
  `DNS Zone Contributor` na zona pública, ou `azuredns-config` está errado.
- **Wildcard privado (`*.pri.example.com`) falhando** — confirme que o
  subdomínio não está delegado publicamente:

  ```bash
  dig +short NS pri.example.com     # não deve retornar nada
  dig +short TXT _acme-challenge.pri.example.com
  ```

  O TXT precisa ser gravado na zona **pública** `example.com`. Se
  `pri.example.com` estiver delegado a outro servidor, o Let's Encrypt procura o
  TXT lá e não encontra.
- **`propagation check failed`** / **`Waiting for DNS-01 challenge propagation`**
  — em cluster privado o resolver do pod é o DNS interno do OpenShift, que
  encaminha para o DNS da VNet e enxerga a **Private** DNS Zone; a auto-checagem
  do cert-manager consulta o servidor errado e nunca acha o TXT.

  Isto **já vem resolvido pelo chart**: `certManager.operatorConfig` aplica no CR
  `CertManager/cluster` os argumentos `--dns01-recursive-nameservers-only` e
  `--dns01-recursive-nameservers`. Confirme que o override chegou:

  ```bash
  oc get certmanager cluster -o jsonpath='{.spec.controllerConfig.overrideArgs}'
  oc get deploy cert-manager -n cert-manager -o yaml | grep dns01
  ```

  Se o `oc get certmanager` não mostrar os argumentos, a Application de
  cert-manager não sincronizou a wave `-1` — ressincronize. Se mostrar mas o
  deployment não, o operator ainda não reconciliou (ele reinicia o deployment;
  aguarde ou `oc rollout status deploy/cert-manager -n cert-manager`).

  Se a rede do `<nome-do-projeto/cliente>` bloqueia saída em 53/udp para a internet, os resolvers
  públicos padrão (`1.1.1.1`, `8.8.8.8`) não respondem — troque a lista em
  `certManager.operatorConfig.controller.overrideArgs` por um resolver interno
  que enxergue a zona **pública**.

- **Cota do Let's Encrypt** — 50 certificados por domínio por semana. Use o
  servidor de staging enquanto testa.

## Máquina nova falha com `ResourceNotFound: virtualNetworks/<infraID>-vnet`

```
failed to create nic ...: subnet meu-cluster-a1b2c-worker-subnet not found:
The Resource 'Microsoft.Network/virtualNetworks/meu-cluster-a1b2c-vnet'
under resource group 'meu-cluster-a1b2c-rg' was not found
```

Os nomes citados (`<infraID>-vnet`, `<infraID>-worker-subnet`, `<infraID>-rg`)
são os que o **instalador criaria** se o cluster tivesse VNet própria. Num
cluster com **VNet pré-existente** eles não existem.

**Causa:** o `install-config` só vale na **instalação**. Depois dela, quem gera
os MachineSets do cluster gerenciado é o **MachinePool**, e o Hive monta o
`providerSpec` a partir do que está declarado **nele** — não do install-config.
Sem os campos de rede no MachinePool, ele assume a nomenclatura padrão.

O sintoma só aparece quando um MachineSet é **regenerado** (autoscaling, recriação
do pool). Enquanto os MachineSets originais do instalador estiverem intactos,
eles carregam a rede correta e nada falha — o que torna o problema tardio e
confuso.

**Correção** — o chart declara os três campos quando `provision.azure.virtualNetwork`
está preenchido:

```yaml
platform:
  azure:
    networkResourceGroupName: rg-rede
    virtualNetwork: vnet-hub
    computeSubnet: subnet-worker   # computeSubnet, NAO subnet
    outboundType: Loadbalancer
```

> **`spec.platform` é IMUTÁVEL.** Um MachinePool já existente não aceita patch
> nesses campos — o webhook responde `field is immutable`. Corrigir exige
> **recriar** o objeto, e o Hive tem finalizer nele: deletar sem cuidado remove
> os MachineSets do cluster gerenciado e, com eles, os nós. O procedimento
> seguro é remover o finalizer primeiro, deletar, confirmar que os MachineSets
> continuam de pé, e só então deixar o ArgoCD recriar:
>
> ```bash
> oc patch machinepools.hive.openshift.io <cluster>-worker -n <cluster> \
>   --type=merge -p '{"metadata":{"finalizers":null}}'
> oc delete machinepools.hive.openshift.io <cluster>-worker -n <cluster>
> # confira no spoke que os MachineSets sobreviveram, ANTES de sincronizar
> ```
>
> Para clusters novos isso não ocorre: o chart já emite a rede no primeiro apply.

> **O nome do campo muda conforme o objeto**: o install-config usa
> `computeSubnet`, o `providerSpec` do MachineSet usa `subnet`, e o CRD do
> MachinePool usa `computeSubnet`. Errar não gera erro — o Kubernetes descarta
> em silêncio o campo que o CRD não conhece. Confirme o que a sua versão aceita:
> `oc explain machinepool.spec.platform.azure`

Confirme no hub, depois do sync:

```bash
oc get machinepools.hive.openshift.io <cluster>-worker -n <cluster> \
  -o jsonpath='{.spec.platform.azure}{"\n"}'
```

> Se os campos não aparecerem depois de aplicados, verifique se o CRD do Hive
> os aceita — o Kubernetes **descarta silenciosamente** campos que o CRD não
> conhece:
> `oc explain machinepool.spec.platform.azure`

## O autoscaling não cria nada (Application existe, cluster não escala)

**Primeiro, confirme o modo.** Em cluster provisionado pelo ACM/Hive — o caso
desta esteira — o autoscaling **não** se configura criando `MachineAutoscaler`
no cluster gerenciado. Quem manda nos MachineSets do spoke é o **MachinePool do
Hive**, no hub. Declarar `spec.autoscaling` nele faz o próprio Hive criar, no
cluster gerenciado, o `ClusterAutoscaler` e um `MachineAutoscaler` por
MachineSet.

```yaml
autoscaling:
  enabled: true
  mode: machinePool     # padrão; ACM/Hive
  minReplicas: 3        # totais do pool; o Hive reparte entre as zonas
  maxReplicas: 9
```

Com `mode: machinePool` a Application `autoscale-<cluster>` **não é criada** —
não há nada a aplicar no spoke. Verifique pelo MachinePool, no hub:

```bash
# HUB
oc get machinepool <cluster>-worker -n <cluster> \
  -o jsonpath='{.spec.autoscaling}{"\n"}{.spec.replicas}{"\n"}'
```

E o resultado, no spoke — objetos criados **pelo Hive**:

```bash
# SPOKE
oc get clusterautoscaler
oc get machineautoscaler -n openshift-machine-api
```

> `spec.replicas` e `spec.autoscaling` são **mutuamente exclusivos** no Hive: o
> webhook recusa o MachinePool com os dois. Com o autoscaling ligado,
> `provision.compute.replicas` deixa de valer.

### Modo `spoke` (cluster sem Hive)

Só nesse modo o chart `cluster-autoscaling` é usado. Aí sim é preciso listar os
MachineSets, e o `ClusterAutoscaler` de nome `default` apenas **liga** o
autoscaler: quem escala é o `MachineAutoscaler`, um por MachineSet. Com
`autoscaling.machineSets` vazio o chart **falha o render**.

```bash
# no SPOKE
oc get clusterautoscaler                      # deve existir o "default"
oc get machineautoscaler -n openshift-machine-api   # um por MachineSet
```

Se o `default` existe e não há `MachineAutoscaler`, é a lista vazia.

### Como preencher

Os MachineSets só existem **depois** do cluster provisionado, e o nome inclui um
hash gerado na instalação:

```bash
oc get machineset -n openshift-machine-api
# meu-cluster-ab12c-worker-brazilsouth1
# meu-cluster-ab12c-worker-brazilsouth2
# meu-cluster-ab12c-worker-brazilsouth3
```

```yaml
autoscaling:
  enabled: true
  machineSets:
    - name: meu-cluster-ab12c-worker-brazilsouth1
      minReplicas: 2
      maxReplicas: 6
```

O chart valida `<PREENCHER>` esquecido e `minReplicas > maxReplicas`.

> O nome do `MachineAutoscaler` **tem que ser idêntico ao do MachineSet**. Se
> não bater, o objeto é criado e fica inerte — o `scaleTargetRef` aponta para
> algo que não existe. Confira com:
> `oc describe machineautoscaler <nome> -n openshift-machine-api`

### Escalou mas os nós não sobem

Verifique a cota da Azure e os eventos do autoscaler:

```bash
oc -n openshift-machine-api logs deploy/cluster-autoscaler-default --tail=50
oc get machines -n openshift-machine-api
oc get events -n openshift-machine-api --sort-by=.lastTimestamp | tail -20
```

## O IngressController fica `Degraded`

```bash
oc get ingresscontroller <nome> -n openshift-ingress-operator -o yaml | grep -A30 conditions
oc get svc -n openshift-ingress
```

- **`SecretNotFound`** — o `Certificate` ainda não emitiu. É transitório: o
  IngressController se recupera sozinho quando o Secret aparece em `openshift-ingress`.
- **LB sem IP** — na Azure, o Internal LB precisa de subnet com espaço livre;
  confira também as quotas de Public IP para o LB externo.

## Uma Route foi para o router errado

```bash
oc get route <rota> -n <ns> -o jsonpath='{.status.ingress[*].routerName}'; echo
oc get route <rota> -n <ns> --show-labels
```

| `routerName` observado | Causa |
|---|---|
| `default` (esperava `private-<cluster>`) | label `ingress-type` ausente ou com valor errado |
| `default` **e** `private-<cluster>` | `ingress.default.isolateByLabel` está `false` |
| nenhum | o `domain` do IngressController não bate com o host da rota |

> Os IngressControllers adicionais chamam-se `private-<cluster>` e
> `public-<cluster>` — o `clusterName` entra no nome. Consequência: o Service do
> router é `router-public-<cluster>` em `openshift-ingress`, e o `routerName` do
> ExternalDNS precisa do mesmo sufixo. Os charts montam os três a partir de
> `clusterName`, então não há nada a preencher — mas ao conferir na mão, use o
> nome completo.

Lembre que `NotIn` casa também com Routes **sem** a label — por isso o que não
tiver `ingress-type: public|private` vai parar no `default`. É o comportamento
desejado, mas explica rotas "sumindo" para o default.

## Uma Route criada a partir de um Ingress não muda de router

A Route gerada recebe as labels do Ingress **na criação**. Alterações posteriores
só são reconciliadas com a anotação:

```yaml
annotations:
  route.openshift.io/reconcile-labels: "true"
```

Sem ela, trocar `ingress-type` no Ingress não move a Route. Verifique a Route
gerada, não o Ingress:

```bash
oc get route -n <ns> --show-labels
```

## O registro DNS não aparece na Azure

```bash
oc get externaldns <nome> -o yaml | grep -A20 status
oc logs -n external-dns-operator deploy/external-dns-<nome> -f
```

- **`Zone not found`** — o resource ID em `zoneId` está errado. Confirme com
  `az network private-dns zone show ... --query id -o tsv`.
- **`AuthorizationFailed`** — falta `Private DNS Zone Contributor` no SP.
- **Nenhuma rota processada** — `routerName` não bate com o nome do
  IngressController, ou o `domain` do filtro não corresponde ao host das rotas.

## Comandos de diagnóstico rápido

```bash
# Hub
oc get applications.argoproj.io -n openshift-gitops | grep -E 'bundle-|provision-|operators-|certs-|ingress-|dns-'
oc get clusterdeployment -A
oc get managedcluster

# Cluster gerenciado
oc get csv -A | grep -E 'cert-manager|external-dns'
oc get clusterissuer
oc get certificate -A
oc get ingresscontroller -n openshift-ingress-operator
oc get externaldns
```
