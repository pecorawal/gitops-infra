> **Substituído** por `docs/superpowers/specs/2026-12-17-laboratorios-aro-hcp-simples-design.md` (o chart `charts/hcp/aro` foi removido).

# Chart `charts/hcp/aro`: novo cluster ARO HCP pelo Git, importado no ACM do cluster-raiz

## Por quê

O cluster-raiz (ARO HCP, branch `devops`) foi criado à mão, pelos scripts de `devops/aro-hcp/`,
rodando no notebook. Funcionou, e agora o objetivo é criar **outros** clusters ARO HCP **pelo Git**,
a partir do próprio hub. A ideia é usá-los em testes e demonstrações, criados em série, sem repetir
o roteiro manual.

Cada cluster novo sai **limpo**, sem nenhum operador ou customização além do login pelo Entra ID, e
termina **importado no ACM do cluster-raiz**. Hoje todos usam a mesma subscription, o mesmo tenant
e o mesmo service principal. O desenho, porém, precisa aceitar outras subscriptions sem mudar o
chart.

## Objetivos

- Criar um cluster ARO HCP com um commit: um diretório `clusters-aro-hcp/<nome>/values.yaml`.
- Os mesmos parâmetros do cluster-raiz: região, RG, VNet e subnets, NSG, KMS, versão, channel
  group e node pool.
- O cluster aparece no ACM do hub como `ManagedCluster` disponível, com `clusterSet`, `labels` e
  `addons` parametrizáveis.
- Login no console pelo Entra ID, com **uma app registration por cluster**, criada pelo próprio
  fluxo.
- A credencial é escolhida por cluster (`azure.credentials: <apelido>`). Outra subscription é só
  outro apelido.
- **Nenhum segredo no Git.**

## Fora do escopo

- Destruir o cluster pelo Git. O README do chart documenta a remoção manual: cluster, RG, app do
  Entra ID e segredo no Key Vault.
- Instalar operadores ou qualquer customização no cluster novo.
- Unificar as branches. O ApplicationSet usa a `devops`.
- Tirar o cluster novo das políticas de frota do ACM. "Limpo" quer dizer que **o chart** não
  instala nada. Se as políticas da `seguranca` (`policy-acs-cobertura`, `policy-compliance-pci`)
  estiverem aplicadas no hub, elas alcançam o cluster novo pelo ClusterSet `global`. O README do
  chart avisa disso.
- Outros tipos de HCP. A pasta `charts/hcp/` só deixa o espaço preparado para eles.

## O que seria um fracasso

- Um segredo em texto claro no Git, num ConfigMap ou no log de um Job (client secret do SP ou da
  app).
- Duas cópias divergentes da lógica de criação: os scripts do chart e os de `devops/aro-hcp/`.
- Um erro de parâmetro que só apareça depois de 20 minutos de Job, quando o render poderia ter
  pegado. Exemplo: um `PLACEHOLDER` que sobrou.
- Um resync do Argo CD recriar ou estragar um cluster que já existe. Os passos precisam ser
  idempotentes.
- Quebrar o roteiro manual do cluster-raiz (`devops/aro-hcp/README.md`).

## Restrições

- Azure CLI ≥ 2.93, que já traz o `az aro hcp`. KMS obrigatório, porque o `az aro hcp cluster
  create` exige.
- O Argo CD só passa ao Helm arquivos YAML de valores. O `aro-hcp.env` é **gerado** do
  `values.yaml`.
- O Helm só lê arquivos de dentro do chart. Os scripts vivem em `charts/hcp/aro/files/`.
- Pré-requisitos no tenant e na subscription, uma vez por service principal:
  - os mesmos papéis que o roteiro do raiz exige (Owner, ou Contributor + User Access Administrator,
    capítulo 1);
  - `Application.ReadWrite.All` no Microsoft Graph, com consentimento de admin;
  - `Key Vault Secrets Officer` no Key Vault da plataforma.
