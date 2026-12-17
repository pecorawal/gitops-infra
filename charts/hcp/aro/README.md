# Chart `hcp/aro`: um cluster ARO HCP por `values.yaml`

Cria um cluster **ARO HCP** (Azure Red Hat OpenShift com hosted control planes) a partir de
`clusters-aro-hcp/<nome>/values.yaml`, **por Jobs no hub**, configura o login do Entra ID nele e o
importa no ACM do cluster-raiz. O cluster novo fica **limpo**: o chart não instala operador nem
customização nenhuma dentro dele.

Os scripts de criação são os mesmos do roteiro manual do cluster-raiz
([`devops/aro-hcp/`](../../../devops/aro-hcp/README.md), que tem links simbólicos para
[`files/`](files/)): uma só lógica, dois modos de rodar.

```
clusters-aro-hcp/<c>/values.yaml
        │  ApplicationSet aro-hcp-clusters (bootstrap/1-clusters/raiz/, branch devops)
        ▼
Application aro-hcp-<c>  →  charts/hcp/aro
   wave −5  Namespace <c> (label hcp.gitops/cluster: "true")
   wave −1  ServiceAccount, Role, RoleBinding, ConfigMap aro-hcp-<c> (aro-hcp.env gerado do values + scripts)
   wave  5  ExternalSecret azure-sp   ◀── ClusterSecretStore azure-kv-plataforma ◀── Key Vault: sp-<apelido>
   wave 10  Job aro-hcp-<c>-criar      pré-requisitos do Azure, cluster e node pool
   wave 20  Job aro-hcp-<c>-entra-id   app aro-hcp-<c>, external-auth, console e RBAC
   wave 25  ManagedCluster e KlusterletAddonConfig
   wave 30  Job aro-hcp-<c>-importar   auto-import-secret: o ACM instala o klusterlet
```

## Segredos: nenhum no Git

| Segredo | Onde fica | Quem grava |
|---|---|---|
| `sp-<apelido>` | Key Vault da plataforma. JSON com `tenantId`, `subscriptionId`, `clientId`, `clientSecret` | Quem administra o cofre, uma vez por credencial |
| `entra-<cluster>` | Key Vault da plataforma. Client secret da app `aro-hcp-<cluster>` | O Job `entra-id`, na primeira execução |
| `azure-sp` (Secret no namespace do cluster) | Cluster | O ESO, a partir de `sp-<apelido>` |
| Secret do ESO (`azure-kv-eso`, namespace `external-secrets`) | Cluster | À mão, **uma vez** (a única credencial manual) |

O `values.yaml` guarda só nomes e apelidos. Nada vai para ConfigMap nem para o log dos Jobs. O
`ClusterSecretStore` `azure-kv-plataforma` só atende namespaces com o label
`hcp.gitops/cluster: "true"`, que o chart põe no namespace do cluster: outro namespace do hub não lê o
cofre.

## Pré-requisitos (uma vez por tenant e subscription)

