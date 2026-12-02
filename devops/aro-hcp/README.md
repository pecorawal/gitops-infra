# Cluster-raiz: ARO HCP que abriga o ACM e a estrutura DevOps

O **cluster-raiz** é o primeiro cluster do ambiente e o único criado à mão. Todos os outros nascem dele.
Ele é um **Azure Red Hat OpenShift com hosted control planes (ARO HCP)**: o control plane roda na
Microsoft, e a nossa subscription só tem os workers. Depois de pronto, ele recebe o **ACM**, o
**OpenShift GitOps** e o **OpenShift Pipelines** e vira o *hub*. A partir daí os demais clusters saem
por GitOps (`bootstrap/`, `clusters/`), e a esteira da branch `devops` roda nele
([`../README.md`](../README.md)).

```
 notebook                                   Azure (subscription do cliente)
 ────────                                   ──────────────────────────────────────────────────────
 prereqs-azure.sh ──── 1 ────────────────▶  RG: VNet + 2 subnets + NSG · 13 managed identities
                                                · Key Vault + chave do etcd · papéis
 criar-cluster.sh ──── 2 cluster ────────▶  control plane OpenShift 4.22  (roda na Microsoft)
                  ──── 3 nodepool ───────▶  3 workers Standard_D8s_v6     (RG gerenciado arohcp-…)
                  ──── 4 acesso ─────────▶  kubeconfig admin temporário → contexto "hub"
 Entra ID (cap. 6) ─── 5 ────────────────▶  login no console e no oc com usuários do tenant
 ACM + GitOps + Pipelines ── 6 ──────────▶  o cluster vira o hub
```

