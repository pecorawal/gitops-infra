> **Substituído** por `docs/superpowers/specs/2026-12-17-laboratorios-aro-hcp-simples-design.md` (o chart `charts/hcp/aro` foi removido).

# Plano de implementação do chart `charts/hcp/aro`

> **Para agentes:** sub-skill obrigatória: use superpowers:subagent-driven-development ou
> superpowers:executing-plans para executar este plano tarefa a tarefa. Os passos usam checkbox
> (`- [ ]`).

**Objetivo:** criar um cluster ARO HCP a partir de um `clusters-aro-hcp/<nome>/values.yaml`,
executado por Jobs no hub, com login do Entra ID por cluster e import automático no ACM do
cluster-raiz.

**Arquitetura:**
- Um chart Helm gera, por sync wave:
  1. o namespace;
  2. o `ExternalSecret` da credencial;
  3. um ConfigMap com o `aro-hcp.env` gerado e os scripts;
  4. três Jobs: `criar`, `entra-id` e `importar`;
  5. o `ManagedCluster` e o `KlusterletAddonConfig`.
- Os scripts do raiz passam a morar no chart e continuam usáveis no notebook por links simbólicos.
- Os segredos vêm do Key Vault da plataforma pelo ESO.

**Ferramentas:** Helm 3, Argo CD (ApplicationSet), ACM (ManagedCluster, auto-import), External
Secrets Operator (provider Azure Key Vault), Bash, `az` ≥ 2.93, `jq`, `oc`. Os testes usam
`python3 -m unittest` com PyYAML, `helm template` e stubs de `az`/`oc` no `PATH`.

**Spec:** `docs/superpowers/specs/2026-12-16-chart-hcp-aro-design.md`

## Restrições globais

- Branch `devops`. Nada de push sem pedido do usuário.
- Nenhum segredo no Git, em ConfigMap, em `values.yaml` ou em stdout/stderr dos Jobs. Isso vale
  para o client secret do SP, o client secret da app e o kubeconfig.
- KMS é sempre obrigatório: `aroHcp.kms.enabled: false` faz o render falhar.
- O render falha quando sobra `<MAIUSCULAS>` ou `PLACEHOLDER` no values, ou quando falta
  `clusterName` ou `azure.credentials`.
- Os segredos no Key Vault da plataforma são:
  - `sp-<apelido>`: JSON com `tenantId`, `subscriptionId`, `clientId`, `clientSecret`;
  - `entra-<cluster>`: o client secret da app.
- `ClusterSecretStore`: `azure-kv-plataforma`, com `conditions[].namespaceSelector` em
  `hcp.gitops/cluster: "true"`.
- App do Entra ID: `aro-hcp-<cluster>`. O `external-auth` se chama `entra`.
- ClusterSet padrão: `non-pro`. As labels e os addons têm os padrões de
  `clusters/azr-main-dev-01/values.yaml`, incluindo
  `apps.open-cluster-management.io/replicate-to-argocd: "true"`.
- Credencial de outro tenant é recusada antes de qualquer criação.
- O ApplicationSet usa `targetRevision: devops` e fica em `bootstrap/1-clusters/raiz/`, não em
  `manifestos/`.
- O roteiro manual de `devops/aro-hcp/README.md` continua funcionando como hoje, com os mesmos
  comandos `./devops/aro-hcp/*.sh`.
- Comando de teste da suíte: `python3 -m unittest discover -s charts/hcp/aro/tests -v`.

## Foco da revisão

1. **Segredo vazando no log.**
   - Situação: `az login -p`, `az ad app credential reset` ou `request-credential` imprimindo o
     valor.
   - Esperado: o stdout e o stderr de cada script não contêm o segredo de teste.
   - Testes: T4.1, T5.1 e T6.1 fazem esse assert com o segredo do stub.
2. **Resync recriando cluster ou app.**
   - Situação: um segundo sync, com o cluster ou a app já existindo.
   - Esperado: nenhuma criação nova.
   - Testes: T5.2 (a app já existe e não há segundo `ad app create`) e T6.2 (o `ManagedCluster` já
     está `Available` e o import é pulado).
3. **Job rodando fora de um clone do Git.**
   - Situação: o `git rev-parse` falha dentro do pod.
   - Esperado: os scripts seguem com os caminhos vindos das variáveis.
   - Teste: T1.2.
4. **O modelo `clusters-aro-hcp/modelo/` virando cluster real.**
   - Esperado: o ApplicationSet o exclui.
   - Teste: T7.1.