- O ESO é o `openshift-external-secrets-operator`, que já está no catálogo (`plataforma/catalogo`,
  operador `eso`, hoje desligado).

## Abordagens consideradas

**Como o chart cria o cluster na Azure:**
1. **Jobs com `az` no hub (escolhida).** Reaproveita os scripts que já criaram o raiz e segue o
   padrão do chart `nsg-rule`. Não exige nada novo no hub. O custo: o Argo CD enxerga o Job, não o
   cluster, e destruir exige um passo próprio.
2. **Azure Service Operator.** O ASO já publica o CRD `HcpOpenShiftCluster` (API 2026-10-01). Seria
   declarativo, mas exigiria mais um operador no hub, não achei suporte oficial, e a chave do Key
   Vault do KMS continuaria precisando de Job. Descartada por enquanto.
3. **CAPZ via ACM.** Ainda não foi lançado (ACM-16258). Descartada.

**Onde fica o `aro-hcp.env`:**
1. **Gerado do `values.yaml` (escolhida).** Um modelo `files/aro-hcp.env.tpl` é preenchido pelo
   Helm e vira ConfigMap. Os erros aparecem no render.
2. Um `.env` por cluster escrito à mão. Seria preciso clonar o repositório dentro do Job, e os erros
   só apareceriam em execução. Descartada.

**De onde vêm os segredos:**
1. **ESO + Azure Key Vault (escolhida).** Rotação e novas subscriptions ficam só no Key Vault. Há um
   único segredo manual: a credencial do próprio ESO.
2. Secret criado à mão no hub. Cada credencial é um passo fora do Git e se perde se o hub for
   recriado.
3. Sealed Secrets ou SOPS. Exigiria mais um operador, e a chave de decifrar vira o ponto sensível.

**Redirect URI e app do Entra ID:**
1. **Uma app por cluster, criada pelo Job (escolhida).** Login isolado por cluster. Exige
   `Application.ReadWrite.All`.
2. Uma app compartilhada, com o Job acrescentando a URI. Exige ser owner da app e deixa os logins
   acoplados.
3. A URI acrescentada à mão. Sobra um passo manual por cluster.

## Desenho

### Estrutura

```
charts/hcp/aro/
├── Chart.yaml
├── values.yaml                padrão documentado; tudo que falta preencher é <MAIUSCULAS>
├── README.md                  uso, pré-requisitos do tenant/subscription, remoção manual
├── files/
│   ├── aro-hcp.env.tpl        mesmo conjunto de variáveis de devops/aro-hcp/aro-hcp.env.example
│   ├── lib-az.sh              ┐
│   ├── prereqs-azure.sh       ├ fonte única (movidos de devops/aro-hcp/)
│   ├── criar-cluster.sh       ┘
│   ├── entra-id.sh            novo: app, secret no Key Vault, external-auth, Secret do console, RBAC
│   └── importar.sh            novo: credencial admin → auto-import-secret
└── templates/                 (nomes a critério de quem implementa)

clusters-aro-hcp/
└── modelo/values.yaml         exemplo comentado, no estilo de clusters/azr-main-dev-01

bootstrap/1-clusters/raiz/appset-aro-hcp.yaml   ApplicationSet (targetRevision: devops)
devops/aro-hcp/{lib-az,prereqs-azure,criar-cluster}.sh → links simbólicos para charts/hcp/aro/files/
```

O diretório `clusters-aro-hcp/modelo/` não pode gerar Application. O ApplicationSet o exclui pelo
nome, ou o modelo fica fora de `clusters-aro-hcp/`. Essa escolha fica com quem implementa.

### `values.yaml`

- **Identidade:** `clusterName`, que tem que ser igual ao nome do diretório, e `environment`.
- **`azure`:**
  - `credentials`: o apelido. Ele escolhe o segredo `sp-<apelido>` no Key Vault.
  - `keyVaultStore`: o nome do `ClusterSecretStore`, com padrão `azure-kv-plataforma`.