| Onde | O que | Para quê |
|---|---|---|
| Subscription | O SP do cluster precisa dos papéis do [capítulo 1](../../../devops/aro-hcp/README.md#1-conta-e-permissões) do roteiro: **Owner**, ou **Contributor + User Access Administrator** | Criar a rede, as 13 identidades, o KMS e atribuir papéis |
| Entra ID (tenant) | Permissão `Application.ReadWrite.All` (Microsoft Graph) para o SP, **com consentimento de admin** | O Job `entra-id` cria a app `aro-hcp-<cluster>` |
| Key Vault da plataforma | `Key Vault Secrets Officer` para o SP do cluster | O Job grava `entra-<cluster>` |
| Key Vault da plataforma | `Key Vault Secrets User` para o SP do ESO (só lê) | O ESO lê `sp-<apelido>` |
| Hub | ESO ligado e `ClusterSecretStore` `azure-kv-plataforma` pronto | [`plataforma/`](../../../plataforma/README.md) |

O cofre e os papéis dos dois SPs saem de
[`bootstrap/0-hub/scripts/keyvault-plataforma.sh`](../../../bootstrap/0-hub/scripts/keyvault-plataforma.sh):

```bash
./bootstrap/0-hub/scripts/keyvault-plataforma.sh -n kv-plataforma -g rg-plataforma -l canadacentral \
    --eso-sp <appId-do-eso> --sp <appId-do-sp-do-cluster> [--dry-run]
```

Depois, grave a credencial do cluster no cofre, uma vez por apelido. O segredo
`sp-<apelido>` é um JSON com quatro campos:

| Campo | De onde vem |
|---|---|
| `tenantId` | `az account show --query tenantId -o tsv` (tem de ser o do hub) |
| `subscriptionId` | `az account show --query id -o tsv`: a subscription onde os clusters serão criados |
| `clientId` | o appId do SP do cluster (o mesmo passado em `--sp` acima) |
| `clientSecret` | um client secret válido desse SP (só você tem; não vai para o Git) |

Quem grava precisa de `Key Vault Secrets Officer` no cofre. Ser Owner da subscription não basta
num cofre RBAC:

```bash
az role assignment create --assignee <seu-upn> --role "Key Vault Secrets Officer" \
  --scope "$(az keyvault show -n kv-plataforma --query id -o tsv)"
```

O comando abaixo pede o secret sem mostrá-lo, monta o JSON só em memória (nada em disco ou no
histórico do shell) e confere no fim:

```bash
read -rsp 'client secret: ' CS; echo
printf '{"tenantId":"%s","subscriptionId":"%s","clientId":"%s","clientSecret":"%s"}' \
    "<tenantId>" "<subscriptionId>" "<clientId>" "$CS" \
  | az keyvault secret set --vault-name kv-plataforma -n sp-<apelido> --file /dev/stdin -o none \
  && echo GRAVADO
unset CS
az keyvault secret show --vault-name kv-plataforma -n sp-<apelido> --query "{nome:name,criado:attributes.created}" -o tsv
```

Sem `GRAVADO` e sem a última linha, o segredo não foi gravado: confira `az account show`
(conta e subscription certas) e o papel acima.

Sem a permissão do Microsoft Graph (tabela acima), use `entraId.enabled: false` no cluster: ele é
criado e importado no ACM, com acesso pelo kubeconfig de admin. Ligue depois, quando a permissão
sair; o próximo sync roda o Job `entra-id`.

O tenant do SP tem de ser o do hub (`azure.platformTenantId`): credencial de outro tenant é
**recusada antes de qualquer criação**.

### Imagens dos Jobs

- `job.image` (padrão `mcr.microsoft.com/azure-cli`) precisa ter **bash, `az` >= 2.93 e `jq`**.
- O `oc` vem do initContainer `job.cliImage` (padrão `registry.redhat.io/openshift4/ose-cli`).

> Não foi verificado contra a imagem real neste repositório. Confira uma vez
> (`podman run --rm <imagem> bash -c 'az version; jq --version'`) antes do primeiro cluster. Se a
> imagem padrão não tiver `az` >= 2.93 ou `jq`, aponte `job.image` para uma que tenha.

## Criar um cluster

1. Copie o modelo e edite. Nome do diretório = `clusterName`.

   ```bash
   cp -r clusters-aro-hcp/modelo clusters-aro-hcp/<cluster>
   ```

2. Preencha os `<MAIUSCULAS>`. O render **falha** enquanto sobrar algum, e lista todos. Campos que
   o modelo traz: `clusterName`, `azure.credentials` (o apelido de `sp-<apelido>`),
   `azure.platformTenantId`, `azure.platformKeyVault`, `aroHcp.location`, `aroHcp.version` e
   `entraId.admins`. O resto tem padrão derivado do nome do cluster (veja [`values.yaml`](values.yaml)).

3. Confira o render:

   ```bash
   helm template t charts/hcp/aro -f clusters-aro-hcp/<cluster>/values.yaml > /dev/null
   ```

4. Commite e envie para a branch **`devops`**. O ApplicationSet cria a Application
   `aro-hcp-<cluster>`.

   ```bash
   git add clusters-aro-hcp/<cluster> && git commit -m "aro-hcp: cluster <cluster>" && git push origin devops
   ```

O KMS é sempre obrigatório: `aroHcp.kms.enabled: false` faz o render falhar.

## Acompanhar

```bash
oc get application.argoproj.io aro-hcp-<cluster> -n openshift-gitops
oc get externalsecret,job,pod -n <cluster>
oc logs job/aro-hcp-<cluster>-criar -n <cluster> -f        # ~40 min a 1 h
oc logs job/aro-hcp-<cluster>-entra-id -n <cluster>
oc logs job/aro-hcp-<cluster>-importar -n <cluster>
oc get managedcluster <cluster>                            # JOINED/AVAILABLE = True ao fim
```

Cada Job tem `activeDeadlineSeconds` de `job.timeoutSeconds` (padrão 7200) e os logs não contêm
segredo. Pronto quando o `ManagedCluster` estiver `Available`.

## Rodar de novo

A Application aplica só o que está fora de sincronia (`ApplyOutOfSyncOnly=true` no
ApplicationSet) e os Jobs têm `Force=true,Replace=true` e **não têm TTL**. Consequências:

- Um Job concluído, com o spec igual, fica `Synced` e **não roda de novo** em um novo sync.
- Quando o spec renderizado de um Job muda (ex.: `entraId.admins`, imagem, `job.*`), o Argo CD
  **apaga e recria** só esse Job, que roda de novo (o spec de um Job é imutável: sem `Force`, o
  `replace` falharia com `field is immutable`).
- Mudar só o ConfigMap/values de um jeito que **não altera o spec do Job** não o reexecuta.
- Um Job que falhou **bloqueia as waves seguintes**.

Para rodar uma etapa de novo sem mudar nada, apague o Job e o Argo CD o recria:

```bash
oc delete job aro-hcp-<cluster>-<etapa> -n <cluster>     # etapa: criar | entra-id | importar
```

Todos os scripts são idempotentes: o que já existe é reaproveitado, sem recriar cluster nem app.

Conferência no hub (uma vez, num cluster de teste): dois syncs seguidos sem mudança terminam
`Synced`/`Healthy` sem recriar Job (o `creationTimestamp` não muda); depois de mudar
`entraId.admins` e dar push, o sync recria só o Job `entra-id`.

```bash
argocd app sync aro-hcp-<cluster> && argocd app sync aro-hcp-<cluster>
oc get job -n <cluster> -o custom-columns=NOME:.metadata.name,CRIADO:.metadata.creationTimestamp
```

## Limites conhecidos

- Remover ou reordenar `entraId.admins` **não remove** os `clusterrolebinding` `aro-admin-<i>`
  antigos no cluster: apague-os à mão.
- A consistência eventual do Entra ID pode, raramente, criar uma app duplicada. A execução seguinte
  para com uma mensagem clara; apague a duplicada (`az ad app delete`) e rode de novo.
- Não verificados contra o `az` real: `request-credential --context`,
  `keyvault secret set --tags` e `secret download --file`, e a forma da URL em
  `oc whoami --show-server`.
- Mudar `aroHcp.*` de um cluster que já existe **não altera** o cluster (o Job `criar` só reaproveita).

## Aviso: políticas de frota

O chart não instala nada no cluster novo, mas, se as políticas da `seguranca`
([`policy-acs-cobertura`](../../../seguranca/acm/policy-acs-cobertura.yaml) e
[`policy-compliance-pci`](../../../seguranca/acm/policy-compliance-pci.yaml)) estiverem aplicadas
no hub, elas **alcançam o cluster novo** pelo ClusterSet `global` e instalam o ACS e o que mais
declararem. Para um cluster "limpo", tire-o do Placement dessas políticas antes do import.

## Remover um cluster (manual)

Apagar o diretório **não** destrói nada no Azure (o ApplicationSet não usa `prune`). Mas a
Application tem `selfHeal`: se ela ainda existir quando o cluster for apagado, o Argo CD reaplica o
chart e o Job `criar` **recria o cluster e a app do Entra ID**. Por isso o Git e o Argo CD vêm
primeiro, na ordem:

```bash
# 0. nomes derivados (CLUSTER_NAME, CUSTOMER_RG_NAME, KEYVAULT_NAME), do values que criou o cluster
eval "$(helm template t charts/hcp/aro -f clusters-aro-hcp/<c>/values.yaml \
  | grep -E '^ *(CLUSTER_NAME|CUSTOMER_RG_NAME|KEYVAULT_NAME)=' | sed 's/^ *//')"

# 1. tira o cluster do Git: o ApplicationSet remove a Application aro-hcp-<c>
git rm -r clusters-aro-hcp/<c> && git commit -m "aro-hcp: remove <c>" && git push origin devops

# 2. espera a Application sumir: repita até a resposta ser NotFound (o finalizer apaga antes os
#    recursos dela). Só siga para o passo 3 depois do NotFound. Se ela não for removida pelo
#    ApplicationSet, apague-a (também em cascata) e espere o NotFound do mesmo jeito.
oc get application.argoproj.io aro-hcp-<c> -n openshift-gitops   # esperado: Error ... NotFound
oc delete application.argoproj.io aro-hcp-<c> -n openshift-gitops --ignore-not-found

# 3. só agora destrói
az aro hcp cluster delete -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" --yes   # leva node pool e RG gerenciado
az group delete -n "$CUSTOMER_RG_NAME" --yes                                # rede, identidades, Key Vault do KMS
az keyvault purge -n "$KEYVAULT_NAME"                                       # libera o nome (global)
az ad app delete --id "$(az ad app list --display-name aro-hcp-<c> --query '[0].appId' -o tsv)"
az keyvault secret delete --vault-name <cofre-da-plataforma> -n entra-<c>   # e, se quiser:
az keyvault secret purge  --vault-name <cofre-da-plataforma> -n entra-<c>
oc delete managedcluster <c>
oc delete ns <c>                                                            # o que sobrou no namespace
```

A Application gerada pelo ApplicationSet tem o finalizer `resources-finalizer.argocd.argoproj.io`
(o ApplicationSet não usa `preserveResourcesOnDeletion`): removê-la, no passo 1 ou no `oc delete`
do passo 2, **apaga em cascata** o que ela criou — Jobs (e pods), ConfigMap, `ExternalSecret` (e o
Secret `azure-sp`, que é dele), ServiceAccount, Role/RoleBinding e ClusterRole/ClusterRoleBinding.
Sobrevivem só os que têm `Delete=false`: o Namespace, o `ManagedCluster` e o
`KlusterletAddonConfig`. Por isso o passo 3 apaga o `ManagedCluster` e o namespace à mão.

## Testes

```bash
python3 -m unittest discover -s charts/hcp/aro/tests -v
```

Usam `helm template`, PyYAML e *stubs* de `az`/`oc` no `PATH`: nada toca a nuvem.