5. **Outro namespace do hub lendo o cofre.**
   - Esperado: o `ClusterSecretStore` só atende o label do chart.
   - Teste: T3.2.

---

### Task 1: scripts no chart, portáveis entre o notebook e o Job

**Arquivos:**
- Mover (`git mv`): `devops/aro-hcp/{lib-az,prereqs-azure,criar-cluster}.sh` para
  `charts/hcp/aro/files/`.
- Criar os links simbólicos `devops/aro-hcp/<script>.sh -> ../../charts/hcp/aro/files/<script>.sh`.
- Alterar os três scripts.
- Teste: `charts/hcp/aro/tests/test_scripts.py`, com `charts/hcp/aro/tests/stubs/az` (bash que
  registra os argumentos em `$STUB_LOG` e responde conforme `$STUB_*`).

**Interfaces:**
- Produz as variáveis de ambiente que os scripts aceitam, todas com padrão igual ao de hoje:
  - `ARO_HCP_ENV` (já existe);
  - `ARO_HCP_SAIDA_DIR` (padrão `devops/aro-hcp/.saida`);
  - `ARO_HCP_LIB` (padrão: o `lib-az.sh` ao lado do script, resolvido pelo `BASH_SOURCE`).
- Regra: o script só faz `cd "$(git rev-parse --show-toplevel)"` quando o comando dá certo.

- [ ] **T1.1** Escrever `test_symlinks_resolvem`: para cada script, `os.path.realpath` aponta para
  `charts/hcp/aro/files/` e `bash -n` dá exit 0. Rodar e ver falhar, porque os arquivos ainda não
  foram movidos.
- [ ] **T1.2** Escrever `test_fora_do_git_le_env_por_variavel`. O teste copia `files/` para um
  diretório temporário fora do Git e roda `criar-cluster.sh status` com:
  - `ARO_HCP_ENV` apontando para um env completo;
  - `ARO_HCP_SAIDA_DIR` num diretório temporário;
  - o stub `az` com versão `2.93.0` e `account show` falhando.

  Asserts: o exit é diferente de 0 e o stderr contém `sem login no Azure`. Ou seja, o script passou
  do env e do lib e só parou no login.

  Escrever também `test_placeholder_recusado`, com um env contendo `LOCATION="PLACEHOLDER"`: o
  stderr contém `ainda tem PLACEHOLDER em: LOCATION`. Rodar os dois e ver falhar.
- [ ] **T1.3** Fazer o `git mv`, criar os links simbólicos e implementar as variáveis e o `cd`
  condicional nos três scripts. Trocar os `source devops/aro-hcp/lib-az.sh` por `source "$ARO_HCP_LIB"`.
- [ ] **T1.4** Rodar a suíte. Resultado esperado: os 3 testes passam.
  Rodar também `./devops/aro-hcp/criar-cluster.sh status --dry-run` a partir da raiz do repositório,
  com o `aro-hcp.env` local: ele se comporta como antes, sem erro de caminho.
- [ ] **T1.5** Commit: `aro-hcp: scripts movidos para charts/hcp/aro/files (links em devops/aro-hcp)`.

### Task 2: esqueleto do chart, `values.yaml`, validação e `aro-hcp.env` gerado

**Arquivos:**
- Criar `charts/hcp/aro/{Chart.yaml,values.yaml}`, `templates/_validate.tpl`,
  `templates/00-namespace.yaml`, `templates/10-configmap.yaml` e `files/aro-hcp.env.tpl`.
- Teste: `charts/hcp/aro/tests/test_render.py` e a fixture `tests/fixtures/valido.yaml`.

**Interfaces:**
- Produz:
  - o helper `render(values_file, *sets) -> list[dict]` em `tests/helpers.py`, que roda
    `helm template t charts/hcp/aro -f …` e faz o parse;
  - o helper `render_falha(values_file, *sets) -> str`, que devolve o stderr e exige exit diferente
    de 0.
- Produz a estrutura do values: `clusterName`, `environment`, `azure.{credentials,keyVaultStore}`,
  `aroHcp.{location,resourceGroup,vnet{name,cidr},subnets{workers{name,cidr},integration{name,cidr}},nsg,kms{enabled,keyVaultName,keyName},version,channelGroup,nodePool{name,version,vmSize,replicas}}`,
  `entraId.{enabled,admins,secretValidity,callbackPort}`, `acm.{clusterSet,labels,addons}` e
  `job.{image,imageTag,cliImage,timeoutSeconds}`.