- **`aroHcp`:** espelho do `aro-hcp.env`.
  - `location`, `resourceGroup`, `vnet` (nome e CIDR), `subnets` (workers e integração, nome e
    CIDR), `nsg`.
  - `kms` (`keyVaultName`, `keyName`). O `enabled` é sempre `true` e a validação recusa `false`.
  - `version`, `channelGroup`.
  - `nodePool` (`name`, `version`, `vmSize`, `replicas`).
  - Os nomes têm padrão derivado de `clusterName`, como no raiz: `rg-<cluster>`, `vnet-<cluster>`
    etc.
- **`entraId`:**
  - `enabled`, com padrão `true`;
  - `admins`: lista de UPNs que recebem `cluster-admin`;
  - `secretValidity`, com padrão de 1 ano;
  - `callbackPort` do `oc`, com padrão `8000`.
- **`acm`:** `clusterSet`, `labels` (incluindo
  `apps.open-cluster-management.io/replicate-to-argocd: "true"`) e `addons`, com os mesmos padrões
  de `clusters/azr-main-dev-01/values.yaml`.
- **`job`:** `image`, `imageTag`, `timeoutSeconds`.

O render **falha** quando sobra `<MAIUSCULAS>` ou `PLACEHOLDER`, ou quando falta `clusterName` ou
`azure.credentials`. É o mesmo padrão de `_validate.tpl` do `cluster-bundle`.

### Credenciais

- **No Key Vault da plataforma**, um por subscription, o segredo `sp-<apelido>`. Ele é um JSON com
  `tenantId`, `subscriptionId`, `clientId` e `clientSecret`.
- **No namespace do cluster no hub**, um `ExternalSecret` do chart materializa esse segredo como o
  Secret que os Jobs montam. Ele vira variáveis de ambiente e nunca entra no ConfigMap.
- **O `ClusterSecretStore` (`azure-kv-plataforma`, provider Azure Key Vault)** entra em
  `plataforma/operadores/eso`. Ele lê a credencial do próprio ESO de um Secret criado à mão uma vez
  (`oc create secret …`, documentado). O ESO é ligado em `plataforma/catalogo/values.yaml`.
- **O client secret da app do Entra ID** é gerado pelo Job e gravado no Key Vault como
  `entra-<cluster>`. Ele nunca é impresso.

### Key Vault da plataforma, tenant e identidade do ESO (decisões minhas, depois da revisão)

- **Key Vault da plataforma.** É um cofre **novo e separado** do Key Vault de KMS do raiz, para que
  as credenciais da frota não fiquem amarradas à chave de criptografia do etcd do hub.
  - Ele fica na subscription do hub, num RG próprio, em modo RBAC.
  - É criado por um script novo, `bootstrap/0-hub/scripts/keyvault-plataforma.sh`, no mesmo estilo
    do `quay-storage-azure.sh`. O script é idempotente, recebe nome, RG e região por parâmetro e
    atribui os papéis.
  - Esse script vira um passo da etapa 0 no `bootstrap/README.md`.
- **Só o mesmo tenant.** "Outras subscriptions" quer dizer subscriptions do **mesmo tenant** do hub.
  - O Job `prereqs` recusa um `sp-<apelido>` cujo `tenantId` seja diferente do tenant do Key Vault
    da plataforma.
  - O login dos clusters sempre usa esse mesmo tenant.
  - Multi-tenant fica fora do escopo.
- **Identidade do ESO.** É um service principal **próprio e só de leitura** (`Key Vault Secrets
  User` no cofre da plataforma), diferente dos `sp-<apelido>`.
  - O Secret manual do hub guarda só ele. Se vazar, dá leitura do cofre, não Owner da subscription.
  - O `ClusterSecretStore` `azure-kv-plataforma` tem `conditions` com `namespaceSelector` no label
    `hcp.gitops/cluster: "true"`, que o chart coloca no Namespace do cluster. Outros namespaces do hub
    não conseguem usá-lo.
- **Quem grava o `entra-<cluster>`.** O SP da subscription (`sp-<apelido>`), que precisa de `Key
  Vault Secrets Officer` no cofre da plataforma. Isso fica nos pré-requisitos do README do chart.