| Passo | Comando | Tempo |
|---|---|---|
| 1. Pré-requisitos do Azure | `./devops/aro-hcp/prereqs-azure.sh` | ~5 min |
| 2. Cluster (control plane) | `./devops/aro-hcp/criar-cluster.sh cluster` | 15-20 min |
| 3. Node pool (workers) | `./devops/aro-hcp/criar-cluster.sh nodepool` | ~10 min |
| 4. Acesso admin (contexto `hub`) | `./devops/aro-hcp/criar-cluster.sh acesso` | 1 min |
| 5. Integração com o Entra ID | [capítulo 6](#6-integração-com-o-microsoft-entra-id) | 10 min |
| 6. ACM, GitOps, Pipelines | [`devops/README.md`](../README.md), `bootstrap/` | — |

Os passos 2 a 4 rodam juntos com `./devops/aro-hcp/criar-cluster.sh` (etapa `tudo`).

## Índice

1. [Antes de começar: estação e conta](#1-antes-de-começar-estação-e-conta)
2. [Parâmetros: `aro-hcp.env`](#2-parâmetros-aro-hcpenv)
3. [Pré-requisitos do cluster HCP](#3-pré-requisitos-do-cluster-hcp-prereqs-azuresh)
4. [Pré-requisitos do node pool](#4-pré-requisitos-do-node-pool)
5. [Pré-requisitos do OpenShift](#5-pré-requisitos-do-openshift-o-cluster-por-dentro)
6. [Integração com o Microsoft Entra ID](#6-integração-com-o-microsoft-entra-id)
7. [Diagnóstico e problemas conhecidos](#7-diagnóstico-e-problemas-conhecidos)
8. [Destruir o ambiente](#8-destruir-o-ambiente)
9. [Referência dos scripts](#9-referência-dos-scripts)

---

## 1. Antes de começar: estação e conta

### Estação (notebook)

| Ferramenta | Versão | Observação |
|---|---|---|
| Azure CLI (`az`) | **≥ 2.93** | O ARO HCP (`az aro hcp …`) exige essa versão. **Os scripts instalam ou atualizam sozinhos** (ver abaixo). |
| `jq` | qualquer | Leitura de JSON nos scripts. |
| `python3` | ≥ 3.10, com `venv` | Só se o az for instalado em venv (caso do Fedora). |
| `oc` | 4.21 ou mais | Precisa do plugin `oc-oidc` (`--exec-plugin=oc-oidc`) para o login com o Entra ID. |
| `git`, `bash` ≥ 4.3 | — | Os scripts rodam a partir de qualquer pasta do repositório. |

**Como o az é garantido.** Antes de qualquer etapa, os scripts procuram um `az` ≥ 2.93: primeiro em
`~/.local/share/azure-cli-venv`, depois no `PATH`. Se não acham, instalam ou atualizam conforme o sistema:

| Sistema | Método |
|---|---|
| macOS | `brew install` / `brew upgrade azure-cli` |
| Debian/Ubuntu | repositório oficial da Microsoft (`aka.ms/InstallAzureCLIDeb`, pede sudo) |
| RHEL/Fedora com o RPM **da Microsoft** | `dnf upgrade azure-cli` (pede sudo) |
| Demais casos, ou pacote do sistema abaixo de 2.93 (ex.: Fedora, que traz 2.83) | venv Python do usuário em `~/.local/share/azure-cli-venv`, **sem sudo** |

Quando o az fica no venv, o seu shell continua com o antigo. Para usar o novo fora dos scripts:

```bash
export PATH="$HOME/.local/share/azure-cli-venv/bin:$PATH"
```

`AZ_AUTO_UPDATE="false"` no `aro-hcp.env` desliga a instalação: o script só avisa e para.

### Conta

| Onde | Permissão | Para quê |
|---|---|---|
| Subscription ou RG | **Owner**, ou **Contributor + User Access Administrator** | Criar recursos e **atribuir papéis** às 13 identidades. |
| Entra ID (tenant) | **Application Developer** (ou a política do tenant permitir criar apps) | App registration do [capítulo 6](#6-integração-com-o-microsoft-entra-id). |

```bash
az login
az account set -s <subscription-id>        # ou: export AZ_SUBSCRIPTION_ID=<id>
```

---

## 2. Parâmetros: `aro-hcp.env`

É o único arquivo a editar. Nele não vai segredo nenhum.

| Variável | Padrão | O que é |
|---|---|---|
| `LOCATION` | `canadacentral` | Região. Ver [3.1](#31-região-três-condições). **Não muda depois de criado.** |
| `CLUSTER_NAME` | `hub-aro-hcp-rp` | Nome do cluster e prefixo das identidades. |
| `CUSTOMER_RG_NAME` | `rg-${CLUSTER_NAME}` | RG da rede, das identidades e do Key Vault. |
| `CUSTOMER_VNET_NAME`, `VNET_CIDR` | `vnet-…`, `10.0.0.0/16` | VNet (= *machine CIDR* do cluster). |
| `CUSTOMER_VNET_SUBNET1`, `WORKER_SUBNET_CIDR` | `snet-workers`, `10.0.0.0/24` | Subnet dos workers. |
| `CUSTOMER_VNET_INTEGRATION_SUBNET_NAME`, `INTEGRATION_SUBNET_CIDR` | `snet-integration`, `10.0.1.0/24` | Subnet de integração, delegada ao ARO HCP (mín. `/28`). |
| `CUSTOMER_NSG` | `nsg-…` | NSG associado às duas subnets. |
| `KMS_ENABLED` | `true` | Criptografia do etcd com chave do cliente (Key Vault). |
| `KEYVAULT_NAME`, `KMS_KEY_NAME` | `kv-…`, `etcd-kms-key` | Nome do Key Vault (**global no Azure**, 3-24 caracteres) e da chave. |
| `CLUSTER_VERSION`, `CHANNEL_GROUP` | `4.22`, `stable` | Versão X.Y do control plane. |
| `NP_NAME`, `NP_VM_SIZE`, `NP_REPLICAS` | `workers`, `Standard_D8s_v6`, `3` | Node pool. A quota é calculada a partir destes valores. |
| `NP_VERSION` | vazio | X.Y.Z dos workers; vazio = a mais nova do `CLUSTER_VERSION` (ver [4.4](#44-versão-dos-workers)). |
| `HUB_CONTEXT` | `hub` | Nome do contexto no kubeconfig (o mesmo de `HUB_CTX` em `devops/config.env`). |

Para outro ambiente sem editar o arquivo: `ARO_HCP_ENV=/caminho/outro.env ./devops/aro-hcp/...`.

---

## 3. Pré-requisitos do cluster HCP (`prereqs-azure.sh`)

```bash
./devops/aro-hcp/prereqs-azure.sh --dry-run     # só lê e mostra o que criaria
./devops/aro-hcp/prereqs-azure.sh               # cria (idempotente: o que existe é mantido)
```

Toda etapa começa pela **verificação** (`verificar`), que não altera nada. Etapas avulsas:
`verificar`, `providers`, `rede`, `identidades`, `kms`, `papeis`, `saida`. Também em sequência, por
exemplo `prereqs-azure.sh rede identidades`.

### 3.1 Região: três condições

A região precisa atender as três ao mesmo tempo. O `verificar` checa todas.

| Condição | Como o script checa | Exemplo do que já aconteceu |
|---|---|---|
| **O ARO HCP existe na região** | lê a lista do provider `Microsoft.RedHatOpenShift/hcpOpenShiftClusters` (a lista da documentação fica desatualizada) | `eastus` **não tem** ARO HCP (`NoRegisteredProviderFound`). |
| **Nenhuma Azure Policy nega VMs na região** | lê as policies herdadas da subscription **e dos management groups** (`$filter=atScope()`) e procura regra *deny* sobre `location` | Na subscription de demo, uma policy do management group negava VMs em `brazilsouth`: o control plane subiu, mas os workers **nunca**. |
| **Há quota para os workers** | ver [4.1](#41-quota-de-vcpu) | `eastus2` e `eastasia` têm só 10 vCPUs de Dsv6. |

Na subscription de demo usada aqui (dez/2026), a região que passou nas três foi **`canadacentral`**.
Rode `./devops/aro-hcp/prereqs-azure.sh verificar` para avaliar a sua.

### 3.2 Resource providers

Todos registrados na subscription. A etapa `providers` registra os que faltarem:

`Microsoft.RedHatOpenShift` · `Microsoft.Compute` · `Microsoft.Storage` · `Microsoft.Authorization` ·
`Microsoft.Network` · `Microsoft.ManagedIdentity` · `Microsoft.KeyVault`

### 3.3 Rede (etapa `rede`)

| Recurso | Requisito |
|---|---|
| Resource group | `CUSTOMER_RG_NAME` na `LOCATION`. |
| VNet | `VNET_CIDR`, na **mesma região** do cluster. |
| Subnet de workers | `WORKER_SUBNET_CIDR` (mín. `/25` para uma zona, `/24` para várias), **com o NSG**. |
| Subnet de integração | `INTEGRATION_SUBNET_CIDR` (mín. `/28`), **delegada a `Microsoft.RedHatOpenShift/hcpOpenShiftClusters`**, com o NSG, **sem ser compartilhada** com node pools. |
| NSG | Um só, nas duas subnets. As regras padrão (`AllowVnetInBound/OutBound`) já liberam o tráfego obrigatório: workers → integração TCP 443/6443, e integração ← workers TCP 443/8443. Uma regra *Deny* sobre isso impede a criação de node pools. |

CIDRs internos do OpenShift (padrão, não conflitar com a VNet): pods `10.128.0.0/14`, serviços
`172.30.0.0/16`, host prefix `/23`.

> Se a VNet, o NSG ou o Key Vault já existirem em **outra região**, o script para e mostra como apagar.
> Ele não reaproveita recurso da região errada.

### 3.4 Managed identities (etapa `identidades`)

São 13 user-assigned identities, com o nome `${CLUSTER_NAME}-<sufixo>`. A chave da primeira coluna é a
usada no `az aro hcp cluster create`.

| Grupo | Sufixos |
|---|---|
| Control plane (9) | `cp-cluster-api-azure`, `cp-control-plane`, `cp-cloud-controller-manager`, `cp-ingress`, `cp-disk-csi-driver`, `cp-file-csi-driver`, `cp-image-registry`, `cp-cloud-network-config`, `cp-kms` (só com `KMS_ENABLED=true`) |
| Data plane (3) | `dp-disk-csi-driver`, `dp-file-csi-driver`, `dp-image-registry` |
| Serviço (1) | `service-managed-identity` |

### 3.5 Key Vault e chave do etcd (etapa `kms`, com `KMS_ENABLED=true`)

- Key Vault `KEYVAULT_NAME` com **autorização RBAC** e acesso público.
- Quem roda o script recebe **Key Vault Crypto Officer** no vault, para conseguir criar a chave.
- Chave `KMS_KEY_NAME`, **RSA 2048**. A versão dela vai para o `.saida` (`KMS_KEY_VERSION`).
- Nome em *soft-delete* (vault apagado há pouco): o script para e pede
  `az keyvault purge -n <nome>`.

### 3.6 Papéis (etapa `papeis`)

As atribuições abaixo seguem o Bicep oficial do ARO HCP. Todas são `ServicePrincipal`. A identidade
recém-criada leva alguns segundos para aparecer no Entra ID, e o script tenta de novo por até 2 minutos.

| Identidade | Papel | Escopo |
|---|---|---|
| cp-cluster-api-azure | Azure Red Hat OpenShift hosted control planes Cluster API Provider | VNet |
| cp-control-plane | … hosted control planes Control Plane Operator | VNet, NSG |
| cp-cloud-controller-manager | Azure Red Hat OpenShift Cloud Controller Manager | VNet, NSG |
| cp-ingress | Azure Red Hat OpenShift Cluster Ingress Operator | VNet |
| cp-file-csi-driver | Azure Red Hat OpenShift File Storage Operator | VNet, NSG |
| cp-image-registry | Azure Red Hat OpenShift Image Registry Operator | VNet |
| cp-cloud-network-config | Azure Red Hat OpenShift Network Operator | VNet |
| cp-kms | Key Vault Crypto User | Key Vault |
| dp-file-csi-driver | Azure Red Hat OpenShift File Storage Operator | VNet, NSG |
| dp-image-registry | Azure Red Hat OpenShift Image Registry Operator | VNet |
| service-managed-identity | … with hosted control planes Service Managed Identity | VNet, NSG |
| service-managed-identity | Reader | cada identidade `cp-*` |
| service-managed-identity | Azure Red Hat OpenShift Federated Credential | cada identidade `dp-*` |

Os GUIDs dos papéis estão no início de `prereqs-azure.sh`.

### 3.7 Saída

A etapa `saida` grava `devops/aro-hcp/.saida/<cluster>.env`, com a subscription, a região e os IDs da
rede, das 13 identidades e da chave. O `criar-cluster.sh` lê esse arquivo. Ele fica **fora do Git**
(contém o ID da subscription).

---

## 4. Pré-requisitos do node pool

O cluster sai **sem workers**. Sem node pool não há onde rodar ingress, console, monitoring nem nada
do ACM. A etapa `nodepool` checa tudo abaixo **antes** de pedir a criação:

### 4.1 Quota de vCPU

São **duas** quotas na região, e as duas precisam comportar `NP_REPLICAS × vCPUs do NP_VM_SIZE`
(padrão: 3 × 8 = **24**):

| Quota | Onde aparece |
|---|---|
| Família do SKU (ex.: `StandardDsv6Family`) | Portal → Quotas → Compute → região |
| `cores` (total regional) | idem |

O script lê a família e os vCPUs direto do SKU (`az vm list-skus`). A comparação ignora maiúsculas,
porque a família vem como `StandardDsv6Family`. Para conferir à mão:

```bash
az vm list-usage -l canadacentral -o table | grep -Ei "^Total Regional|DSv6"
```

> O control plane **não** consome quota da subscription (roda na Microsoft). Só os workers.

### 4.2 SKU disponível

`NP_VM_SIZE` precisa existir na região **sem restrição** para a subscription
(`restrictions` vazio em `az vm list-skus -l <região> --size <SKU>`). Azure Policies da organização
também podem barrar SKUs específicos (por exemplo, VMs com GPU).

### 4.3 Policy de região para VMs

É a mesma checagem do [3.1](#31-região-três-condições). Aqui ela é decisiva: uma policy que nega VMs
deixa o node pool em `Provisioning` **para sempre**, porque o serviço repete a criação a cada ~3 min.
Enquanto espera, o `criar-cluster.sh` lê o activity log e **para na hora** com
`RequestDisallowedByPolicy`.

### 4.4 Versão dos workers

- `NP_VERSION` vazio: o script pega a 4.22.z **mais nova** da lista de node pools da região
  (`az aro hcp get-versions -l <região> --node-pools`).
- **Atenção:** a lista de node pools pode estar à frente do control plane. Na criação atual, o control
  plane ficou em 4.22.21 e os workers em 4.22.22. O Azure aceitou e o cluster está saudável. Para
  alinhar e evitar surpresa em upgrades, fixe `NP_VERSION` na versão do control plane
  (`oc get clusterversion`).

### 4.5 Dimensionamento para ser hub

3 × `Standard_D8s_v6` (8 vCPU / 32 GiB cada) é o mínimo confortável para ACM + GitOps + Pipelines +
Quay da demo. Com mais clusters gerenciados ou o Observability do ACM, aumente `NP_REPLICAS` (e a
quota).

---

## 5. Pré-requisitos do OpenShift (o cluster por dentro)

### 5.1 Acesso administrativo: temporário

```bash
./devops/aro-hcp/criar-cluster.sh acesso      # contexto "hub" em ~/.kube/config (ou no $KUBECONFIG)
oc --context hub get clusterversion,nodes
```

A credencial vem de `az aro hcp cluster request-credential --admin` e **expira em 24 h**. Para renovar,
rode a etapa `acesso` de novo. Para invalidar todas as emitidas:
`az aro hcp cluster revoke-credential -n <cluster> -g <rg>`. Ela é para emergência e bootstrap. O dia a
dia usa o Entra ID ([capítulo 6](#6-integração-com-o-microsoft-entra-id)).

> Arquivos `kubeconfig` estão no `.gitignore`. Nunca versione um.

### 5.2 Autenticação: não existe OAuth interno

No ARO HCP a autenticação do cluster é **externa** (`authentication.config` com `type: OIDC`). O
OpenShift não tem o servidor OAuth de sempre, nem o `oauth` e o `identity provider` do
`charts/identity-provider` (que vale para clusters IPI). As consequências:

- **Sem um provedor OIDC, o console não é instalado.** Só os pods `downloads` aparecem em
  `openshift-console`, e a URL do console responde *"Application is not available"* (503). O operator
  mostra `no OIDC client found` e `secret "console-oauth-config" not found`.
- Usuários e grupos vêm dos claims do token. O RBAC é feito sobre esses nomes.

O [capítulo 6](#6-integração-com-o-microsoft-entra-id) resolve isso.

### 5.3 Saúde esperada depois do node pool

Nos primeiros 5 a 10 minutos com workers, o ClusterVersion fica `Progressing`, e `console` e
`monitoring` sobem por último. Depois disso:

```bash
oc --context hub get clusterversion,co
```

Todos devem ficar `Available=True`. O `console` só fica disponível depois do capítulo 6.

### 5.4 Requisitos da estrutura que vai morar aqui

| Componente | Versão mínima | Onde |
|---|---|---|
| OpenShift | ≥ 4.16 (o cluster-raiz está em 4.22) | — |
| Red Hat Advanced Cluster Management | ≥ 2.11 | OperatorHub, namespace `open-cluster-management` |
| OpenShift GitOps | ≥ 1.12 | OperatorHub |
| OpenShift Pipelines | ≥ 1.17 (Tasks `git-clone` e `buildah` em `openshift-pipelines`) | OperatorHub |

Depois disso, siga o bootstrap do repositório (`bootstrap/`, `argocd/`) e o
[`devops/README.md`](../README.md).

---

## 6. Integração com o Microsoft Entra ID

O objetivo é que usuários do tenant entrem no **console** e no **`oc`** com a própria conta, sem
depender da credencial admin de 24 h. Uma única *app registration* serve aos dois clientes do
OpenShift: o `console` (Confidential, com secret) e o `cli` (Public).

> Esta parte **não** é feita pelos scripts. Ela cria objetos no **Entra ID corporativo**, visíveis fora
> do cluster, e exige a role **Application Developer**.

### 6.1 Variáveis

```bash
export PATH="$HOME/.local/share/azure-cli-venv/bin:$PATH"
source devops/aro-hcp/aro-hcp.env

TENANT_ID=$(az account show --query tenantId -o tsv)
CONSOLE_URL=$(az aro hcp cluster show -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" --query properties.console.url -o tsv)
API_URL=$(az aro hcp cluster show -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" --query properties.api.url -o tsv)
ISSUER_URL="https://login.microsoftonline.com/${TENANT_ID}/v2.0"
CALLBACK_PORT=8000        # porta local do `oc login`; tem de estar LIVRE na sua máquina (ver 6.7)
```

### 6.2 App registration no Entra ID

```bash
CLIENT_ID=$(az ad app create \
  --display-name "${CLUSTER_NAME}-auth" \
  --sign-in-audience AzureADMyOrg \
  --web-redirect-uris "http://localhost:${CALLBACK_PORT}" "${CONSOLE_URL}/auth/callback" \
  --query appId -o tsv)

az ad sp create --id "$CLIENT_ID"          # service principal no tenant (necessário para emitir tokens)

CLIENT_SECRET=$(az ad app credential reset --id "$CLIENT_ID" --append --years 1 \
  --display-name console --query password -o tsv)
```

| Item | Valor | Por quê |
|---|---|---|
| Redirect URI do console | `https://console-openshift-console.apps.<domínio>/auth/callback` (plataforma **Web**) | O console troca o código por token no servidor. |
| Redirect URI do `oc` | `http://localhost:<CALLBACK_PORT>` (plataforma **Web**) | O plugin `oc-oidc` abre um servidor local nessa porta para receber o código. |
| Audiência | `AzureADMyOrg` | Só contas do tenant. |
| Client secret | 1 ano | **Anote a validade** e renove antes (ver 6.8). |

Guarde `CLIENT_SECRET` num cofre de segredos. Ele não aparece de novo.

### 6.3 External auth no cluster

O provedor OIDC é configurado pelo Azure (recurso `external-auth` do cluster), não com `oc`:

```bash
az aro hcp cluster external-auth create \
  -g "$CUSTOMER_RG_NAME" --cluster-name "$CLUSTER_NAME" -n entra \
  --issuer-url "$ISSUER_URL" \
  --issuer-audience "[$CLIENT_ID]" \
  --username-claim preferred_username --username-prefix-policy NoPrefix \
  --claim groups \
  --client client-id="$CLIENT_ID" component-name=console auth-client-namespace=openshift-console type=Confidential extra-scopes="[profile]" \
  --client client-id="$CLIENT_ID" component-name=cli     auth-client-namespace=openshift-console type=Public       extra-scopes="[profile]"
```

| Escolha | Efeito |
|---|---|
| `--username-claim preferred_username` + `NoPrefix` | O usuário no OpenShift é o UPN, por exemplo `fulano@empresa.com`, sem prefixo de issuer. É esse nome que vai no RBAC. |
| `--claim groups` | Mapeia o claim `groups` para grupos do OpenShift. **Só funciona se o app emitir grupos**: hoje ele não emite (`groupMembershipClaims` vazio). Ver 6.6. |
| Dois clients com o mesmo `CLIENT_ID` | `console` (Confidential, usa o secret) e `cli` (Public, para o `oc login`). |

Conferir: `az aro hcp cluster external-auth show -g "$CUSTOMER_RG_NAME" --cluster-name "$CLUSTER_NAME" -n entra`
deve mostrar `Degraded=False: All is well`.

### 6.4 Secret do console no cluster

O cluster passa a esperar o client secret num Secret de `openshift-config`. O nome segue
`<external-auth>-<componente>-<namespace>` (aqui, `entra-console-openshift-console`). Leia o nome do
próprio cluster em vez de escrever à mão:

```bash
SECRET_NAME=$(oc --context hub get authentication.config cluster \
  -o jsonpath='{.spec.oidcProviders[0].oidcClients[?(@.componentName=="console")].clientSecret.name}')

oc --context hub -n openshift-config create secret generic "$SECRET_NAME" \
  --from-literal=clientSecret="$CLIENT_SECRET"
```

Em 1 a 3 minutos o operator do console cria o deployment `console`, e
`oc --context hub get co console` fica `Available=True`.

### 6.5 Permissões (RBAC)

O login funciona para qualquer conta do tenant, mas **sem papel** a pessoa não vê nada (`Forbidden`).
Dê os papéis com a credencial admin:

```bash
# administrador do hub (o nome é o preferred_username: confira com `oc auth whoami` após o login)
oc --context hub create clusterrolebinding aro-admin --clusterrole=cluster-admin --user=fulano@empresa.com

# leitura para outra pessoa
oc --context hub adm policy add-cluster-role-to-user view ciclano@empresa.com
```

### 6.6 (Opcional) RBAC por grupo do Entra ID

Para administrar por grupo em vez de usuário a usuário:

```bash
az ad app update --id "$CLIENT_ID" --set groupMembershipClaims=SecurityGroup
oc --context hub create clusterrolebinding hub-admins --clusterrole=cluster-admin --group=<object-id-do-grupo>
```

O claim `groups` traz o **object ID** do grupo, não o nome. Em tenants grandes, quem pertence a mais de
~200 grupos recebe um token sem a lista (*groups overage*). Nesse caso, prefira **App roles** ou
"Groups assigned to the application" (`ApplicationGroup`).

### 6.7 Login pelo `oc`

```bash
oc login "$API_URL" \
  --exec-plugin=oc-oidc \
  --client-id="$CLIENT_ID" \
  --client-secret="$CLIENT_SECRET" \
  --issuer-url="$ISSUER_URL" \
  --extra-scopes=profile \
  --callback-port="$CALLBACK_PORT"

oc auth whoami          # deve mostrar o seu preferred_username
```

O navegador abre o login do Entra ID. O retorno chega em `http://localhost:<CALLBACK_PORT>`.

> **`bind: address already in use`**: outro programa está usando a porta (no nosso caso, um
> `gohttpserver` na 8000). Libere a porta, ou cadastre outra redirect URI e use essa porta no
> `--callback-port`:
> ```bash
> az ad app update --id "$CLIENT_ID" --web-redirect-uris \
>   "http://localhost:8000" "http://localhost:8080" "${CONSOLE_URL}/auth/callback"   # a lista é substituída inteira
> ```
> Veja quem está usando a porta com `ss -ltnp | grep :8000`. Se aparecer `AADSTS50011` (redirect URI
> mismatch), espere 1 a 2 minutos pela propagação no Entra ID.

### 6.8 Manutenção

| Tarefa | Como |
|---|---|
| Validade do secret | `az ad app show --id "$CLIENT_ID" --query "passwordCredentials[].endDateTime"` |
| Renovar o secret | `az ad app credential reset --id "$CLIENT_ID" --append …` → atualizar o Secret de `openshift-config` (`oc set data secret/$SECRET_NAME -n openshift-config clientSecret=…`) → quem usa `oc` atualiza o próprio `--client-secret` → apagar o secret antigo no app |
| Domínio do console mudou (cluster recriado) | Atualizar a redirect URI do console no app |
| Remover a integração | `az aro hcp cluster external-auth delete … -n entra` e `az ad app delete --id "$CLIENT_ID"` |

---

## 7. Diagnóstico e problemas conhecidos

```bash
./devops/aro-hcp/criar-cluster.sh status         # estado, versão, URLs da API e do console, node pool
./devops/aro-hcp/criar-cluster.sh logs           # falhas no activity log do RG do cliente e do RG gerenciado (3 h)
./devops/aro-hcp/criar-cluster.sh status logs    # as duas em sequência
LOGS_HORAS=8 ./devops/aro-hcp/criar-cluster.sh logs
```

Enquanto espera o cluster ou o node pool, o script escreve um sinal de vida a cada ~2 min e lê o
activity log. Falhas que **não se resolvem esperando** (`RequestDisallowedByPolicy`, `QuotaExceeded`,
`OperationNotAllowed`, `SkuNotAvailable`…) param o script na hora, com a mensagem do Azure. As outras
aparecem como aviso. Exemplo: `ConflictingConcurrentWriteNotAllowed` é transitório, e o serviço repete
sozinho.

| Sintoma | Causa | Solução |
|---|---|---|
| `azure-cli 2.83 < 2.93` | az do sistema antigo | Os scripts instalam no venv (seção 1). |
| `NoRegisteredProviderFound … for location 'eastus'` | ARO HCP não existe na região | Usar uma região da lista do `verificar`. |
| Node pool eterno em `Provisioning`; `RequestDisallowedByPolicy` no RG `arohcp-…` | Azure Policy do management group nega VMs na região | Trocar de região, ou pedir exceção aos administradores do pool. Recriar tudo (região é imutável). |
| `quota … 10 vCPUs livres, precisa 24` | Quota da família ou regional | Pedir aumento (Portal → Quotas), ou trocar `NP_VM_SIZE`/região. |
| Console: *Application is not available* / 503 | Autenticação externa sem client do console | [Capítulo 6](#6-integração-com-o-microsoft-entra-id). |
| `oc login`: `bind: address already in use` | Porta do callback ocupada | [6.7](#67-login-pelo-oc). |
| `oc`: `Forbidden` depois do login | Usuário sem papel | [6.5](#65-permissões-rbac). |
| `Unauthorized` com o contexto `hub` | Credencial admin expirou (24 h) | `./devops/aro-hcp/criar-cluster.sh acesso`. |
| `.saida/<cluster>.env é de X, mas … pede Y` | Região trocada sem refazer os pré-requisitos | Apagar o ambiente antigo (seção 8) e rodar `prereqs-azure.sh`. |
| `Key Vault … está em soft-delete` | Vault apagado há pouco com o mesmo nome | `az keyvault purge -n <nome>` ou trocar `KEYVAULT_NAME`. |
| `parou inesperadamente (código N) em: …` | Bug do script | Rodar com `bash -x` e guardar a saída. |

---

## 8. Destruir o ambiente

Antes, remova o cluster do ACM (se já for hub de alguém) e garanta que nada depende dele.

```bash
export PATH="$HOME/.local/share/azure-cli-venv/bin:$PATH"
source devops/aro-hcp/aro-hcp.env

az aro hcp cluster delete -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" --yes   # leva node pool e RG gerenciado (~10-15 min)
az group delete -n "$CUSTOMER_RG_NAME" --yes                                # rede, identidades, Key Vault
az keyvault purge -n "$KEYVAULT_NAME"                                       # libera o nome (global)
az ad app delete --id "$CLIENT_ID"                                          # app do Entra (capítulo 6)
rm -f "devops/aro-hcp/.saida/${CLUSTER_NAME}.env"
```

Confira se não ficou nada que não seja dos scripts no RG antes de apagá-lo.

---

## 9. Referência dos scripts

| Arquivo | Papel |
|---|---|
| `aro-hcp.env` | Parâmetros (seção 2). |
| `prereqs-azure.sh` | Pré-requisitos do Azure. Etapas: `az-cli` `verificar` `providers` `rede` `identidades` `kms` `papeis` `saida` `tudo` (padrão). |
| `criar-cluster.sh` | Cluster, node pool e acesso. Etapas: `cluster` `nodepool` `acesso` `status` `logs` `tudo` (padrão). |
| `lib-az.sh` | Comum aos dois: saída, `--dry-run`, garantia do az CLI, quota, policy de região e o aviso de saída inesperada. |
| `.saida/<cluster>.env` | Gerado pelo prereqs, lido pelo criar-cluster. Fora do Git. |

Comportamento comum:

- **`--dry-run`** em qualquer posição: só lê do Azure e imprime os comandos que rodaria.
- **Idempotentes**: o que já existe é reaproveitado. Um cluster ou node pool em andamento é apenas
  acompanhado. Pode interromper (Ctrl+C) e rodar de novo.
- **Várias etapas** por execução, em sequência: `criar-cluster.sh status logs`. Etapa desconhecida é
  recusada antes de qualquer ação.
- Nenhum segredo é gravado em arquivo do repositório.

Referências: [Quickstart ARO HCP](https://learn.microsoft.com/azure/openshift/quickstart-create-default-hosted-cluster) ·
[Cluster customizado](https://learn.microsoft.com/azure/openshift/howto-create-custom-hosted-cluster) ·
[Conectar ao cluster](https://learn.microsoft.com/azure/openshift/connect-hosted-control-planes-cluster) ·
`az aro hcp cluster external-auth create --help`