- Os nomes vazios são derivados: `rg-<cluster>`, `vnet-<cluster>`, `nsg-<cluster>` e
  `kv-<cluster>`. Os padrões de subnets e CIDRs são os do `aro-hcp.env.example`.
- O namespace é `<clusterName>`, com o label `hcp.gitops/cluster: "true"`.
- O ConfigMap se chama `aro-hcp-<cluster>`, com a chave `aro-hcp.env` e uma chave por arquivo `.sh`
  de `files/`.

- [ ] **T2.1** Escrever os testes:
  - `test_env_gerado`: a chave `aro-hcp.env` tem `CLUSTER_NAME="<valor da fixture>"`,
    `KMS_ENABLED="true"`, `AZ_AUTO_UPDATE="false"` e todas as variáveis de
    `devops/aro-hcp/aro-hcp.env.example`, comparando o conjunto de nomes. Não pode haver nenhum
    `PLACEHOLDER`.
  - `test_nomes_derivados`: com `resourceGroup` vazio, sai `CUSTOMER_RG_NAME="rg-<cluster>"`.
  - `test_falha_placeholder`: `--set aroHcp.location=<AZURE_REGION>` falha, e o stderr cita o
    campo.
  - `test_falha_kms_desligado`: `--set aroHcp.kms.enabled=false` falha.
  - `test_falha_sem_credentials`: `--set azure.credentials=` falha.
  - `test_namespace_label`: o Namespace tem `hcp.gitops/cluster: "true"`.

  Rodar e ver falhar.
- [ ] **T2.2** Implementar o `Chart.yaml`, o `values.yaml` comentado, o `_validate.tpl`, o
  namespace, o ConfigMap e o `aro-hcp.env.tpl`.
- [ ] **T2.3** Rodar a suíte. Resultado esperado: tudo verde.
- [ ] **T2.4** Commit: `hcp/aro: chart com values, validação e aro-hcp.env gerado`.

### Task 3: credenciais (Key Vault da plataforma, ClusterSecretStore e ExternalSecret)

**Arquivos:**
- Criar `bootstrap/0-hub/scripts/keyvault-plataforma.sh`.
- Criar `plataforma/operadores/eso/templates/20-clustersecretstore-azure-kv.yaml` e alterar
  `plataforma/operadores/eso/values.yaml`.
- Alterar `plataforma/catalogo/values.yaml`, ligando o `eso`.
- Criar `charts/hcp/aro/templates/05-externalsecret.yaml`.
- Testes: `charts/hcp/aro/tests/test_credenciais.py`.

**Interfaces:**
- Consome a Task 2 (o helper `render` e o namespace).
- Produz o Secret `azure-sp` no namespace do cluster, com as chaves `AZURE_TENANT_ID`,
  `AZURE_SUBSCRIPTION_ID`, `AZURE_CLIENT_ID` e `AZURE_CLIENT_SECRET`. Elas vêm de `sp-<apelido>`
  pelos campos `tenantId`, `subscriptionId`, `clientId` e `clientSecret`.
- Produz, no values do ESO, o bloco
  `clusterSecretStore.azureKv.{enabled,vaultUrl,tenantId,authSecretRef{namespace,name}}`.
  `enabled` tem padrão `false` e `vaultUrl` é `<KEYVAULT_URL>` até ser preenchido.
- O script `keyvault-plataforma.sh` recebe `-n <cofre> -g <rg> -l <região> --eso-sp <appId>
  --sp <appId>...`. Ele cria ou reaproveita o RG e o cofre em modo RBAC e atribui:
  - `Key Vault Secrets User` ao SP do ESO;
  - `Key Vault Secrets Officer` a cada `--sp`.

  Ele aceita `--dry-run`, e o cabeçalho de uso fica no estilo do `quay-storage-azure.sh`.

- [ ] **T3.1** Escrever `test_externalsecret`. Na fixture, o `ExternalSecret` aponta para o
  `ClusterSecretStore` `azure-kv-plataforma`, tem `remoteRef.key: sp-<apelido>` e as quatro
  propriedades acima, e o target é `azure-sp`.
- [ ] **T3.2** Escrever `test_clustersecretstore_restrito`. O `helm template` de
  `plataforma/operadores/eso`, com `clusterSecretStore.azureKv.enabled=true` e um `vaultUrl`, gera
  `conditions[0].namespaceSelector.matchLabels == {"hcp.gitops/cluster": "true"}`. Com o padrão, o
  objeto não é gerado.