- **ClusterSet padrão.** O padrão é `non-pro`, que já tem binding e Placement
  (`03-cluster-set-bindings.yaml`, `04-placements-por-clusterset.yaml`).

### Sequência no hub (sync waves)

1. Namespace `<cluster>`, `ExternalSecret` da credencial, ConfigMap com o `aro-hcp.env` gerado e os
   scripts, ServiceAccount e Role. O Role pode criar só os Secrets do próprio namespace, onde ficam o
   `auto-import-secret` e o Secret temporário com o kubeconfig admin.
2. **Job `prereqs`:** `az login --service-principal`, depois `prereqs-azure.sh` (verificar,
   providers, rede, identidades, KMS, papéis).
3. **Job `cluster`:** `criar-cluster.sh cluster`.
4. **Job `nodepool`:** `criar-cluster.sh nodepool`.
5. **Job `entra-id`** (se `entraId.enabled`):
   1. cria ou reaproveita a app `aro-hcp-<cluster>` com as Redirect URIs (console e `oc`) e o
      service principal;
   2. gera o secret e o grava no Key Vault;
   3. roda `external-auth create`;
   4. com a credencial admin (`request-credential --admin`), cria o Secret do console em
      `openshift-config` e os `clusterrolebinding` dos admins.
6. **`ManagedCluster` + `KlusterletAddonConfig`**, e o **Job `importar`**, que pega a credencial
   admin e cria o `auto-import-secret` (`kubeconfig`, `autoImportRetry`) no namespace `<cluster>`.
   O ACM importa e apaga o `auto-import-secret` sozinho.

Cada Job é **idempotente**: se o recurso já existe, ele confere e segue em frente. Um resync roda
tudo de novo sem efeito colateral.

### Ajustes nos scripts que já existem

Hoje os scripts assumem um clone do repositório (`git rev-parse --show-toplevel`,
`SAIDA_DIR=devops/aro-hcp/.saida`) e um login interativo. Eles precisam funcionar nos dois lugares,
o notebook pelo link simbólico e o Job:

- o caminho do `.env` e o diretório de saída vêm de variáveis com padrão igual ao atual (`ARO_HCP_ENV`
  já existe);
- o `cd` para a raiz do repositório só acontece quando há repositório;
- o passo `acesso` (contexto `hub`) continua só para o uso manual. O Job usa o `importar.sh`.

O roteiro do `devops/aro-hcp/README.md` continua funcionando sem nenhuma mudança visível para quem o
segue.

### Raiz

`bootstrap/1-clusters/raiz/appset-aro-hcp.yaml` é um ApplicationSet com gerador git de arquivos em
`clusters-aro-hcp/*/values.yaml` e `targetRevision: devops`. Ele gera a Application
`aro-hcp-<cluster>`, com chart `charts/hcp/aro` e `valueFiles` apontando para o values do cluster.
É aplicado à mão, uma vez, e entra no `bootstrap/README.md` (etapa 1). Ele **não** fica em
`manifestos/`, porque a `main-bootstrap` aponta para a `main`.

## Fica para quem implementar

- Os nomes dos templates, como o chart passa os scripts (um ConfigMap ou vários) e a imagem dos Jobs.
  A imagem precisa de `az` ≥ 2.93, `jq` e `oc`/`kubectl`. Hoje o `nsg-rule` usa
  `mcr.microsoft.com/azure-cli`.
- Como os Jobs entram no ciclo do Argo CD: hooks de Sync com `BeforeHookCreation` ou recursos
  comuns com `Replace`. Desde que os passos sejam idempotentes e rodem em ordem.
- Como o `criar-cluster.sh` reencontra os IDs das identidades num Job novo, sem o `.saida` do Job
  anterior. Por exemplo, consultando o `az` de novo ou passando por um ConfigMap ou Secret.
- O texto do README do chart e o modelo comentado em `clusters-aro-hcp/`.
