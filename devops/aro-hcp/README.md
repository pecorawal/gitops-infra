# Cluster-raiz: ARO HCP que abriga o ACM e a estrutura DevOps

O **cluster-raiz** é o primeiro cluster do ambiente e o único criado à mão. Todos os outros nascem dele.
Ele é um **Azure Red Hat OpenShift com hosted control planes (ARO HCP)**: o control plane roda na
Microsoft, e a nossa subscription só tem os workers. Depois de pronto, ele recebe o **ACM**, o
**OpenShift GitOps** e o **OpenShift Pipelines** e vira o *hub*. A partir daí os demais clusters saem
por GitOps (`bootstrap/1-clusters/`, `clusters/`), e a esteira da branch `devops` roda nele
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

> **Outros clusters** (laboratórios) usam os mesmos scripts, com um `.env` para cada um, e depois
> são importados no ACM do hub. Ver o [capítulo 10](#10-laboratórios-outros-clusters).

## Início rápido: `./raiz.sh`

O jeito mais simples de subir o cluster raiz inteiro, do zero até o hub pronto: um comando, que roda
num container podman com as ferramentas certas (az 2.94 + extensão `aro`, oc 4.22, jq). Na estação
basta o **podman** e um clone deste repositório na branch `devops`.

**O que você precisa ter antes**

| Item | Onde | Por quê |
|---|---|---|
| podman | `sudo dnf install podman` (Fedora/RHEL) · `brew install podman` (macOS) | roda a imagem de ferramentas, construída localmente na primeira vez |
| Conta no Azure com **Owner** (ou Contributor + User Access Administrator) na subscription | [capítulo 1](#1-conta-e-permissões) | cria rede, identidades, papéis e o cluster |
| Permissão para criar **app registrations** no Entra ID | [6.0](#60-quem-cria-a-app-registration-dois-modelos) | login no console e no `oc`, e o SP do ESO. Sem ela: modelo B (a equipe de nuvem entrega) |
| Pull secret da Red Hat em `creds/pull-secret.txt` | <https://console.redhat.com/openshift/downloads> → *Pull secret* | sem ele nenhum operador Red Hat instala. `creds/` fica fora do Git |

```bash
git clone -b devops https://github.com/pecorawal/gitops-infra.git && cd gitops-infra
mkdir -p creds && mv ~/Downloads/pull-secret.txt creds/ && chmod 600 creds/pull-secret.txt
./raiz.sh
```

Na primeira vez o assistente pergunta os parâmetros (Enter aceita a sugestão; o significado de
cada um está no [capítulo 2](#2-parâmetros-aro-hcpenv)) e grava `devops/aro-hcp/aro-hcp.env`, fora
do Git. Depois pede o login do Azure por *device code*: abra o endereço que aparece, digite o código
e entre com a sua conta. Daí em diante ele segue sozinho:

| Etapa | O que acontece | Tempo |
|---|---|---|
| `parametros`, `login`, `pull-secret` | `.env`, login no Azure, conferência do pull secret | 5 min |
| `azure` | rede, 13 identidades, Key Vault do etcd, papéis ([capítulo 3](#3-pré-requisitos-do-azure-o-que-precisa-existir)) | 5 min |
| `cluster` | control plane, node pool e o contexto `hub` no seu `~/.kube/config` | 25-30 min |
| `cofre` | cofre da plataforma e o app `<cluster>-eso` (só leitura no cofre) | 2 min |
| `entra` | app `<cluster>-auth`, external auth, Secret do console ([capítulo 6](#6-integração-com-o-microsoft-entra-id)) | 5-10 min |
| `hub` | pull secret no cluster, OpenShift GitOps, raiz da plataforma, Secret do ESO ([`plataforma/`](../../plataforma/README.md)) | 5 min |
| `quay` | conta `quayadmin`, com usuário e senha só em `creds/quay-admin.txt` | 5-15 min (espera o Quay) |
| `status` | espera as Applications ficarem Healthy e mostra as URLs e o comando de login | até 20 min |

- **Parou no meio?** Corrija o que a mensagem diz e rode `./raiz.sh` de novo: cada etapa confere o
  estado real no Azure e no cluster e pula o que já existe. Para uma etapa só: `./raiz.sh hub`.
- **Só olhar:** `./raiz.sh --dry-run` lê tudo e mostra o que faria, sem criar nada.
- **Segredos:** nenhum vai para o Git, para a tela ou para arquivo fora de `creds/`. O client
  secret do console fica no cofre da plataforma, e o do ESO vai direto para o cluster.
- **Modelo B (a equipe de nuvem cria os apps):** preencha `ENTRA_CLIENT_ID` e `ESO_SP_APPID` no
  `.env`; o assistente pede os client secrets sem eco e mostra o que falta ajustar nos apps.
- **Fim do caminho:** o hub com ACM, ACS, Quay, Pipelines e ESO. Laboratórios e clusters
  gerenciados vêm depois ([capítulo 10](#10-laboratórios-outros-clusters)).
- **Antes de liberar o hub para outras pessoas:** confira em
  [`plataforma/operadores/eso/values.yaml`](../../plataforma/operadores/eso/values.yaml) se
  `vaultUrl` e `tenantId` são os do **seu** cofre (`PLATAFORMA_KEYVAULT`). O catálogo vem do Git,
  e o assistente avisa quando eles não batem.

Os capítulos abaixo explicam o que cada etapa faz por baixo e servem para quem prefere rodar
os scripts um a um, sem o container, ou precisa diagnosticar um problema.

## Dois caminhos: terminal ou portal

O passo 1 (pré-requisitos do Azure) pode ser feito inteiro **pelo terminal** ou inteiro **pelo
portal**. Os dois caminhos têm os mesmos capítulos, na mesma ordem, e criam exatamente os mesmos
recursos. Siga **um só**, do começo ao fim. O guia só manda trocar de um para o outro quando o processo
obriga, e isso vem marcado com **⚠ Troca obrigatória**.

| Passo | Caminho A: terminal | Caminho B: portal | Tempo |
|---|---|---|---|
| 0. Estação e login | [A.1 a A.3](#a1-clientes-na-estação) | [B.1 e B.2](#b1-navegador-e-cloud-shell) | 5-10 min |
| 1. Pré-requisitos do Azure | `./devops/aro-hcp/prereqs-azure.sh` ([A.4](#a4-pré-requisitos-com-o-script)) ou comando a comando ([A.5](#a5-pré-requisitos-comando-a-comando)) | [B.3](#b3-pré-requisitos-pelo-portal) | 5 min (script) a 40 min (portal) |
| 2. Cluster (control plane) | `./devops/aro-hcp/criar-cluster.sh cluster` | ⚠ terminal ou Cloud Shell | 15-20 min |
| 3. Node pool (workers) | `./devops/aro-hcp/criar-cluster.sh nodepool` | ⚠ terminal ou Cloud Shell | ~10 min |
| 4. Acesso admin (contexto `hub`) | `./devops/aro-hcp/criar-cluster.sh acesso` | ⚠ terminal ou Cloud Shell | 1 min |
| 5. Integração com o Entra ID | [capítulo 6](#6-integração-com-o-microsoft-entra-id) | [capítulo 6](#6-integração-com-o-microsoft-entra-id) | 10 min |
| 6. GitOps, Pipelines, ACM, ACS, Quay | [`plataforma/README.md`](../../plataforma/README.md) | ⚠ terminal ou Cloud Shell | 30-40 min |

Os passos 2 a 4 rodam juntos com `./devops/aro-hcp/criar-cluster.sh` (etapa `tudo`). Neste guia eles
existem só pelo terminal, por isso quem veio pelo portal termina o passo 1 com uma troca obrigatória
([B.3.7](#b37-saída-troca-obrigatória)).

| | Caminho A: terminal | Caminho B: portal |
|---|---|---|
| Para quem | Quem automatiza, quer repetir ou quer entender cada comando | Quem não usa CLI ou quer ver cada recurso na tela |
| O que instalar | `az` ≥ 2.93, `jq`, `oc` (o script resolve o `az`) | Nada além do navegador |
| Repetir ou corrigir | O script é idempotente e tem `--dry-run` | Clique a clique |
| Os 28 papéis (3.6) | Um comando | 28 atribuições na tela |

## Índice

**Comum aos dois caminhos**

1. [Conta e permissões](#1-conta-e-permissões)
2. [Parâmetros: `aro-hcp.env`](#2-parâmetros-aro-hcpenv)
3. [Pré-requisitos do Azure: o que precisa existir](#3-pré-requisitos-do-azure-o-que-precisa-existir)

**Caminho A: terminal**

- [A.1 Clientes na estação](#a1-clientes-na-estação)
- [A.2 Azure CLI e o venv](#a2-azure-cli-e-o-venv)
- [A.3 Login e conferência da conta](#a3-login-e-conferência-da-conta)
- [A.4 Pré-requisitos com o script](#a4-pré-requisitos-com-o-script)
- [A.5 Pré-requisitos comando a comando](#a5-pré-requisitos-comando-a-comando)

**Caminho B: portal**

- [B.1 Navegador e Cloud Shell](#b1-navegador-e-cloud-shell)
- [B.2 Login e conferência da conta](#b2-login-e-conferência-da-conta)
- [B.3 Pré-requisitos pelo portal](#b3-pré-requisitos-pelo-portal)

**Depois do passo 1**

4. [Pré-requisitos do node pool](#4-pré-requisitos-do-node-pool)
5. [Pré-requisitos do OpenShift](#5-pré-requisitos-do-openshift-o-cluster-por-dentro)
6. [Integração com o Microsoft Entra ID](#6-integração-com-o-microsoft-entra-id)
7. [Diagnóstico e problemas conhecidos](#7-diagnóstico-e-problemas-conhecidos)
8. [Destruir o ambiente](#8-destruir-o-ambiente)
9. [Referência dos scripts](#9-referência-dos-scripts)
10. [Laboratórios (outros clusters)](#10-laboratórios-outros-clusters)

---

## 1. Conta e permissões

Vale para os dois caminhos.

| Onde | Permissão | Para quê |
|---|---|---|
| Subscription ou RG | **Owner**, ou **Contributor + User Access Administrator** | Criar recursos e **atribuir papéis** às 13 identidades. |
| Entra ID (tenant) | **Application Developer** (ou a política do tenant permitir criar apps). **Não precisa** se a equipe de nuvem criar o app | App registration do [capítulo 6](#6-integração-com-o-microsoft-entra-id) (ver os dois modelos em [6.0](#60-quem-cria-a-app-registration-dois-modelos)). |

Como conferir: no terminal em [A.3](#a3-login-e-conferência-da-conta), no portal em
[B.2](#b2-login-e-conferência-da-conta).

---

## 2. Parâmetros: `aro-hcp.env`

O repositório traz só o **modelo**, `aro-hcp.env.example`, com todas as variáveis valendo
`PLACEHOLDER`. O arquivo de verdade, `aro-hcp.env`, é a sua cópia preenchida: fica **fora do Git**
(está no `.gitignore`) e nele não vai segredo nenhum.

```bash
cp devops/aro-hcp/aro-hcp.env.example devops/aro-hcp/aro-hcp.env
# troque cada PLACEHOLDER; a coluna "Sugestão" abaixo serve de ponto de partida
grep -n PLACEHOLDER devops/aro-hcp/aro-hcp.env      # vazio = pronto
```

Os scripts param, listando as variáveis, enquanto o arquivo não existir ou tiver algum `PLACEHOLDER`.
No caminho A, os scripts e os comandos leem dele. No caminho B, são os **nomes e valores que você digita no portal**. Use os mesmos, porque o
`criar-cluster.sh` procura os recursos pelo nome.

| Variável | Sugestão | Valor resolvido (o que se digita no portal) | O que é |
|---|---|---|---|
| `LOCATION` | `canadacentral` | **Canada Central** | Região. Ver [3.1](#31-região-três-condições). **Não muda depois de criado.** |
| `CLUSTER_NAME` | `hub-aro-hcp-rp` | `hub-aro-hcp-rp` | Nome do cluster e prefixo das identidades. |
| `CUSTOMER_RG_NAME` | `rg-${CLUSTER_NAME}` | `rg-hub-aro-hcp-rp` | RG da rede, das identidades e do Key Vault. |
| `CUSTOMER_VNET_NAME`, `VNET_CIDR` | `vnet-${CLUSTER_NAME}`, `10.0.0.0/16` | `vnet-hub-aro-hcp-rp`, `10.0.0.0/16` | VNet (= *machine CIDR* do cluster). |
| `CUSTOMER_VNET_SUBNET1`, `WORKER_SUBNET_CIDR` | `snet-workers`, `10.0.0.0/24` | idem | Subnet dos workers. |
| `CUSTOMER_VNET_INTEGRATION_SUBNET_NAME`, `INTEGRATION_SUBNET_CIDR` | `snet-integration`, `10.0.1.0/24` | idem | Subnet de integração, delegada ao ARO HCP (mín. `/28`). |
| `CUSTOMER_NSG` | `nsg-${CLUSTER_NAME}` | `nsg-hub-aro-hcp-rp` | NSG associado às duas subnets. |
| `KMS_ENABLED` | `true` | — | **Use `true`.** Criptografia do etcd com chave do cliente (Key Vault); o `az aro hcp cluster create` atual exige. Ver [3.5](#35-key-vault-e-chave-do-etcd-kms_enabledtrue). |
| `KEYVAULT_NAME`, `KMS_KEY_NAME` | `kv-${CLUSTER_NAME}`, `etcd-kms-key` | `kv-hub-aro-hcp-rp`, `etcd-kms-key` | Nome do Key Vault (**global no Azure**, 3-24 caracteres) e da chave. |
| `CLUSTER_VERSION`, `CHANNEL_GROUP` | `4.22`, `stable` | — | Versão X.Y do control plane. |
| `NP_NAME`, `NP_VM_SIZE`, `NP_REPLICAS` | `workers`, `Standard_D8s_v6`, `3` | — | Node pool. A quota é calculada a partir destes valores. |
| `NP_VERSION` | vazio | — | X.Y.Z dos workers; vazio = a mais nova do `CLUSTER_VERSION` (ver [4.4](#44-versão-dos-workers)). |
| `HUB_CONTEXT` | `hub` | — | Nome do contexto no kubeconfig (o mesmo de `HUB_CTX` em `devops/config.env`). |

Se mudar o `CLUSTER_NAME` ou outro nome no portal, mude também no `aro-hcp.env` antes de rodar
qualquer script. Para outro ambiente sem editar o arquivo:
`ARO_HCP_ENV=/caminho/outro.env ./devops/aro-hcp/...`.

---

## 3. Pré-requisitos do Azure: o que precisa existir

Este capítulo diz **o que** precisa existir na subscription antes do `az aro hcp cluster create`. O
**como** está no caminho escolhido: [A.4](#a4-pré-requisitos-com-o-script) ou
[A.5](#a5-pré-requisitos-comando-a-comando) no terminal, [B.3](#b3-pré-requisitos-pelo-portal) no
portal. A ordem é sempre esta, de 3.1 a 3.7.

### 3.1 Região: três condições

A região precisa atender as três ao mesmo tempo.

| Condição | O que conferir | Exemplo do que já aconteceu |
|---|---|---|
| **O ARO HCP existe na região** | a lista de regiões do provider `Microsoft.RedHatOpenShift/hcpOpenShiftClusters` (a lista da documentação fica desatualizada) | `eastus` **não tem** ARO HCP (`NoRegisteredProviderFound`). |
| **Nenhuma Azure Policy nega VMs na região** | as policies da subscription **e as herdadas dos management groups**, procurando regra *deny* sobre `location` | Na subscription de demo, uma policy do management group negava VMs em `brazilsouth`: o control plane subiu, mas os workers **nunca**. |
| **Há quota para os workers** | a quota de vCPU da família do SKU e o total regional (ver [4.1](#41-quota-de-vcpu)) | `eastus2` e `eastasia` têm só 10 vCPUs de Dsv6. |

Na subscription de demo usada aqui (dez/2026), a região que passou nas três foi **`canadacentral`**.

### 3.2 Resource providers

Todos registrados na subscription:

`Microsoft.RedHatOpenShift` · `Microsoft.Compute` · `Microsoft.Storage` · `Microsoft.Authorization` ·
`Microsoft.Network` · `Microsoft.ManagedIdentity` · `Microsoft.KeyVault`

### 3.3 Rede

| Recurso | Requisito |
|---|---|
| Resource group | `CUSTOMER_RG_NAME` na `LOCATION`. |
| VNet | `VNET_CIDR`, na **mesma região** do cluster. |
| Subnet de workers | `WORKER_SUBNET_CIDR` (mín. `/25` para uma zona, `/24` para várias), **com o NSG**. |
| Subnet de integração | `INTEGRATION_SUBNET_CIDR` (mín. `/28`), **delegada a `Microsoft.RedHatOpenShift/hcpOpenShiftClusters`**, com o NSG, **sem ser compartilhada** com node pools. |
| NSG | Um só, nas duas subnets. As regras padrão (`AllowVnetInBound/OutBound`) já liberam o tráfego obrigatório: workers → integração TCP 443/6443, e integração ← workers TCP 443/8443. Uma regra *Deny* sobre isso impede a criação de node pools. |

CIDRs internos do OpenShift (padrão, não conflitar com a VNet): pods `10.128.0.0/14`, serviços
`172.30.0.0/16`, host prefix `/23`.

> A rede e o Key Vault não mudam de região. Se já existirem em **outra região**, apague e recrie
> (o script para e mostra como). Não reaproveite recurso da região errada.

### 3.4 Managed identities

São 13 user-assigned identities, com o nome `${CLUSTER_NAME}-<sufixo>`
(ex.: `hub-aro-hcp-rp-cp-ingress`).

| Grupo | Sufixos |
|---|---|
| Control plane (9) | `cp-cluster-api-azure`, `cp-control-plane`, `cp-cloud-controller-manager`, `cp-ingress`, `cp-disk-csi-driver`, `cp-file-csi-driver`, `cp-image-registry`, `cp-cloud-network-config`, `cp-kms` (só com `KMS_ENABLED=true`) |
| Data plane (3) | `dp-disk-csi-driver`, `dp-file-csi-driver`, `dp-image-registry` |
| Serviço (1) | `service-managed-identity` |

### 3.5 Key Vault e chave do etcd (`KMS_ENABLED=true`)

**Na prática é obrigatório.** A API do ARO HCP aceita dois modos de cifrar o etcd, mas o
`az aro hcp cluster create` (extensão `aro` 1.0.13 e 1.0.14) **sempre** envia o modo com chave do
cliente (`CustomerManaged` / `KMS`). Com `KMS_ENABLED="false"`, a criação é recusada:

```text
(InvalidRequestContent) Invalid value: "": must be specified when `encryptionType` is "KMS"
(InvalidRequestContent) Required value: a user-assigned identity for the "kms" control plane operator
is required when properties.etcd.dataEncryption.keyManagementMode is CustomerManaged
```

Por isso os scripts param logo no início (`prereqs-azure.sh` e `criar-cluster.sh`) quando
`KMS_ENABLED` não é `true`, antes de criar qualquer recurso. O modo com chave da plataforma ficaria
disponível só criando o cluster direto pela API REST (`az rest --method put`), caminho que este guia
não cobre nem testou.

O que muda entre os dois modos, para quando a CLI voltar a oferecer a escolha:

| | Chave da plataforma (`PlatformManaged`) | Chave do cliente (KMS, `CustomerManaged`) |
|---|---|---|
| etcd cifrado? | **Sim**, com chave gerenciada pela Microsoft | **Sim**, por *envelope encryption* com uma chave RSA **no seu Key Vault** |
| Quem controla a chave | A Microsoft | Você: rotação, desativação e revogação |
| Auditoria do uso da chave | Não | Sim, nos logs do Key Vault |
| O que acrescenta | Nada | Key Vault, chave RSA, a identidade `cp-kms` e o papel dela |
| Risco | Nenhum a mais | Se a chave for desativada ou apagada, ou o cluster perder o acesso ao vault (papel removido, firewall), o API server não decifra o etcd e **o cluster para** |

> **Proteja a chave.** Não apague o Key Vault nem a chave, e não tire o papel do `cp-kms`. O nome do
> Key Vault é único no Azure inteiro e, depois de apagado, fica reservado pelo *soft-delete* (até 90
> dias): para recriar o ambiente, use outro nome ou faça o *purge*.

Com `true`, precisa existir:


- Key Vault `KEYVAULT_NAME` com **autorização RBAC** e acesso público.
- Quem cria a chave precisa de **Key Vault Crypto Officer** no vault.
- Chave `KMS_KEY_NAME`, **RSA 2048**. A versão dela vai para o `.saida` (`KMS_KEY_VERSION`).
- O nome do vault é global. Um vault apagado há pouco fica em *soft-delete* e prende o nome até ser
  purgado.

Com `false`, os scripts param na verificação inicial, antes de criar qualquer recurso (ver acima).

### 3.6 Papéis

As atribuições abaixo seguem o Bicep oficial do ARO HCP. Todas são para *managed identity*
(`ServicePrincipal`). Uma identidade recém-criada leva alguns segundos para aparecer no Entra ID.

| Identidade | Papel | GUID do papel | Escopo |
|---|---|---|---|
| cp-cluster-api-azure | Azure Red Hat OpenShift Hosted Control Planes Cluster API Provider | `88366f10-ed47-4cc0-9fab-c8a06148393e` | VNet |
| cp-control-plane | … Hosted Control Planes Control Plane Operator | `fc0c873f-45e9-4d0d-a7d1-585aab30c6ed` | VNet, NSG |
| cp-cloud-controller-manager | Azure Red Hat OpenShift Cloud Controller Manager | `a1f96423-95ce-4224-ab27-4e3dc72facd4` | VNet, NSG |
| cp-ingress | Azure Red Hat OpenShift Cluster Ingress Operator | `0336e1d3-7a87-462b-b6db-342b63f7802c` | VNet |
| cp-file-csi-driver | Azure Red Hat OpenShift File Storage Operator | `0d7aedc0-15fd-4a67-a412-efad370c947e` | VNet, NSG |
| cp-image-registry | Azure Red Hat OpenShift Image Registry Operator | `8b32b316-c2f5-4ddf-b05b-83dacd2d08b5` | VNet |
| cp-cloud-network-config | Azure Red Hat OpenShift Network Operator | `be7a6435-15ae-4171-8f30-4a343eff9e8f` | VNet |
| cp-kms | Key Vault Crypto User | `12338af0-0e69-4776-bea7-57ae8d297424` | Key Vault |
| dp-file-csi-driver | Azure Red Hat OpenShift File Storage Operator | `0d7aedc0-15fd-4a67-a412-efad370c947e` | VNet, NSG |
| dp-image-registry | Azure Red Hat OpenShift Image Registry Operator | `8b32b316-c2f5-4ddf-b05b-83dacd2d08b5` | VNet |
| service-managed-identity | … with Hosted Control Planes Service Managed Identity | `c0ff367d-66d8-445e-917c-583feb0ef0d4` | VNet, NSG |
| service-managed-identity | Reader | `acdd72a7-3385-48ef-bd42-f606fba81ae7` | cada identidade `cp-*` |
| service-managed-identity | Azure Red Hat OpenShift Federated Credential | `ef318e2a-8334-4a05-9e4a-295a196c6a6e` | cada identidade `dp-*` |

`cp-disk-csi-driver` e `dp-disk-csi-driver` não recebem papel próprio. Com KMS, são **28 atribuições**
das identidades, mais a de Crypto Officer de quem cria a chave (3.5).

### 3.7 Saída

O arquivo `devops/aro-hcp/.saida/<cluster>.env` tem a subscription, a região e os IDs da rede, das 13
identidades e da chave. O `criar-cluster.sh` lê esse arquivo e não roda sem ele. Ele fica **fora do
Git** (contém o ID da subscription) e é gerado pelo `prereqs-azure.sh`, em qualquer caminho.

---

## Caminho A: terminal

Tudo daqui até o fim do caminho A roda num terminal: o do notebook, o do WSL ou o Cloud Shell.

### A.1 Clientes na estação

| Cliente | Versão | Para quê |
|---|---|---|
| Azure CLI (`az`) | **≥ 2.93** | Tudo no Azure. O grupo `az aro hcp` vem no próprio az a partir dessa versão, **sem extensão**. Os scripts instalam ou atualizam ([A.2](#a2-azure-cli-e-o-venv)). |
| `jq` | qualquer | Leitura de JSON nos scripts e em alguns comandos deste guia. |
| `python3` | ≥ 3.10, com o módulo `venv` | Só quando o az é instalado em venv. |
| `oc` | ≥ 4.21 | Acesso ao cluster. O login com o Entra ID usa o `oc get-token`, que já vem no `oc` (`--exec-plugin=oc-oidc`): não há plugin para instalar. |
| `git`, `bash` ≥ 4.3, `curl` | — | Os scripts rodam a partir de qualquer pasta do repositório. |

Para conferir tudo de uma vez:

```bash
az version --query '"azure-cli"' -o tsv      # >= 2.93.0
jq --version
python3 --version                            # >= 3.10 (só para o venv)
oc version --client                          # >= 4.21
oc get-token --help >/dev/null && echo "oc get-token (oc-oidc) disponível"
bash --version | head -1                     # >= 4.3
```

Instalação dos outros clientes, se faltarem:

| Sistema | `jq` | `oc` |
|---|---|---|
| Fedora/RHEL | `sudo dnf install -y jq` | bloco abaixo |
| Debian/Ubuntu | `sudo apt-get install -y jq` | bloco abaixo |
| macOS | `brew install jq` | `brew install openshift-cli` |

```bash
# oc para Linux x86_64, da mesma linha do cluster (4.22)
curl -sLO https://mirror.openshift.com/pub/openshift-v4/clients/ocp/stable-4.22/openshift-client-linux.tar.gz
tar xzf openshift-client-linux.tar.gz oc kubectl
sudo install -m 0755 oc kubectl /usr/local/bin/
oc version --client
```

> Os scripts são bash. No Windows, use o **WSL** (Ubuntu) e siga a linha Debian/Ubuntu.

### A.2 Azure CLI e o venv

#### O que os scripts fazem

Antes de qualquer etapa, `prereqs-azure.sh` e `criar-cluster.sh` chamam `garantir_az`
(em `lib-az.sh`). Ela não confia no `az` que estiver no `PATH`: procura um `az` ≥ 2.93 nesta ordem e
usa o primeiro que achar.

1. `~/.local/share/azure-cli-venv/bin/az`, o venv que o próprio script cria;
2. o `az` do `PATH`.

Se nenhum serve, ela instala ou atualiza conforme o sistema:

| Sistema detectado | O que roda | sudo |
|---|---|---|
| macOS | `brew update && brew upgrade azure-cli` (ou `brew install`) | não |
| Debian/Ubuntu (tem `apt-get`) | `curl -sL https://aka.ms/InstallAzureCLIDeb \| sudo bash` | sim |
| RHEL/Fedora **com o RPM da Microsoft** já instalado | `sudo dnf upgrade -y azure-cli` | sim |
| Qualquer outro caso | venv Python do usuário (abaixo) | não |

Se o método do sistema terminar e o az continuar abaixo de 2.93 (repositório atrasado), ela cai no
venv. `AZ_AUTO_UPDATE="false"` no `aro-hcp.env` desliga tudo isso: o script só avisa e para.

Para rodar só essa parte: `./devops/aro-hcp/prereqs-azure.sh az-cli`.

#### Instalar você mesmo

```bash
# macOS
brew update && brew install azure-cli          # ou: brew upgrade azure-cli

# Debian/Ubuntu (inclusive WSL no Windows)
curl -sL https://aka.ms/InstallAzureCLIDeb | sudo bash

# RHEL 9 (repositório da Microsoft)
sudo rpm --import https://packages.microsoft.com/keys/microsoft.asc
sudo dnf install -y https://packages.microsoft.com/config/rhel/9.0/packages-microsoft-prod.rpm
sudo dnf install -y azure-cli

# Fedora, ou qualquer Linux com python3 >= 3.10: venv (abaixo)
```

Depois, confira se a versão e o grupo do ARO HCP estão disponíveis:

```bash
az version --query '"azure-cli"' -o tsv     # >= 2.93.0
az aro hcp --help | head -3                  # "Manage Azure Red Hat OpenShift with hosted control plane..."
```

#### O venv (caso do Fedora)

**Por que venv.** No Fedora, o pacote `azure-cli` do próprio Fedora parou em 2.83, abaixo dos 2.93
que o ARO HCP exige, e o repositório RPM da Microsoft é feito para RHEL, não para Fedora. O az é um
programa Python publicado no PyPI, então dá para instalá-lo num **ambiente virtual (venv) do
usuário**:

- não precisa de sudo e não mexe no `/usr`;
- não conflita com o pacote do sistema: os dois convivem, e os scripts preferem o do venv;
- atualiza com um `pip install --upgrade`, sem esperar a distribuição;
- usa a mesma configuração e o mesmo login (`~/.azure`) que qualquer outro az da máquina.

**O que o script faz** (`instalar_az_venv`, em `lib-az.sh`), comando a comando:

```bash
VENV=~/.local/share/azure-cli-venv           # muda com AZ_VENV=/outro/caminho

# 1. python3 >= 3.10
python3 -c 'import sys; sys.exit(sys.version_info < (3, 10))' && echo "python3 ok"

# 2. cria o venv (só se ainda não existir)
python3 -m venv "$VENV"
#    Debian/Ubuntu: se falhar, falta o pacote do módulo venv
#    sudo apt-get install -y python3-venv

# 3. atualiza o pip do venv e instala o az (alguns minutos: são centenas de pacotes)
"$VENV/bin/pip" install --upgrade pip
"$VENV/bin/pip" install --upgrade "azure-cli>=2.93.0"

# 4. confere
"$VENV/bin/az" version --query '"azure-cli"' -o tsv
```

**Usar o az do venv no seu shell.** O script usa o venv por dentro, mas o seu terminal continua com o
az antigo do sistema. Para usar o novo em todo terminal:

```bash
cat >> ~/.bashrc <<'EOF'
# Azure CLI do venv (>= 2.93, para o ARO HCP)
export PATH="$HOME/.local/share/azure-cli-venv/bin:$PATH"
source "$HOME/.local/share/azure-cli-venv/bin/az.completion.sh"   # autocompletar
EOF
source ~/.bashrc
command -v az     # deve mostrar ~/.local/share/azure-cli-venv/bin/az
```

Não é preciso ativar o venv (`source …/activate`): basta o `bin/` dele estar no `PATH`.

| Tarefa | Comando |
|---|---|
| Atualizar para a última versão | `~/.local/share/azure-cli-venv/bin/pip install --upgrade azure-cli` |
| Ver a versão | `~/.local/share/azure-cli-venv/bin/az version` |
| Remover | `rm -rf ~/.local/share/azure-cli-venv` (o login em `~/.azure` fica) |
| Recriar depois de atualizar o Python do sistema | remover e rodar `./devops/aro-hcp/prereqs-azure.sh az-cli` |

> O `prereqs-azure.sh az-cli` só age quando o az está **abaixo** de 2.93. Para ir à última versão, use
> o `pip install --upgrade` da tabela.

### A.3 Login e conferência da conta

```bash
az login                                     # abre o navegador; sem navegador: az login --use-device-code
az account list -o table                     # subscriptions que a conta enxerga
az account set -s <subscription-id>          # ou: export AZ_SUBSCRIPTION_ID=<id> antes dos scripts
az account show --query "{subscription:name, id:id, tenant:tenantId, usuario:user.name}" -o table

# seus papéis (inclui herdados e via grupo): procure Owner, ou Contributor + User Access Administrator
az role assignment list --all --include-inherited --include-groups \
  --assignee "$(az ad signed-in-user show --query id -o tsv)" \
  --query "[].{papel:roleDefinitionName, escopo:scope}" -o table
```

O papel no Entra ID (Application Developer) só é exigido no [capítulo 6](#6-integração-com-o-microsoft-entra-id):

```bash
az rest --method get --url "https://graph.microsoft.com/v1.0/me/memberOf" \
  --query "value[?\"@odata.type\"=='#microsoft.graph.directoryRole'].displayName" -o tsv
```

### A.4 Pré-requisitos com o script

```bash
cp devops/aro-hcp/aro-hcp.env.example devops/aro-hcp/aro-hcp.env   # uma vez; preencha (cap. 2)
./devops/aro-hcp/prereqs-azure.sh --dry-run     # só lê e mostra o que criaria
./devops/aro-hcp/prereqs-azure.sh               # cria (idempotente: o que existe é mantido)
```

Toda etapa começa pela **verificação** (`verificar`), que não altera nada. Ela confere o login, as
permissões, a região (lista do provider, Azure Policy e quota, como em [3.1](#31-região-três-condições))
e os providers. Etapas avulsas, uma por seção do capítulo 3:

| Etapa | Seção | O que faz |
|---|---|---|
| `verificar` | 3.1 | só lê |
| `providers` | 3.2 | registra os que faltarem |
| `rede` | 3.3 | RG, NSG, VNet e as duas subnets |
| `identidades` | 3.4 | as 13 identidades |
| `kms` | 3.5 | Key Vault, seu Crypto Officer e a chave |
| `papeis` | 3.6 | as 28 atribuições, com nova tentativa por até 2 min |
| `saida` | 3.7 | grava o `.saida/<cluster>.env` |

Também em sequência, por exemplo `prereqs-azure.sh rede identidades`. Se a VNet, o NSG ou o Key Vault
já existirem em outra região, ou o nome do vault estiver em *soft-delete*, o script para e diz o que
fazer.

Próximo passo: `./devops/aro-hcp/criar-cluster.sh` ([capítulo 4](#4-pré-requisitos-do-node-pool)).

### A.5 Pré-requisitos comando a comando

São os mesmos `az` que o script roda, na mesma ordem. Use para entender, adaptar ou executar uma parte
só. Antes, carregue os parâmetros no shell, na raiz do repositório:

```bash
cd "$(git rev-parse --show-toplevel)"
set -a; source devops/aro-hcp/aro-hcp.env; set +a
export PATH="$HOME/.local/share/azure-cli-venv/bin:$PATH"   # se o az estiver no venv (A.2)
SUBSCRIPTION_ID=$(az account show --query id -o tsv)
echo "$SUBSCRIPTION_ID $LOCATION $CLUSTER_NAME $CUSTOMER_RG_NAME"
```

#### A.5.1 Região

```bash
# 1) Regiões com ARO HCP. Vêm com o nome de exibição: "Canada Central" = canadacentral
az provider show -n Microsoft.RedHatOpenShift \
  --query "resourceTypes[?resourceType=='HCPOpenShiftClusters'].locations[]" -o tsv

# 2) Policies em vigor na subscription, inclusive as herdadas de management groups
az rest --method get \
  --url "https://management.azure.com/subscriptions/$SUBSCRIPTION_ID/providers/Microsoft.Authorization/policyAssignments?\$filter=atScope()&api-version=2023-04-01" \
  --query "value[?properties.enforcementMode!='DoNotEnforce'].{nome:properties.displayName, definicao:properties.policyDefinitionId}" \
  -o table

#    Para uma suspeita (ex.: "Allowed locations"), veja a regra e os parâmetros dela.
#    Procure "effect": "deny" com uma condição sobre "location" (notIn / in / equals).
az rest --method get --url "https://management.azure.com<definicao>?api-version=2023-04-01" \
  --query "properties.{regra:policyRule, parametros:parameters}"

# 3) Quota de vCPU para os workers (família do SKU e total regional; detalhes em 4.1)
az vm list-usage -l "$LOCATION" -o table | grep -Ei "^Total Regional|DSv6"
```

O script faz o passo 2 sozinho, policy por policy, e resolve os parâmetros (`[parameters('x')]`) pela
atribuição. *Initiatives* (policy sets) e definições que a conta não consegue ler ficam de fora.

#### A.5.2 Resource providers

```bash
for p in Microsoft.RedHatOpenShift Microsoft.Compute Microsoft.Storage Microsoft.Authorization \
         Microsoft.Network Microsoft.ManagedIdentity Microsoft.KeyVault; do
  az provider register --namespace "$p" --wait        # já registrado: não faz nada
  echo "$p: $(az provider show -n "$p" --query registrationState -o tsv)"
done
```

#### A.5.3 Rede

```bash
az group create -n "$CUSTOMER_RG_NAME" -l "$LOCATION" -o none

az network nsg create -g "$CUSTOMER_RG_NAME" -n "$CUSTOMER_NSG" -l "$LOCATION" -o none

az network vnet create -g "$CUSTOMER_RG_NAME" -n "$CUSTOMER_VNET_NAME" -l "$LOCATION" \
  --address-prefixes "$VNET_CIDR" -o none

# subnet dos workers, com o NSG
az network vnet subnet create -g "$CUSTOMER_RG_NAME" --vnet-name "$CUSTOMER_VNET_NAME" \
  -n "$CUSTOMER_VNET_SUBNET1" --address-prefixes "$WORKER_SUBNET_CIDR" \
  --nsg "$CUSTOMER_NSG" -o none

# subnet de integração, com o mesmo NSG e delegada ao ARO HCP
az network vnet subnet create -g "$CUSTOMER_RG_NAME" --vnet-name "$CUSTOMER_VNET_NAME" \
  -n "$CUSTOMER_VNET_INTEGRATION_SUBNET_NAME" --address-prefixes "$INTEGRATION_SUBNET_CIDR" \
  --nsg "$CUSTOMER_NSG" --delegations Microsoft.RedHatOpenShift/hcpOpenShiftClusters -o none

# conferir a delegação
az network vnet subnet show -g "$CUSTOMER_RG_NAME" --vnet-name "$CUSTOMER_VNET_NAME" \
  -n "$CUSTOMER_VNET_INTEGRATION_SUBNET_NAME" --query "delegations[].serviceName" -o tsv
```

#### A.5.4 Managed identities

```bash
CP="cluster-api-azure control-plane cloud-controller-manager ingress disk-csi-driver \
    file-csi-driver image-registry cloud-network-config"
[ "$KMS_ENABLED" = true ] && CP="$CP kms"
DP="disk-csi-driver file-csi-driver image-registry"

for s in $(printf 'cp-%s ' $CP) $(printf 'dp-%s ' $DP) service-managed-identity; do
  az identity create -g "$CUSTOMER_RG_NAME" -n "$CLUSTER_NAME-$s" -l "$LOCATION" -o none
  echo "criada: $CLUSTER_NAME-$s"
done

az identity list -g "$CUSTOMER_RG_NAME" --query "[].name" -o tsv | sort    # 13 com KMS, 12 sem
```

#### A.5.5 Key Vault e chave do etcd

```bash
# o nome é global no Azure; vazio aqui = não está preso em soft-delete
az keyvault list-deleted --query "[?name=='$KEYVAULT_NAME'].name" -o tsv
#   se aparecer: az keyvault purge -n "$KEYVAULT_NAME"

az keyvault create -g "$CUSTOMER_RG_NAME" -n "$KEYVAULT_NAME" -l "$LOCATION" \
  --enable-rbac-authorization true -o none
KV_ID=$(az keyvault show -g "$CUSTOMER_RG_NAME" -n "$KEYVAULT_NAME" --query id -o tsv)

# você como Key Vault Crypto Officer (para criar a chave)
# (logado como service principal: --assignee-principal-type ServicePrincipal e o object id dele)
az role assignment create --role 14b46e9e-c2b7-41b4-b07b-48a6ebf60603 \
  --assignee-object-id "$(az ad signed-in-user show --query id -o tsv)" \
  --assignee-principal-type User --scope "$KV_ID" -o none

# o papel leva alguns minutos para valer: se der Forbidden, espere e repita
az keyvault key create --vault-name "$KEYVAULT_NAME" -n "$KMS_KEY_NAME" --kty RSA --size 2048 -o none

# versão da chave (vai para KMS_KEY_VERSION)
az keyvault key show --vault-name "$KEYVAULT_NAME" -n "$KMS_KEY_NAME" --query key.kid -o tsv \
  | awk -F/ '{print $NF}'
```

#### A.5.6 Papéis

Usa `CP` e `DP` de A.5.4 e os GUIDs da tabela [3.6](#36-papéis).

```bash
VNET_ID=$(az network vnet show -g "$CUSTOMER_RG_NAME" -n "$CUSTOMER_VNET_NAME" --query id -o tsv)
NSG_ID=$(az network nsg show -g "$CUSTOMER_RG_NAME" -n "$CUSTOMER_NSG" --query id -o tsv)
KV_ID=$(az keyvault show -g "$CUSTOMER_RG_NAME" -n "$KEYVAULT_NAME" --query id -o tsv)

mi()    { az identity show -g "$CUSTOMER_RG_NAME" -n "$CLUSTER_NAME-$1" --query "$2" -o tsv; }
papel() {   # $1 identidade (sufixo), $2 GUID do papel, $3 escopo
  az role assignment create --assignee-object-id "$(mi "$1" principalId)" \
    --assignee-principal-type ServicePrincipal --role "$2" --scope "$3" -o none \
    && echo "ok: $1 @ ${3##*/}"
}

papel cp-cluster-api-azure        88366f10-ed47-4cc0-9fab-c8a06148393e "$VNET_ID"
papel cp-control-plane            fc0c873f-45e9-4d0d-a7d1-585aab30c6ed "$VNET_ID"
papel cp-control-plane            fc0c873f-45e9-4d0d-a7d1-585aab30c6ed "$NSG_ID"
papel cp-cloud-controller-manager a1f96423-95ce-4224-ab27-4e3dc72facd4 "$VNET_ID"
papel cp-cloud-controller-manager a1f96423-95ce-4224-ab27-4e3dc72facd4 "$NSG_ID"
papel cp-ingress                  0336e1d3-7a87-462b-b6db-342b63f7802c "$VNET_ID"
papel cp-file-csi-driver          0d7aedc0-15fd-4a67-a412-efad370c947e "$VNET_ID"
papel cp-file-csi-driver          0d7aedc0-15fd-4a67-a412-efad370c947e "$NSG_ID"
papel cp-image-registry           8b32b316-c2f5-4ddf-b05b-83dacd2d08b5 "$VNET_ID"
papel cp-cloud-network-config     be7a6435-15ae-4171-8f30-4a343eff9e8f "$VNET_ID"
papel dp-file-csi-driver          0d7aedc0-15fd-4a67-a412-efad370c947e "$VNET_ID"
papel dp-file-csi-driver          0d7aedc0-15fd-4a67-a412-efad370c947e "$NSG_ID"
papel dp-image-registry           8b32b316-c2f5-4ddf-b05b-83dacd2d08b5 "$VNET_ID"
[ "$KMS_ENABLED" = true ] && papel cp-kms 12338af0-0e69-4776-bea7-57ae8d297424 "$KV_ID"

papel service-managed-identity    c0ff367d-66d8-445e-917c-583feb0ef0d4 "$VNET_ID"
papel service-managed-identity    c0ff367d-66d8-445e-917c-583feb0ef0d4 "$NSG_ID"
for s in $CP; do papel service-managed-identity acdd72a7-3385-48ef-bd42-f606fba81ae7 "$(mi "cp-$s" id)"; done
for s in $DP; do papel service-managed-identity ef318e2a-8334-4a05-9e4a-295a196c6a6e "$(mi "dp-$s" id)"; done
```

Se algum falhar com *PrincipalNotFound*, a identidade ainda não replicou no Entra ID: espere 30 s e
rode a linha de novo. Uma atribuição repetida não duplica (o Azure responde que ela já existe).

Para conferir, liste o que está atribuído dentro do RG (29 com KMS, contando a sua):

```bash
az role assignment list --all -o json | jq -r --arg rg "${CUSTOMER_RG_NAME,,}" \
  '.[] | select(.scope|ascii_downcase|contains("/resourcegroups/\($rg)/"))
       | "\(.roleDefinitionName)\t\(.scope|split("/")|last)"' | sort
```

#### A.5.7 Saída

O arquivo de saída é montado pelo script. Depois dos comandos acima, ele só lê do Azure:

```bash
./devops/aro-hcp/prereqs-azure.sh saida          # roda o verificar e grava o .saida
./devops/aro-hcp/prereqs-azure.sh --dry-run      # tudo deve aparecer como "já existe"
```

Próximo passo: `./devops/aro-hcp/criar-cluster.sh` ([capítulo 4](#4-pré-requisitos-do-node-pool)).

---

## Caminho B: portal

Tudo daqui até o fim do caminho B é feito em [portal.azure.com](https://portal.azure.com). O guia usa os
nomes dos menus em inglês, que são o padrão. Com o portal em português, eles aparecem traduzidos
(*Controle de acesso (IAM)*, *Assinaturas*…).

### B.1 Navegador e Cloud Shell

Não há nada para instalar. Em dois pontos o portal não basta, e o próprio portal resolve com o
**Cloud Shell** (ícone `>_` no topo, modo **Bash**), que já tem `az`, `jq` e `git` e já está logado:

| Onde | Por quê |
|---|---|
| [B.3.1](#b31-região), lista de regiões com ARO HCP | o portal não mostra essa lista |
| [B.3.7](#b37-saída-troca-obrigatória), arquivo de saída e passos 2 a 4 | o `criar-cluster.sh` só existe em bash |

Na primeira abertura, o Cloud Shell pede para criar uma conta de armazenamento ou usar uma efêmera.
Qualquer das duas serve.

### B.2 Login e conferência da conta

1. Entre em [portal.azure.com](https://portal.azure.com) e, no canto superior direito, confira o
   **diretório (tenant)**. Para trocar: **Settings** (engrenagem) → **Directories + subscriptions**.
2. **Subscriptions** → a sua → **Access control (IAM)** → **Check access** → **View my access**.
   Procure *Owner*, ou *Contributor* junto com *User Access Administrator*
   ([capítulo 1](#1-conta-e-permissões)).
3. **Microsoft Entra ID** → **Users** → você → **Assigned roles**, para o papel no tenant (só exigido
   no capítulo 6). Outra forma de saber: em **App registrations**, se **New registration** está
   liberado.

### B.3 Pré-requisitos pelo portal

Regras para todo o B.3:

- Crie tudo **na região do `LOCATION`** (*Canada Central*) e **no RG do `CUSTOMER_RG_NAME`**.
- Use **exatamente os nomes do [capítulo 2](#2-parâmetros-aro-hcpenv)** (coluna *valor resolvido*).
- Siga a ordem B.3.1 → B.3.7.

#### B.3.1 Região

1. **Regiões com ARO HCP** (Cloud Shell, ver [B.1](#b1-navegador-e-cloud-shell)):

   ```bash
   az provider show -n Microsoft.RedHatOpenShift \
     --query "resourceTypes[?resourceType=='HCPOpenShiftClusters'].locations[]" -o tsv
   ```

2. **Azure Policy:** **Policy** → **Assignments** → em *Scope*, escolha a subscription. Aparecem
   também as atribuições herdadas dos management groups. Abra cada suspeita (ex.: *Allowed locations*)
   → **View definition** e procure, na regra, `"effect": "deny"` com uma condição sobre `location`.
   Volte à atribuição → **Parameters** para ver quais regiões ela libera.
3. **Quota:** **Quotas** → **Compute** → filtre a região e procure a família do SKU
   (*Standard DSv6 Family vCPUs*) e *Total Regional vCPUs*. As duas precisam de 24 vCPUs livres no
   padrão (3 × 8). Detalhes e pedido de aumento em [4.1](#41-quota-de-vcpu).

#### B.3.2 Resource providers

**Subscriptions** → a sua → **Settings** → **Resource providers** → para cada um da lista
[3.2](#32-resource-providers): procure → selecione → **Register**. O estado passa de *Registering*
para *Registered* em alguns minutos. Espere o `Microsoft.RedHatOpenShift` terminar antes do B.3.3: a
delegação da subnet depende dele.

#### B.3.3 Rede

1. **Resource groups** → **Create** → nome `rg-hub-aro-hcp-rp`, região *Canada Central* →
   **Review + create**.
2. **Network security groups** → **Create** → RG, nome `nsg-hub-aro-hcp-rp`, região →
   **Review + create**. Não acrescente regras.
3. **Virtual networks** → **Create** → RG, nome `vnet-hub-aro-hcp-rp`, região. Na aba
   **IP addresses**, use o espaço `10.0.0.0/16` e apague a subnet `default` → **Review + create**.
4. VNet criada → **Subnets** → **+ Subnet**: nome `snet-workers`, faixa `10.0.0.0/24`,
   **Network security group** = `nsg-hub-aro-hcp-rp` → **Add**.
5. **+ Subnet** de novo: nome `snet-integration`, faixa `10.0.1.0/24`, o mesmo NSG, e em
   **Subnet delegation** escolha `Microsoft.RedHatOpenShift/hcpOpenShiftClusters` → **Add**.
6. Confira em **Subnets**: as duas com o NSG, e só a `snet-integration` com a delegação.

#### B.3.4 Managed identities

**Managed Identities** → **Create** → subscription, RG `rg-hub-aro-hcp-rp`, região *Canada Central*,
nome `hub-aro-hcp-rp-<sufixo>` → **Review + create**. Repita para os 13 sufixos de
[3.4](#34-managed-identities):

- [ ] `hub-aro-hcp-rp-cp-cluster-api-azure`
- [ ] `hub-aro-hcp-rp-cp-control-plane`
- [ ] `hub-aro-hcp-rp-cp-cloud-controller-manager`
- [ ] `hub-aro-hcp-rp-cp-ingress`
- [ ] `hub-aro-hcp-rp-cp-disk-csi-driver`
- [ ] `hub-aro-hcp-rp-cp-file-csi-driver`
- [ ] `hub-aro-hcp-rp-cp-image-registry`
- [ ] `hub-aro-hcp-rp-cp-cloud-network-config`
- [ ] `hub-aro-hcp-rp-cp-kms` (só com KMS)
- [ ] `hub-aro-hcp-rp-dp-disk-csi-driver`
- [ ] `hub-aro-hcp-rp-dp-file-csi-driver`
- [ ] `hub-aro-hcp-rp-dp-image-registry`
- [ ] `hub-aro-hcp-rp-service-managed-identity`

Confira no RG: filtre por tipo *Managed Identity*, devem aparecer 13.

#### B.3.5 Key Vault e chave do etcd

1. **Key vaults** → **Create** → RG, nome `kv-hub-aro-hcp-rp`, região. Na aba
   **Access configuration**, *Permission model* = **Azure role-based access control**. Na aba
   **Networking**, deixe o acesso público ligado → **Review + create**. Se o portal disser que o nome
   já existe e nenhum vault seu o usa, ele está em *soft-delete*: **Key vaults** → **Manage deleted
   vaults** → selecione → **Purge**.
2. Vault criado → **Access control (IAM)** → **Add** → **Add role assignment** →
   **Key Vault Crypto Officer** → *Assign access to*: **User, group, or service principal** →
   **+ Select members** → você → **Review + assign**.
3. Espere alguns minutos (o papel demora a valer) → **Objects** → **Keys** → **Generate/Import** →
   *Options*: **Generate**, nome `etcd-kms-key`, *Key type* **RSA**, *RSA key size* **2048** →
   **Create**. Se der erro de permissão, espere mais um pouco e repita.
4. Abra a chave: o identificador da **current version** é o `KMS_KEY_VERSION`. Não precisa anotar, o
   B.3.7 lê sozinho.

#### B.3.6 Papéis

Cada atribuição se faz no recurso do **escopo**: **Access control (IAM)** → **Add** →
**Add role assignment**:

1. Aba **Role**: procure o nome do papel (está em *Job function roles*) → **Next**.
2. Aba **Members**: *Assign access to* = **Managed identity** → **+ Select members** → *Managed
   identity* = **User-assigned managed identity** → escolha uma ou mais identidades → **Select**.
3. **Review + assign**.

Quando duas identidades levam o mesmo papel no mesmo escopo, selecione as duas de uma vez. Agrupadas
por escopo, as 28 atribuições de [3.6](#36-papéis) ficam assim (nomes sem o prefixo
`hub-aro-hcp-rp-`):

**Na VNet `vnet-hub-aro-hcp-rp`** (10 atribuições, 8 telas):

| Papel | Identidades |
|---|---|
| Azure Red Hat OpenShift Hosted Control Planes Cluster API Provider | `cp-cluster-api-azure` |
| Azure Red Hat OpenShift Hosted Control Planes Control Plane Operator | `cp-control-plane` |
| Azure Red Hat OpenShift Cloud Controller Manager | `cp-cloud-controller-manager` |
| Azure Red Hat OpenShift Cluster Ingress Operator | `cp-ingress` |
| Azure Red Hat OpenShift File Storage Operator | `cp-file-csi-driver`, `dp-file-csi-driver` |
| Azure Red Hat OpenShift Image Registry Operator | `cp-image-registry`, `dp-image-registry` |
| Azure Red Hat OpenShift Network Operator | `cp-cloud-network-config` |
| Azure Red Hat OpenShift Hosted Control Planes Service Managed Identity | `service-managed-identity` |

**No NSG `nsg-hub-aro-hcp-rp`** (5 atribuições, 4 telas):

| Papel | Identidades |
|---|---|
| Azure Red Hat OpenShift Hosted Control Planes Control Plane Operator | `cp-control-plane` |
| Azure Red Hat OpenShift Cloud Controller Manager | `cp-cloud-controller-manager` |
| Azure Red Hat OpenShift File Storage Operator | `cp-file-csi-driver`, `dp-file-csi-driver` |
| Azure Red Hat OpenShift Hosted Control Planes Service Managed Identity | `service-managed-identity` |

**No Key Vault `kv-hub-aro-hcp-rp`** (1): **Key Vault Crypto User** → `cp-kms`.

**Em cada identidade `cp-*`** (9 telas, uma por identidade, inclusive `cp-disk-csi-driver` e
`cp-kms`): abra a identidade → IAM → **Reader** → `service-managed-identity`.

**Em cada identidade `dp-*`** (3 telas): abra a identidade → IAM →
**Azure Red Hat OpenShift Federated Credential** → `service-managed-identity`.

Para conferir: em cada escopo, **Access control (IAM)** → **Role assignments**.

#### B.3.7 Saída: troca obrigatória

> **⚠ Troca obrigatória.** O arquivo de saída ([3.7](#37-saída)) e os passos 2 a 4 (cluster, node
> pool, acesso) só existem pelo script. Abra o **Cloud Shell** (ou um terminal com `az` ≥ 2.93) e
> siga daqui em diante por lá.

No Cloud Shell:

```bash
git clone -b devops <url-deste-repositório> gitops-infra && cd gitops-infra
cp devops/aro-hcp/aro-hcp.env.example devops/aro-hcp/aro-hcp.env
# preencha com os MESMOS nomes e valores usados no portal (capítulo 2)
./devops/aro-hcp/prereqs-azure.sh saida          # só lê do Azure e grava o .saida
./devops/aro-hcp/prereqs-azure.sh --dry-run      # tudo deve aparecer como "já existe"
./devops/aro-hcp/criar-cluster.sh                # passos 2 a 4
```

Se o az do Cloud Shell estiver abaixo de 2.93, o script instala um mais novo num venv dentro do seu
home ([A.2](#a2-azure-cli-e-o-venv)), sem sudo. O `--dry-run` também mostra se algo do B.3 ficou faltando
ou diferente: um papel que não aparece como "já atribuído", por exemplo.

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

### 5.2 Autenticação: dois OIDC diferentes, e nenhum OAuth interno

No ARO HCP aparecem **dois usos de OIDC** que não têm nada a ver um com o outro. Confundir os dois é a
dúvida mais comum.

| | ① Cluster → Azure (*workload identity*) | ② Pessoas → cluster (*external auth*) |
|---|---|---|
| Pergunta que responde | "Este operator pode criar um disco, um load balancer, um blob no Azure?" | "Quem é esta pessoa no console ou no `oc`?" |
| Quem emite o token | O **próprio cluster**. O issuer é público, em `properties.platform.issuerUrl` (`https://<região>.oic.aro-hcp.azure.com/…`) | O **Entra ID** do tenant (`https://login.microsoftonline.com/<tenant>/v2.0`) |
| Quem confia no token | O Entra ID, pelas *federated credentials* das identidades `dp-*` | O API server e o console do cluster, pelo recurso `external-auth` |
| Quem usa | Operators: ingress (load balancer), CSI de disco e de file, image registry, cloud controller, rede | Pessoas |
| Onde é configurado | Na criação, sozinho, a partir das identidades e papéis do [capítulo 3](#3-pré-requisitos-do-azure-o-que-precisa-existir) | À mão, no [capítulo 6](#6-integração-com-o-microsoft-entra-id) |
| Precisa de app registration? | **Não** | **Sim** |

#### ① Cluster → Azure: é o que provisiona ingress, storage etc.

O cluster não guarda senha nem *service principal* para falar com o Azure. Cada operator usa uma das
managed identities do capítulo 3:

- **Operators do control plane** (`cp-*`) rodam do lado da Microsoft. O serviço do ARO HCP usa essas
  identidades em nome do cluster. Por isso a `service-managed-identity` recebe *Reader* em cada `cp-*`.
- **Operators que rodam nos workers** (`dp-*`) trocam o token da própria *service account* do
  Kubernetes por um token do Azure. O Entra ID aceita a troca porque a identidade tem uma *federated
  credential* que confia no issuer do cluster **e** naquela service account específica. Quem cria essas
  federated credentials é a `service-managed-identity`, e por isso ela tem o papel *Federated
  Credential* nas `dp-*`.

Para ver no seu cluster:

```bash
az identity federated-credential list -g "$CUSTOMER_RG_NAME" \
  --identity-name "$CLUSTER_NAME-dp-file-csi-driver" --query "[].subject" -o tsv
# system:serviceaccount:openshift-cluster-csi-drivers:azure-file-csi-driver-controller-sa
# system:serviceaccount:openshift-cluster-csi-drivers:azure-file-csi-driver-node-sa
# system:serviceaccount:openshift-cluster-csi-drivers:azure-file-csi-driver-operator
```

Nada disso envolve usuários, o console ou a app registration do capítulo 6.

#### ② Pessoas → cluster: o "OAuth externo"

Num OpenShift comum (IPI), o login passa pelo **servidor OAuth interno** do OpenShift
(`oauth-openshift`), configurado com *identity providers* (o `charts/identity-provider` deste
repositório). **No ARO HCP esse servidor não existe.** A autenticação é **externa**
(`authentication.config` com `type: OIDC`): o API server e o console confiam direto nos tokens do
Entra ID.

Sobre os nomes: OIDC é uma camada sobre o OAuth 2.0. Quando se fala em "OAuth externo" aqui, é isso:
o Entra ID faz o papel de provedor, e a **app registration** é o cliente OAuth/OIDC cadastrado nele
em nome do cluster.

As consequências:

- **Sem o ② configurado, o console não é instalado.** Só os pods `downloads` aparecem em
  `openshift-console`, e a URL do console responde *"Application is not available"* (503). O operator
  mostra `no OIDC client found` e `secret "console-oauth-config" not found`.
- Até lá, o único acesso é a credencial admin de 24 h (5.1).
- Usuários e grupos vêm dos claims do token do Entra ID. O RBAC é feito sobre esses nomes.

O [capítulo 6](#6-integração-com-o-microsoft-entra-id) configura o ②.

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

Depois disso, siga o bootstrap do repositório ([`bootstrap/`](../../bootstrap/README.md)) e o
[`devops/README.md`](../README.md).

---

## 6. Integração com o Microsoft Entra ID

O objetivo é que usuários do tenant entrem no **console** e no **`oc`** com a própria conta, sem
depender da credencial admin de 24 h. É o OIDC ② de [5.2](#52-autenticação-dois-oidc-diferentes-e-nenhum-oauth-interno).
Uma única *app registration* serve aos dois clientes do OpenShift: o `console` (Confidential, com
secret) e o `cli` (Public).

> Esta parte **não** é feita pelos scripts. Ela cria objetos no **Entra ID corporativo**, visíveis fora
> do cluster.

### 6.0 Quem cria a app registration: dois modelos

| | Modelo A: a equipe de PaaS cria | Modelo B: a equipe de nuvem cria |
|---|---|---|
| Quando | A equipe de PaaS tem a role **Application Developer** no tenant, ou o tenant deixa qualquer usuário registrar apps | O Entra ID é da equipe de nuvem/identidade, e o time de OpenShift **não** pode criar apps |
| Quem faz a 6.2 | A própria equipe de PaaS ([6.2.A](#62a-modelo-a-a-equipe-de-paas-cria-o-app)) | A equipe de nuvem, a partir de um pedido da equipe de PaaS ([6.2.B](#62b-modelo-b-a-equipe-de-nuvem-cria-o-app)) |
| Do 6.3 em diante | Equipe de PaaS | Equipe de PaaS, com os dados que a equipe de nuvem devolveu |
| Mudanças futuras (redirect, secret, grupos) | Equipe de PaaS | Pedido à equipe de nuvem ([6.8](#68-manutenção)) |

Nos dois modelos, a equipe de PaaS precisa só de: acesso ao recurso do cluster no Azure (Contributor
no RG, para o `external-auth`) e da credencial admin do cluster (5.1). Nenhuma permissão no Entra ID.

> **Meio-termo comum:** a equipe de nuvem cria o app (modelo B) e coloca alguém da equipe de PaaS como
> **Owner** *daquele* app. Um owner pode trocar redirect URIs e gerar secrets só naquele app, sem
> nenhum direito no resto do tenant. Assim, as mudanças da 6.8 deixam de depender de chamado.

### 6.1 Variáveis

```bash
export PATH="$HOME/.local/share/azure-cli-venv/bin:$PATH"
source devops/aro-hcp/aro-hcp.env

TENANT_ID=$(az account show --query tenantId -o tsv)
CONSOLE_URL=$(az aro hcp cluster show -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" --query properties.console.url -o tsv)
API_URL=$(az aro hcp cluster show -n "$CLUSTER_NAME" -g "$CUSTOMER_RG_NAME" --query properties.api.url -o tsv)
ISSUER_URL="https://login.microsoftonline.com/${TENANT_ID}/v2.0"
echo "callback do console: ${CONSOLE_URL}/auth/callback"
```

O `CONSOLE_URL` só existe depois que o cluster foi criado (passo 2). Ele muda se o cluster for
recriado, e a redirect URI precisa acompanhar.

Rode os blocos do capítulo 6 **a partir da raiz do repositório** e **no mesmo terminal**: as variáveis
não são gravadas em arquivo. Se o `source` reclamar de `No such file`, você está fora da raiz e as
variáveis ficam vazias (sintoma: `-c: Invalid format: ''` no `external-auth create`). Em terminal
novo, repita esta 6.1 e recarregue `CLIENT_ID`/`CLIENT_SECRET` (6.2.A, passo final, ou 6.2.B, passo 5).

De onde vem cada variável usada no capítulo:

| Variável | Modelo A (PaaS cria o app) | Modelo B (nuvem cria o app) | Usada em |
|---|---|---|---|
| `CLUSTER_NAME`, `CUSTOMER_RG_NAME` | `aro-hcp.env` | `aro-hcp.env` | 6.1, 6.3 |
| `CONSOLE_URL`, `API_URL` | 6.1 (`az aro hcp cluster show`) | 6.1, pela equipe de PaaS, **antes** do pedido | 6.2, 6.7 |
| `TENANT_ID`, `ISSUER_URL` | 6.1 (`az account show`) | 6.1, e conferido com o *Directory (tenant) ID* devolvido | 6.3, 6.7 |
| `CLIENT_ID` | 6.2.A (`az ad app create`) | devolvido pela equipe de nuvem (6.2.B, passo 5) | 6.3, 6.6, 6.7 |
| `CLIENT_SECRET` | 6.2.A (`az ad app credential reset`) | devolvido pela equipe de nuvem (6.2.B, passo 5) | 6.4 (só o console usa) |

Ou seja: no modelo B, **as URLs nascem do lado da equipe de PaaS** (6.1, logo depois do cluster
criado) e seguem no pedido; o que volta da equipe de nuvem são só os IDs e o secret.

### 6.2 App registration no Entra ID

O que o app precisa ter, nos dois modelos:

| Item | Valor | Por quê |
|---|---|---|
| Tipo de conta | *Accounts in this organizational directory only* (`AzureADMyOrg`) | Só contas do tenant. |
| Redirect URI do console | `https://console-openshift-console.apps.<domínio>/auth/callback` (plataforma **Web**) | O console troca o código por token no servidor. |
| Redirect URI do `oc` | `http://localhost` (plataforma **Mobile and desktop applications**, sem porta) | O `oc get-token` (exec plugin `oc-oidc`) abre um servidor local numa porta livre para receber o código. Para `localhost` o Entra ID aceita qualquer porta. |
| *Allow public client flows* | **Yes** (`isFallbackPublicClient`) | O `oc` é cliente público: troca o código com PKCE, sem client secret. Sem isso, ou com `localhost` na plataforma *Web*, o login falha com `AADSTS7000218`. |
| Client secret | validade combinada (aqui, 1 ano) | Usado só pelo console. **Anote a validade** e renove antes (6.8). |
| Permissões de API | as padrão (`User.Read` do Microsoft Graph, delegada) | O login usa só os escopos `openid` e `profile`. |
| Service principal (*Enterprise application*) | criado | Sem ele o tenant não emite tokens para o app. O portal cria sozinho. |
| Claim de grupos | opcional (6.6) | Só para RBAC por grupo. |

O `oc` é cliente público: quem faz login recebe só o client ID. O client secret fica com o console,
no cofre e no cluster, e não precisa ser distribuído.

#### 6.2.A Modelo A: a equipe de PaaS cria o app

```bash
CLIENT_ID=$(az ad app create \
  --display-name "${CLUSTER_NAME}-auth" \
  --sign-in-audience AzureADMyOrg \
  --web-redirect-uris "${CONSOLE_URL}/auth/callback" \
  --public-client-redirect-uris "http://localhost" \
  --is-fallback-public-client true \
  --query appId -o tsv)

az ad sp create --id "$CLIENT_ID"          # service principal no tenant (necessário para emitir tokens)

CLIENT_SECRET=$(az ad app credential reset --id "$CLIENT_ID" --append --years 1 \
  --display-name console --query password -o tsv)
```

Guarde `CLIENT_SECRET` num cofre de segredos. Ele não aparece de novo. Siga para a 6.3.

#### 6.2.B Modelo B: a equipe de nuvem cria o app

**1. A equipe de PaaS levanta os dados** (com o cluster já criado, variáveis da 6.1):

```bash
echo "Nome sugerido:        ${CLUSTER_NAME}-auth"
echo "Redirect URI console: ${CONSOLE_URL}/auth/callback"
echo "Redirect URI oc:      http://localhost  (Mobile and desktop applications, public client flows: Yes)"
```

**2. A equipe de PaaS abre o pedido.** Modelo de texto para o chamado:

```text
Assunto: App registration para login do OpenShift (ARO HCP) <nome-do-cluster> no Entra ID

Precisamos de uma app registration para o login de usuários do tenant no console e no CLI (oc)
do cluster OpenShift <nome-do-cluster>. O cluster usa o Entra ID como provedor OIDC.

1. Nome: <nome-do-cluster>-auth
2. Supported account types: Accounts in this organizational directory only (single tenant)
3. Redirect URIs:
     plataforma Web: https://console-openshift-console.apps.<domínio>/auth/callback
     plataforma Mobile and desktop applications: http://localhost
   e em Authentication > Advanced settings: Allow public client flows = Yes
4. Client secret com validade de <12 meses>, entregue pelo <cofre/canal seguro>, com a data de expiração
5. Permissões de API: as padrão (Microsoft Graph User.Read, delegada). Não precisa de outras.
6. (Opcional, para RBAC por grupo) Token configuration: groups claim = Security groups
   (ou "Groups assigned to the application"), e os object IDs dos grupos abaixo:
     <grupo dos administradores do OpenShift>
     <grupo de leitura>
7. (Opcional) Enterprise application com "Assignment required = Yes", liberado só para os grupos acima
8. (Opcional) Incluir <pessoa da equipe de PaaS> como Owner do app, para manter redirect URIs e secrets

Precisamos receber de volta:
  - Directory (tenant) ID
  - Application (client) ID
  - O VALOR do client secret (não o "Secret ID") e a data de expiração
  - Se pedido o item 6: os object IDs dos grupos
```

**3. A equipe de nuvem cria o app.** Pelo portal:

1. **Microsoft Entra ID** → **App registrations** → **New registration** → nome, *Accounts in this
   organizational directory only*, *Redirect URI*: plataforma **Web** e a URL do console →
   **Register**.
2. **Authentication** → **Add a platform** → *Mobile and desktop applications* → em *Custom redirect
   URIs*, `http://localhost` → **Configure**. Em *Advanced settings*, **Allow public client flows** →
   **Yes** → **Save**. A URI `http://localhost` não vai na plataforma *Web*.
3. **Certificates & secrets** → **New client secret** → validade → **Add**. Copie a coluna **Value**
   na hora: ela não aparece de novo.
4. (Opcional) **Token configuration** → **Add groups claim** → *Security groups* → **Add**.
5. (Opcional) **Owners** → **Add owners** → a pessoa da equipe de PaaS.
6. **Overview**: copie **Application (client) ID** e **Directory (tenant) ID**.

Ou pelo terminal, os mesmos comandos da 6.2.A com as URLs do pedido.

**4. O que a equipe de PaaS precisa receber de volta:**

| Dado | Onde a equipe de nuvem encontra | Vira |
|---|---|---|
| Directory (tenant) ID | Overview do app | `TENANT_ID` (e o `ISSUER_URL`) |
| Application (client) ID | Overview do app | `CLIENT_ID` |
| Valor do client secret | Certificates & secrets, na criação | `CLIENT_SECRET` |
| Data de expiração do secret | Certificates & secrets | agenda da renovação (6.8) |
| Redirect URIs cadastradas | Authentication | conferência: precisam bater com o pedido |
| Object IDs dos grupos (se 6.6) | Entra ID → Groups → grupo → Overview | `--group=` do RBAC (6.6) |

> O *Secret ID* que aparece ao lado do valor **não** é o secret. Com ele o login falha com
> `AADSTS7000215: Invalid client secret provided`.

**5. A equipe de PaaS carrega os dados e segue para a 6.3.** O pedido pode levar dias: o terminal
da 6.1 provavelmente já foi fechado. Repita a 6.1 (ela recria `CONSOLE_URL`, `API_URL`
e `ISSUER_URL`) e então:

```bash
CLIENT_ID=<application-client-id>
read -rsp "client secret: " CLIENT_SECRET; echo      # não fica no histórico do shell

# o tenant devolvido tem de ser o mesmo da subscription; se não for, o ISSUER_URL usa o devolvido
[[ "$TENANT_ID" == "<directory-tenant-id>" ]] || echo "ATENÇÃO: tenant diferente do da subscription"
```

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

No modelo B, a primeira linha é pedido à equipe de nuvem: **Token configuration** → **Add groups claim**
(item 6 do pedido da 6.2.B), que também informa os object IDs.

O claim `groups` traz o **object ID** do grupo, não o nome. Em tenants grandes, quem pertence a mais de
~200 grupos recebe um token sem a lista (*groups overage*). Nesse caso, prefira **App roles** ou
"Groups assigned to the application" (`ApplicationGroup`).

### 6.7 Login pelo `oc`

Quem está no terminal da 6.1 já tem todas as variáveis. Quem faz o login normalmente **não** está: é
outra pessoa, ou outro dia, e muitas vezes sem acesso à subscription (sem `az`). Para essa pessoa a
equipe de PaaS entrega os valores abaixo. Nenhum é segredo: o `oc` não usa client secret. Para
gerar a lista, no terminal da 6.1:

```bash
printf 'API_URL=%s\nISSUER_URL=%s\nCLIENT_ID=%s\n' "$API_URL" "$ISSUER_URL" "$CLIENT_ID"
# sem o terminal da 6.1: API_URL=$(oc --context hub whoami --show-server)
```

Quem vai logar carrega os valores recebidos:

```bash
API_URL=https://api.<domínio>:443
ISSUER_URL=https://login.microsoftonline.com/<directory-tenant-id>/v2.0
CLIENT_ID=<application-client-id>
```

E faz o login:

```bash
oc login "$API_URL" \
  --exec-plugin=oc-oidc \
  --client-id="$CLIENT_ID" \
  --issuer-url="$ISSUER_URL" \
  --extra-scopes=profile

oc auth whoami          # deve mostrar o seu preferred_username
```

O navegador abre o login do Entra ID. O retorno chega em `http://localhost:<porta>`, numa porta
livre escolhida pelo `oc`. Não há client secret no `oc login`: o app trata o `oc` como cliente
público (6.2).

> **`AADSTS7000218: The request body must contain … 'client_assertion' or 'client_secret'`**: o app
> não está como cliente público. Confira e corrija (no modelo B, peça à equipe de nuvem):
> ```bash
> az ad app show --id "$CLIENT_ID" --query "{web:web.redirectUris, desktop:publicClient.redirectUris, publico:isFallbackPublicClient}"
> az ad app update --id "$CLIENT_ID" --web-redirect-uris "${CONSOLE_URL}/auth/callback" \
>   --public-client-redirect-uris "http://localhost" --is-fallback-public-client true
> ```
> `http://localhost` não pode ficar na plataforma *Web*. A mudança leva 1 a 2 minutos para valer.

### 6.8 Manutenção

| Tarefa | Modelo A (equipe de PaaS, no terminal) | Modelo B (pedido à equipe de nuvem) |
|---|---|---|
| Validade do secret | `az ad app show --id "$CLIENT_ID" --query "passwordCredentials[].endDateTime"` | Data informada na entrega (6.2.B, passo 4). Agende o pedido de renovação com folga. |
| Renovar o secret | `az ad app credential reset --id "$CLIENT_ID" --append …` | Pedir um **novo** secret sem apagar o atual, e só pedir a remoção do antigo depois da troca |
| Trocar o secret no cluster | `oc set data secret/$SECRET_NAME -n openshift-config clientSecret=…` (quem usa `oc` não é afetado) | Igual: é feito pela equipe de PaaS |
| Domínio do console mudou (cluster recriado) | Atualizar a redirect URI do console no app | Pedir a troca da redirect URI do console |
| RBAC por grupo (6.6) | `az ad app update … groupMembershipClaims=SecurityGroup` | Pedir o groups claim e os object IDs dos grupos |
| Remover a integração | `az aro hcp cluster external-auth delete … -n entra` e `az ad app delete --id "$CLIENT_ID"` | O `external-auth delete` é da equipe de PaaS. Pedir a remoção do app |

Se alguém da equipe de PaaS for **Owner** do app (6.0), as linhas do modelo B que mexem no app
podem ser feitas por essa pessoa, com os comandos do modelo A.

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
| `azure-cli 2.83 < 2.93` | az do sistema antigo | Os scripts instalam no venv ([A.2](#a2-azure-cli-e-o-venv)). |
| `NoRegisteredProviderFound … for location 'eastus'` | ARO HCP não existe na região | Usar uma região da lista do `verificar`. |
| Node pool eterno em `Provisioning`; `RequestDisallowedByPolicy` no RG `arohcp-…` | Azure Policy do management group nega VMs na região | Trocar de região, ou pedir exceção aos administradores do pool. Recriar tudo (região é imutável). |
| `quota … 10 vCPUs livres, precisa 24` | Quota da família ou regional | Pedir aumento (Portal → Quotas), ou trocar `NP_VM_SIZE`/região. |
| Console: *Application is not available* / 503 | Autenticação externa sem client do console | [Capítulo 6](#6-integração-com-o-microsoft-entra-id). |
| `clusterversion`: `Unable to apply 4.x: the cluster operator console is not available` (`RouteHealthAvailable … 503`) logo após criar o cluster | Esperado: sem autenticação externa o console não é instalado | Fazer o [capítulo 6](#6-integração-com-o-microsoft-entra-id). Some sozinho ao final da 6.4. |
| Console continua 503 com o `external-auth` em `Succeeded`; em `openshift-console` só existe o deployment `downloads` | Falta o Secret do client do console em `openshift-config` | [6.4](#64-secret-do-console-no-cluster). Em 1 a 3 min o deployment `console` aparece. |
| `external-auth create`: `-c: Invalid format: '' does not fully match regular expression …` | `CLUSTER_NAME` vazio (terminal novo, ou `source` fora da raiz do repositório). Em geral `CLIENT_ID`/`ISSUER_URL` também estão vazios | Refazer a [6.1](#61-variáveis) a partir da raiz e conferir as variáveis antes do `create`. |
| Login: `AADSTS50011: The redirect URI 'http://localhost:<porta>' … does not match` | `http://localhost` não está na plataforma *Mobile and desktop applications* do app (ou a URL do console não está em *Web*). Também acontece quando o `CLIENT_ID` é de **outro app** (reaproveitado de outro ambiente) | Conferir com `az ad app show --id "$CLIENT_ID" --query "{web:web.redirectUris, desktop:publicClient.redirectUris}"`. Se o app não é o do cluster, criar um dedicado (6.2) e refazer 6.3 (`external-auth delete` + `create`) e 6.4 (`oc set data secret/…`). Se só falta a URI, ver 6.7. Propagação: 1 a 2 min. |
| Login: `AADSTS7000218: … must contain … 'client_assertion' or 'client_secret'` | O app trata o `oc` como confidencial: `http://localhost` na plataforma *Web* ou *Allow public client flows* desligado (apps criados por versões antigas do `entra-id.sh`) | [6.7](#67-login-pelo-oc): mover `http://localhost` para cliente público e ligar `--is-fallback-public-client`. `./raiz.sh entra` (ou `criar-cluster.sh entra`) corrige sozinho no modelo A. |
| Console: `AADSTS7000215: Invalid client secret provided` | Usado o *Secret ID* em vez do valor, ou secret de outro app | Gerar um secret novo (6.8) e atualizar o Secret do console (6.4). |
| `oc get co authentication`: `NotFound` | Esperado com OIDC externo: o OAuth interno do OpenShift é desligado | Nada a fazer. |
| `criar-cluster.sh`/`prereqs-azure.sh`: `KMS_ENABLED=false, mas o 'az aro hcp cluster create' atual exige KMS`. Sem a checagem, o Azure responde `must be specified when encryptionType is KMS` / `a user-assigned identity for the kms control plane operator is required` | A extensão `aro` da CLI força `keyManagementMode=CustomerManaged` | `KMS_ENABLED="true"` no `aro-hcp.env` e rodar `prereqs-azure.sh` de novo ([3.5](#35-key-vault-e-chave-do-etcd-kms_enabledtrue)). |
| `resposta das Azure Policies ilegível: verificação de região NÃO feita` | A leitura das policies falhou (permissão ou erro transitório) | A criação segue, mas sem a garantia da região: confira à mão as policies de `allowedLocations` do management group. |
| `oc login -u <usuário>`: `couldn't get …/.well-known/oauth-authorization-server: unexpected response status 404` | Com login externo (Entra ID) não existe o OAuth interno do OpenShift: usuário e senha não funcionam no `oc` | Usar o exec plugin: `oc login --exec-plugin=oc-oidc …` ([6.7](#67-login-pelo-oc)). |
| Navegador: *This site can't be reached* em `localhost:<porta>` depois de logar no Entra ID | O `oc login` foi interrompido antes do callback, ou o navegador resolveu `localhost` para IPv6 (`::1`) e o `oc` escuta só em `127.0.0.1` | Deixe o `oc login` rodando até concluir. Se persistir, troque `localhost` por `127.0.0.1` na URL da barra de endereços e recarregue. |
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
| `criar-cluster.sh` | Cluster, node pool e acesso. Etapas: `cluster` `nodepool` `acesso` `status` `logs` `tudo` (padrão), e `entra` e `importar` (capítulo 10), que não fazem parte do `tudo`. |
| `entra-id.sh` | Etapa `entra`: o capítulo 6 automatizado (app, `external-auth`, Secret do console, `cluster-admin`). |
| `importar.sh` | Etapa `importar`: pull secret da Red Hat no cluster, `ManagedCluster` e importação no ACM do hub. |
| `tests/` | Testes dos scripts com stubs de `az` e `oc`: `python3 -m unittest discover -s devops/aro-hcp/tests`. |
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

---

## 10. Laboratórios (outros clusters)

Um laboratório é outro ARO HCP, criado pelos **mesmos scripts** do cluster-raiz e importado no ACM
do hub. Nada vai para o Git: o `.env` do laboratório e o pull secret ficam fora dele, e os segredos
ficam no cofre da plataforma e no próprio cluster.

```
 creds/pull-secret.txt  (uma vez)
 aro-hcp.env.<nome>  ── prereqs-azure.sh ──▶ rede, identidades, Key Vault do etcd
                     ── criar-cluster.sh ──▶ cluster + node pool + acesso (contexto <nome>)
                     ── … entra ───────────▶ app <nome>-auth, login no console e no oc
                     ── … importar ────────▶ pull secret, ManagedCluster, agente do ACM
```

### 10.1 Uma vez: o pull secret da Red Hat

Um ARO HCP novo só baixa imagens do registry da Microsoft. O agente do ACM vem do
`registry.redhat.io` e, sem o pull secret, fica em `ImagePullBackOff`. A etapa `importar` lê o
arquivo `creds/pull-secret.txt` e para logo no começo se ele não existir:

```bash
# baixar em https://console.redhat.com/openshift/downloads (Pull secret)
mkdir -p creds && mv ~/Downloads/pull-secret.txt creds/ && chmod 600 creds/pull-secret.txt
git status --short creds/        # não deve listar nada: creds/ está no .gitignore
```

É o mesmo arquivo do passo 0 do [`plataforma/README.md`](../../plataforma/README.md).

### 10.2 Criar um laboratório

```bash
cp devops/aro-hcp/aro-hcp.env.example devops/aro-hcp/aro-hcp.env.lab1   # fora do Git
#   CLUSTER_NAME=lab1, CUSTOMER_RG_NAME=rg-lab1, KEYVAULT_NAME=kv-lab1 (nome global!),
#   HUB_CONTEXT=lab1   ← o contexto do PRÓPRIO laboratório, nunca "hub"
#   PLATAFORMA_KEYVAULT=<cofre da plataforma>, ACM_LABELS="env=lab"
export ARO_HCP_ENV=devops/aro-hcp/aro-hcp.env.lab1

./devops/aro-hcp/prereqs-azure.sh            # ~5 min
./devops/aro-hcp/criar-cluster.sh            # ~25 min: cluster, node pool, contexto lab1
./devops/aro-hcp/criar-cluster.sh entra      # ~3 min: login pelo Entra ID
./devops/aro-hcp/criar-cluster.sh importar   # ~3 min: aparece no ACM com a versão do OpenShift
```

- **`HUB_CONTEXT`**: no `.env` de um laboratório, é o nome dele. Com `hub`, a etapa `acesso`
  gravaria o kubeconfig do laboratório por cima do contexto do cluster-raiz, e por isso ela recusa.
- **Contexto do hub expirado**: a etapa `importar` avisa. Para renovar, use o `.env` do hub:
  `ARO_HCP_ENV=devops/aro-hcp/aro-hcp.env ./devops/aro-hcp/criar-cluster.sh acesso`.
- **Etapa `entra` é obrigatória.** Sem login externo, o console do ARO HCP não sobe, o
  `ClusterVersion` não completa e o ACM mostra só a versão do Kubernetes (`v1.3x`).
- **Quem roda `entra`** precisa poder criar apps no tenant (ou usar o modelo B, abaixo) e ter
  **Key Vault Secrets Officer** no cofre da plataforma:
  `az role assignment create --assignee <seu UPN> --role "Key Vault Secrets Officer" --scope $(az keyvault show -n <cofre> --query id -o tsv)`.
- **Outra subscription**: faça `az login` / `az account set` nela antes do `prereqs-azure.sh`.

### 10.3 Modelo B: o app é da equipe de nuvem

Se você não pode criar apps no Entra ID, peça o app à equipe de nuvem com o texto da 6.2.B. Depois,
coloque `ENTRA_CLIENT_ID=<application-client-id>` no `.env` do laboratório e rode a etapa `entra`. Ela
não cria nem altera o app: só pede o client secret (sem eco), guarda-o no cofre da plataforma e faz
o resto (external-auth, Secret do console, `cluster-admin`).

### 10.4 Login pelo `oc`

É a seção 6.7. O client ID é o do app `<nome>-auth`
(`az ad app list --display-name <nome>-auth --query "[?displayName=='<nome>-auth'].appId" -o tsv`).
O `oc login` não usa client secret; o do console fica no cofre da plataforma, no segredo `entra-<nome>`.

### 10.5 Remover um laboratório

```bash
oc --context hub delete managedcluster lab1          # o ACM remove o agente e o namespace lab1 do hub
az group delete -n rg-lab1 --yes                     # cluster, rede, identidades, Key Vault do etcd
APP=$(az ad app list --display-name lab1-auth --query "[?displayName=='lab1-auth'].appId" -o tsv)   # nome exato
[[ -n "$APP" ]] && az ad app delete --id "$APP"
az keyvault secret delete --vault-name <cofre da plataforma> -n entra-lab1
oc config delete-context lab1
```