- [ ] **T3.3** Escrever `test_keyvault_script_dry_run`. Com o stub `az` e `--dry-run`, o log do
  stub não tem nenhum `create` nem `role assignment create`, e a saída mostra as duas atribuições
  planejadas. Também verificar `bash -n`.
- [ ] **T3.4** Rodar os três testes e ver falhar. Depois implementar.
- [ ] **T3.5** Rodar a suíte inteira e ver tudo verde. Conferir também que
  `helm template plataforma-raiz plataforma/catalogo` gera a Application `hub-eso`.
- [ ] **T3.6** Commit: `hcp/aro: credenciais pelo Key Vault da plataforma (ESO)`.

### Task 4: Job `criar` (pré-requisitos, cluster e node pool)

**Arquivos:**
- Criar `charts/hcp/aro/files/job-criar.sh`, `templates/20-rbac.yaml` (ServiceAccount, Role e
  RoleBinding no namespace do cluster) e `templates/30-job-criar.yaml`.
- Teste: `charts/hcp/aro/tests/test_job_criar.py`.

**Interfaces:**
- Consome o Secret `azure-sp` (Task 3) e o ConfigMap `aro-hcp-<cluster>` (Task 2).
- Produz `job-criar.sh`, que roda nesta ordem:
  1. `az login --service-principal` com as variáveis de ambiente, saída em `-o none`;
  2. `az account set`;
  3. checagem de tenant: o `AZURE_TENANT_ID` precisa ser igual ao `PLATAFORMA_TENANT_ID`, uma
     variável vinda do values `azure.platformTenantId`. Se forem diferentes, sai com exit 2 e a
     mensagem `credencial de outro tenant`;
  4. `prereqs-azure.sh` (etapas padrão);
  5. `criar-cluster.sh cluster nodepool`.
- O `ARO_HCP_SAIDA_DIR` fica num `emptyDir`, e o pod roda as três etapas.
- O Job `aro-hcp-<cluster>-criar` tem:
  - `argocd.argoproj.io/sync-wave: "10"` e `argocd.argoproj.io/sync-options: Replace=true`;
  - `backoffLimit: 1`, `activeDeadlineSeconds: job.timeoutSeconds` (padrão 7200) e nenhum
    `ttlSecondsAfterFinished`;
  - `HOME=/tmp/az` e `AZURE_CONFIG_DIR=/tmp/az/.azure` num `emptyDir`.

- [ ] **T4.1** Escrever `test_tenant_diferente_recusado`. Com o stub `az` e
  `AZURE_TENANT_ID=t-outro` diferente de `PLATAFORMA_TENANT_ID=t-hub`, o exit é 2, o stderr contém
  `credencial de outro tenant` e o log do stub não tem nenhum `aro hcp` nem `group create`.

  Escrever também `test_segredo_nao_aparece`, com `AZURE_CLIENT_SECRET=s3gr3d0-teste` e o stub
  `az` ecoando os argumentos em `STUB_LOG`: a string não aparece no stdout nem no stderr do
  script.
- [ ] **T4.2** Escrever `test_job_render`:
  - o Job tem a wave `"10"` e `Replace=true`;
  - o `envFrom` aponta para o Secret `azure-sp`;
  - o `aro-hcp.env` vem montado do ConfigMap;
  - nenhuma variável `env[].value` contém `clientSecret` ou `AZURE_CLIENT_SECRET=`.
- [ ] **T4.3** Rodar e ver falhar. Depois implementar `job-criar.sh`, o RBAC e o Job.
  O Role permite `get`, `create`, `update` e `delete` em Secrets só do namespace do cluster, e
  `get` em `managedclusters` (cluster-scoped, por ClusterRole com `resourceNames: [<cluster>]`).
  Os Jobs usam a imagem `job.image:job.imageTag` (padrão `mcr.microsoft.com/azure-cli:latest`)
  e um initContainer `job.cliImage` (padrão `registry.redhat.io/openshift4/ose-cli:latest`), que
  copia o `oc` para um `emptyDir` montado no `PATH` do container principal.
- [ ] **T4.4** Rodar a suíte inteira. Resultado esperado: verde.
- [ ] **T4.5** Commit: `hcp/aro: Job criar (pré-requisitos, cluster e node pool)`.

### Task 5: Job `entra-id`

**Arquivos:**
- Criar `charts/hcp/aro/files/entra-id.sh` e `templates/40-job-entra-id.yaml`.
- Teste: `charts/hcp/aro/tests/test_entra_id.py`, com o stub `tests/stubs/oc` além do `az`.

**Interfaces:**
- Consome o mesmo Secret, o ConfigMap e a ServiceAccount das Tasks 3 e 4. Recebe pelo ambiente:
  - `ENTRA_ADMINS` (UPNs separados por espaço);
  - `ENTRA_SECRET_VALIDITY_YEARS`;
  - `ENTRA_CALLBACK_PORT`;
  - `PLATAFORMA_KEYVAULT` (nome do cofre, vindo do values `azure.platformKeyVault`).
- Produz `entra-id.sh`, que roda nesta ordem:
  1. login, como na Task 4;
  2. lê `CONSOLE_URL` e `API_URL` do `az aro hcp cluster show`;
  3. cria ou reaproveita a app `aro-hcp-<cluster>` (`az ad app list --display-name`), com:
     - as Redirect URIs do console (`<CONSOLE_URL>/auth/callback`) e do `oc`
       (`http://localhost:<porta>`);
     - o service principal;
  4. só se `entra-<cluster>` não existir no cofre: `az ad app credential reset` e
     `az keyvault secret set`, com o valor passado por arquivo temporário (`--file`) e nunca
     ecoado;
  5. `external-auth create`, só se `external-auth show -n entra` falhar, com os mesmos parâmetros
     do 6.3 do README;
  6. `request-credential --admin --file <tmp>`. Com `KUBECONFIG=<tmp>`:
     - cria o Secret do console em `openshift-config`, com o nome lido de `authentication.config`
       (6.4 do README) e o valor lido do cofre;
     - cria um `clusterrolebinding aro-admin-<n>` para cada admin;
  7. apaga o kubeconfig temporário.
- O Job é `aro-hcp-<cluster>-entra-id`, com wave `"20"`. Ele só é gerado com `entraId.enabled`.

- [ ] **T5.1** Escrever `test_app_nova`. O stub responde que a app e o segredo não existem e que o
  `external-auth` não existe. Asserts:
  - o log tem exatamente um `ad app create`, um `keyvault secret set --vault-name <cofre> --name
    entra-<cluster>` e um `external-auth create`;
  - o `oc` recebe `create secret generic <nome-lido> -n openshift-config`;
  - o segredo do stub (`app-s3gr3d0`) não aparece no stdout nem no stderr.
- [ ] **T5.2** Escrever `test_app_existente_idempotente`. O stub responde que a app, o segredo e o
  `external-auth` existem. O log não tem `ad app create`, `credential reset`, `secret set` nem
  `external-auth create`, e o exit é 0.
- [ ] **T5.3** Escrever `test_job_entra_desligado`: com `entraId.enabled=false`, o Job não é
  gerado.
- [ ] **T5.4** Rodar e ver falhar. Depois implementar.
- [ ] **T5.5** Rodar a suíte. Resultado esperado: verde.
- [ ] **T5.6** Commit: `hcp/aro: Job entra-id (app por cluster, external-auth, console e RBAC)`.

### Task 6: import no ACM

**Arquivos:**
- Criar `charts/hcp/aro/files/importar.sh`, `templates/50-managedcluster.yaml`,
  `templates/51-klusterletaddonconfig.yaml` e `templates/60-job-importar.yaml`.
- Teste: `charts/hcp/aro/tests/test_importar.py`.

**Interfaces:**
- Consome o login da Task 4 e a ServiceAccount e o Role da Task 4.
- Produz `importar.sh`, que roda nesta ordem:
  1. se `oc get managedcluster <cluster>` tiver a condition `ManagedClusterConditionAvailable=True`,
     imprime `já importado` e sai com exit 0;
  2. senão, login, `request-credential --admin --file <tmp>` e `oc create secret generic
     auto-import-secret -n <cluster> --from-file=kubeconfig=<tmp>
     --from-literal=autoImportRetry=5`, com `--dry-run=client -o yaml | oc apply -f -`;
  3. apaga o arquivo temporário.
- O `ManagedCluster` `<cluster>` tem wave `"25"`:
  - labels: as de `acm.labels`, mais
    `cluster.open-cluster-management.io/clusterset: <acm.clusterSet | default "non-pro">`, mais
    `cloud: Azure` e `env: <environment>`;
  - `spec.hubAcceptsClient: true`.
- O `KlusterletAddonConfig` tem os addons de `acm.addons` e wave `"25"`.
- O Job `aro-hcp-<cluster>-importar` tem wave `"30"`.

- [ ] **T6.1** Escrever `test_importa`:
  - o `oc get managedcluster` do stub responde sem `Available`;
  - o log do `oc` tem `create secret generic auto-import-secret -n <cluster>` com
    `--from-file=kubeconfig=`;
  - o conteúdo do kubeconfig do stub (`KUBECONFIG-FALSO`) não aparece no stdout nem no stderr;
  - o arquivo temporário não existe ao final.
- [ ] **T6.2** Escrever `test_ja_importado`: o stub responde `Available=True`, o script não chama
  `az` e o stdout contém `já importado`.
- [ ] **T6.3** Escrever `test_managedcluster_render`:
  - com o padrão, o clusterset é `non-pro`;
  - com `acm.clusterSet=pro`, é `pro`;
  - `replicate-to-argocd` é `"true"`;
  - os addons batem com o values;
  - as waves são 25 e 30.
- [ ] **T6.4** Rodar e ver falhar. Depois implementar.
- [ ] **T6.5** Rodar a suíte. Resultado esperado: verde.
- [ ] **T6.6** Commit: `hcp/aro: ManagedCluster, KlusterletAddonConfig e Job importar`.

### Task 7: ApplicationSet, modelo e documentação

**Arquivos:**
- Criar `bootstrap/1-clusters/raiz/appset-aro-hcp.yaml`, `clusters-aro-hcp/modelo/values.yaml` e
  `charts/hcp/aro/README.md`.
- Alterar `bootstrap/README.md` (a etapa 0 ganha o `keyvault-plataforma.sh` e o Secret do ESO, a
  etapa 1 ganha o appset), `devops/aro-hcp/README.md` (nota: os scripts são links para o chart) e
  `plataforma/README.md` (o ESO passa a vir ligado, com o `ClusterSecretStore`).
- Teste: `charts/hcp/aro/tests/test_appset.py`.

**Interfaces:**
- Consome o chart inteiro.
- O ApplicationSet `aro-hcp-clusters` tem:
  - gerador git de `files`: `clusters-aro-hcp/*/values.yaml`, com `exclude` em
    `clusters-aro-hcp/modelo/values.yaml`;
  - `targetRevision: devops`;
  - template `aro-hcp-{{path.basename}}`, `source.path: charts/hcp/aro`,
    `helm.valueFiles: ["../../../{{path}}/values.yaml"]` (a mesma convenção `../../` dos charts
    atuais, ajustada para a profundidade `charts/hcp/aro`);
  - `syncPolicy.automated` **sem `prune`**. Assim, apagar o diretório não apaga o `ManagedCluster`
    nem os Jobs: a destruição é manual, como está fora do escopo.

- [ ] **T7.1** Escrever os testes:
  - `test_appset`: o YAML faz parse; o gerador tem o `exclude` do modelo; o `targetRevision` é
    `devops`; não há `prune: true`; o `valueFiles`, resolvido a partir de `charts/hcp/aro`, aponta
    para `clusters-aro-hcp/<x>/values.yaml`.
  - `test_modelo_renderiza`: `helm template` com `clusters-aro-hcp/modelo/values.yaml` **falha**
    com a mensagem de placeholder, porque o modelo tem `<MAIUSCULAS>`.

  Rodar e ver falhar.
- [ ] **T7.2** Implementar o appset, o modelo comentado (no estilo de `clusters/azr-main-dev-01`)
  e o README do chart. O README precisa ter:
  - pré-requisitos do tenant e da subscription: os papéis do capítulo 1, `Application.ReadWrite.All`
    com consentimento de admin, `Key Vault Secrets Officer`, o SP do ESO com `Secrets User` e o
    formato JSON de `sp-<apelido>`;
  - o passo a passo para criar um cluster;
  - como acompanhar: `oc logs job/aro-hcp-<c>-criar -n <c>`;
  - o aviso das políticas de frota (`policy-acs-cobertura`, `policy-compliance-pci`);
  - a remoção manual: `az aro hcp cluster delete`, `az group delete`, `az ad app delete`, apagar
    `entra-<c>` no cofre, `oc delete managedcluster` e apagar o diretório.
- [ ] **T7.3** Rodar a suíte inteira e a checagem de links relativos dos `.md` alterados, com o
  mesmo comando da reorganização do bootstrap. Resultado esperado: tudo verde e nenhum link
  quebrado.
- [ ] **T7.4** Commit: `hcp/aro: ApplicationSet, modelo de cluster e documentação`.
