# Laboratórios ARO HCP no fluxo do cluster raiz: plano de implementação

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Um laboratório ARO HCP novo precisa só de um `.env` e de quatro comandos locais
(`prereqs-azure.sh`, `criar-cluster.sh`, `criar-cluster.sh entra`, `criar-cluster.sh importar`).
O chart `charts/hcp/aro` e o ApplicationSet saem.

**Architecture:** Os scripts voltam a ser arquivos de verdade em `devops/aro-hcp/`; hoje são links
para o chart. Duas etapas novas em `criar-cluster.sh` chamam dois scripts ao lado dele:
`entra-id.sh` e `importar.sh`. Eles são adaptados dos scripts dos Jobs: rodam com o login `az` da
pessoa, não com um SP, e usam o contexto `oc` do hub, não o ServiceAccount de um pod. Os testes
(unittest + stubs bash `az`/`oc`) vão junto para `devops/aro-hcp/tests/`.

**Tech Stack:** bash, Azure CLI (`az aro hcp`, `az ad`, `az keyvault`), `oc`, `jq`, Python 3 unittest.

**Spec:** `docs/superpowers/specs/2026-12-17-laboratorios-aro-hcp-simples-design.md`

## Global Constraints

- Nenhum segredo no Git, em argv, em stdout/stderr ou em log. Isso vale para o client secret, o
  kubeconfig e o pull secret. Eles passam só por arquivos `umask 077` num `mktemp -d`, apagado por
  `trap ... EXIT`, ou por pipe.
- `oc apply` de qualquer Secret: `--server-side --force-conflicts`, com a saída descartada
  (`>/dev/null 2>&1`) e mensagem de erro genérica, porque o `oc` repete o corpo no erro.
- Todo `oc` para o cluster novo usa `--kubeconfig=<temporário> --context=<ctx>`. Todo `oc` para o
  hub usa `--context="$ACM_HUB_CONTEXT"` (padrão `hub`).
- Pull secret: `creds/pull-secret.txt`, na raiz do repositório (pasta já no `.gitignore`).
- Nome do app no Entra ID: `<CLUSTER_NAME>-auth`. Segredo no cofre da plataforma: `entra-<CLUSTER_NAME>`,
  com a tag `appId=<client id>`. External auth: `entra`. Secret do console: o nome lido de
  `authentication.config` (normalmente `entra-console-openshift-console`) em `openshift-config`.
- Rótulos fixos do `ManagedCluster`: `cluster.open-cluster-management.io/clusterset=$ACM_CLUSTERSET`
  (padrão `non-pro`), `cloud=Azure`, `vendor=OpenShift`,
  `apps.open-cluster-management.io/replicate-to-argocd=true`. Os extras vêm de `ACM_LABELS`
  (`chave=valor` separados por espaço, padrão `env=lab`).
- Variáveis novas no `.env` são **opcionais e têm padrão** (não `PLACEHOLDER`): o `aro-hcp.env` do
  hub, que já existe, continua válido sem mudança.
- `bash` sem `awk` não é mais exigência (não há imagem de Job), mas os scripts continuam `set -euo pipefail`.
- Testes: `python3 -W error -m unittest discover -s devops/aro-hcp/tests` verdes ao fim de cada task.
- Commits terminam com `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. Nada de push sem
  pedir ao usuário.

## Review Focus

1. **`.env` de laboratório com `HUB_CONTEXT=hub`.** A etapa `acesso` gravaria o kubeconfig do
   laboratório por cima do contexto `hub`. O esperado é que `importar` e `acesso` recusem quando
   `HUB_CONTEXT == ACM_HUB_CONTEXT` e o `CLUSTER_NAME` não for o do hub. O teste fica na Task 3.
2. **`creds/pull-secret.txt` ausente, vazio ou que não é JSON com `.auths`.** O esperado é que
   `importar` pare antes de qualquer chamada ao Azure ou ao hub, com o link de download. Teste na Task 3.
3. **Rerun depois de sucesso parcial**, como um app já existente ou um ManagedCluster já
   `Available`. O esperado é convergir sem duplicar o app e sem gerar outro secret. Testes nas Tasks 2 e 3.
4. **Modelo B (`ENTRA_CLIENT_ID` informado).** O esperado é não criar nem alterar o app, ler o
   secret do stdin sem eco e gravá-lo no cofre. Teste na Task 2.
5. **Contexto `hub` expirado.** O esperado é que `importar` pare com "renove: criar-cluster.sh
   acesso (com o .env do hub)" antes de tocar no cluster novo. Teste na Task 3.

---

### Task 1: Scripts e testes voltam para `devops/aro-hcp/`

**Files:**
- Move (substitui os links): `charts/hcp/aro/files/{prereqs-azure.sh,criar-cluster.sh,lib-az.sh}` → `devops/aro-hcp/`
- Move: `charts/hcp/aro/tests/stubs/{az,oc}` → `devops/aro-hcp/tests/stubs/`
- Move: `charts/hcp/aro/tests/test_scripts.py` → `devops/aro-hcp/tests/test_scripts.py`

**Interfaces:**
- Produces: `devops/aro-hcp/tests/test_scripts.py` exporta `ENV_BASE`, `SCRIPTS_DIR` (=
  `devops/aro-hcp`), `STUBS`, `escreve_env(caminho, valores)`. As Tasks 2 e 3 importam esses nomes.

- [ ] **Step 1:** `git rm` dos três links em `devops/aro-hcp/` e `git mv` dos três arquivos do chart
  para o lugar deles. `git mv` dos stubs e do `test_scripts.py`.
- [ ] **Step 2:** Em `test_scripts.py`: troque `FILES`/`CHART` por `SCRIPTS_DIR`; apague
  `test_symlinks_resolvem` e a classe `TestImagemDoJob` (a regra do `awk` era da imagem do Job);
  acrescente `test_scripts_sao_arquivos` (cada um de `SCRIPTS` é arquivo regular, não link, e
  passa em `bash -n`). Os testes `TestKeyManagementMode` ficam.
- [ ] **Step 3:** Nos scripts, ajuste só os comentários que citam o Job ou o chart, como "No Job (sem
  Git)" em `criar-cluster.sh` e o cabeçalho de `prereqs-azure.sh`. `ARO_HCP_LIB` continua com o
  mesmo padrão.
- [ ] **Step 4:** Rode `python3 -W error -m unittest discover -s devops/aro-hcp/tests`. O esperado é
  `OK`. Rode também `./devops/aro-hcp/criar-cluster.sh status`, com o `.env` do hub: deve mostrar o
  hub `Succeeded`.
- [ ] **Step 5:** Commit: `aro-hcp: scripts e testes voltam para devops/aro-hcp (sem links para o chart)`.

### Task 2: Etapa `entra` (`devops/aro-hcp/entra-id.sh`)

**Files:**
- Create: `devops/aro-hcp/entra-id.sh` (a partir de `charts/hcp/aro/files/entra-id.sh`)
- Create: `devops/aro-hcp/tests/test_entra_id.py` (a partir dos testes de script de `charts/hcp/aro/tests/test_entra_id.py`)
- Modify: `devops/aro-hcp/criar-cluster.sh` (etapa `entra`), `devops/aro-hcp/aro-hcp.env.example`, `devops/aro-hcp/tests/stubs/az`

**Interfaces:**
- Consumes: `ENV_BASE`, `SCRIPTS_DIR`, `STUBS`, `escreve_env` (Task 1).
- Produces: `entra-id.sh` lê só o `ARO_HCP_ENV` (padrão `devops/aro-hcp/aro-hcp.env`). Variáveis do `.env`:
  `PLATAFORMA_KEYVAULT` (obrigatória para esta etapa), `ENTRA_ADMINS` (padrão: o UPN de
  `az ad signed-in-user show --query userPrincipalName`), `ENTRA_CLIENT_ID` (vazio = modelo A),
  `ENTRA_SECRET_VALIDITY_YEARS` (1), `ENTRA_CALLBACK_PORT` (8000).

Diferenças em relação ao script do Job:
- sem `login-az.sh`: usa o login atual do `az`; o tenant (`TENANT_ID`) vem de `az account show --query tenantId`;
- `APP_NAME="${CLUSTER_NAME}-auth"`;
- **modelo B** (`ENTRA_CLIENT_ID` não vazio): pula `ad app list/create/update` e `credential reset`.
  Se o segredo do cofre não for daquele app (tag `appId`), lê o secret com `read -rs` do stdin (com
  aviso no stderr) e grava no cofre com a tag. Ele nunca é impresso;
- o kubeconfig temporário usa `mktemp -d` em `${TMPDIR:-/tmp}` (não existe mais `SEGREDOS_DIR`);
- `criar-cluster.sh entra` faz `exec bash "$(dirname "$ARO_HCP_LIB")/entra-id.sh"`, depois de
  conferir que o cluster está `Succeeded` (mesma mensagem do `acesso`). `entra` entra na lista de
  etapas válidas e no cabeçalho de ajuda, mas não em `tudo`.

- [ ] **Step 1: testes que falham.** Leve para `test_entra_id.py` os testes de script do arquivo
  antigo (`test_app_nova` até `test_porta_invalida_falha`, menos `test_tenant_diferente_recusado`,
  `test_job_*` e os de render). Ajuste o `_roda`: sem `AZURE_*`/`SEGREDOS_DIR`, e com
  `PLATAFORMA_KEYVAULT` e `ENTRA_ADMINS` no `.env`. Acrescente:
  - `test_nome_do_app` com `ad app create --display-name teste-auth` no log;
  - `test_admin_padrao_e_quem_esta_logado`, sem `ENTRA_ADMINS`: `clusterrolebinding ... --user=eu@example.com`.
    O stub `az ad signed-in-user show` responde `eu@example.com`;
  - `test_modelo_b_nao_mexe_no_app`, com `ENTRA_CLIENT_ID=cid-b`, o secret no stdin e
    `STUB_KV_SEGREDO=falta`: o log não tem `ad app create`, `ad app update` nem `credential reset`;
    tem `keyvault secret set ... --tags appId=cid-b`; o secret não aparece em stdout, stderr nem no log;
  - `test_modelo_b_segredo_ja_no_cofre_nao_pede_stdin`, com a tag `appId=cid-b`: roda com stdin vazio e termina 0;
  - `test_sem_keyvault_falha`, sem `PLATAFORMA_KEYVAULT`: retorno ≠ 0 com a mensagem citando a variável;
  - `test_criar_cluster_tem_etapa_entra`: `criar-cluster.sh entra --dry-run` aceita a etapa.
- [ ] **Step 2:** Rode `python3 -W error -m unittest devops/aro-hcp/tests/test_entra_id.py`. O esperado
  é FAIL, porque o script ainda não existe.
- [ ] **Step 3:** Escreva `entra-id.sh` com as diferenças acima. A etapa entra no `criar-cluster.sh`.
  No `aro-hcp.env.example`, os comentários e as variáveis opcionais da etapa ficam com os padrões
  já preenchidos: `PLATAFORMA_KEYVAULT=""`, `ENTRA_ADMINS=""`, `ENTRA_CLIENT_ID=""`.
- [ ] **Step 4:** Rode a suíte inteira. O esperado é `OK`.
- [ ] **Step 5:** Commit: `aro-hcp: etapa entra (app no Entra ID, external-auth, console) com o login do az`.

### Task 3: Etapa `importar` (`devops/aro-hcp/importar.sh`)

**Files:**
- Create: `devops/aro-hcp/importar.sh` (a partir de `charts/hcp/aro/files/importar.sh`, mais os templates `50-managedcluster.yaml` e `51-klusterletaddonconfig.yaml`)
- Create: `devops/aro-hcp/tests/test_importar.py`
- Modify: `devops/aro-hcp/criar-cluster.sh` (etapa `importar` e guarda do `acesso`), `devops/aro-hcp/aro-hcp.env.example`, `devops/aro-hcp/tests/stubs/oc`

**Interfaces:**
- Consumes: `ENV_BASE`, `SCRIPTS_DIR`, `STUBS`, `escreve_env` (Task 1).
- Produces: variáveis do `.env`: `ACM_HUB_CONTEXT` (`hub`), `ACM_CLUSTERSET` (`non-pro`),
  `ACM_LABELS` (`env=lab`), `PULL_SECRET_FILE` (`creds/pull-secret.txt`),
  `IMPORTAR_ESPERA_SEGUNDOS` (900).

Ordem do `importar.sh` (cada passo idempotente):
1. Valida `PULL_SECRET_FILE`: existe e `jq -e '.auths | length > 0'` funciona. Se não, para com
   "baixe em https://console.redhat.com/openshift/downloads e salve em creds/pull-secret.txt".
   Nenhuma chamada a `az` ou `oc` antes disso.
2. Guarda de contexto: se `HUB_CONTEXT == ACM_HUB_CONTEXT`, para com a explicação. No `.env` do
   laboratório, `HUB_CONTEXT` é o contexto do próprio laboratório.
3. `oc --context "$ACM_HUB_CONTEXT" whoami`. Se falhar, para com "renove o acesso ao hub:
   ARO_HCP_ENV=devops/aro-hcp/aro-hcp.env ./devops/aro-hcp/criar-cluster.sh acesso".
4. Se o `ManagedCluster` já está `Available=True`: "já importado" e sai 0.
5. Kubeconfig admin temporário do laboratório (`request-credential` para `mktemp -d`). Aplica
   `kube-system/additional-pull-secret` (`--type=kubernetes.io/dockerconfigjson`,
   `--from-file=.dockerconfigjson=$PULL_SECRET_FILE`), com server-side e saída descartada.
6. No hub: aplica o `ManagedCluster`, com os rótulos dos Global Constraints mais os de `ACM_LABELS`
   (os fixos vencem), e `hubAcceptsClient: true`. Espera o namespace `<cluster>` existir (até 120 s),
   aplica o `KlusterletAddonConfig` (os quatro addons `true`, como no template antigo) e depois o
   `auto-import-secret` (`kubeconfig` + `autoImportRetry=5`), como no script antigo.
7. Espera `ManagedClusterConditionAvailable=True` até `IMPORTAR_ESPERA_SEGUNDOS`, com intervalo de
   `IMPORTAR_ESPERA_INTERVALO` (15). Se o tempo acabar, para com a dica
   `oc -n open-cluster-management-agent get pods` no laboratório.

`criar-cluster.sh importar` faz `exec bash ".../importar.sh"`, depois de conferir que o cluster está
`Succeeded`. A etapa `acesso` ganha uma guarda parecida: **recusa quando `HUB_CONTEXT` é `hub` e
o `ARO_HCP_ENV` não é `devops/aro-hcp/aro-hcp.env`**, ou seja, um `.env` de laboratório tentando
gravar por cima do contexto do hub.

- [ ] **Step 1: testes que falham** em `test_importar.py` (stub `oc`: chamadas ao hub com `--context=hub`
  e sem `--kubeconfig`; aceita `whoami`, `get managedcluster`, `get ns`, `apply`, `create secret`):
  - `test_importa`, com o pull secret falso `{"auths":{"x":{"auth":"UFVMTA=="}}}`: log em ordem:
    `request-credential`, `create secret generic additional-pull-secret -n kube-system` no
    kubeconfig temporário, `apply` do ManagedCluster, `KlusterletAddonConfig` e `auto-import-secret`
    no hub. O conteúdo do pull secret e o `KUBECONFIG-FALSO` não aparecem em stdout, stderr nem no
    log. O diretório temporário fica vazio no fim;
  - `test_rotulos`, com `ACM_LABELS="env=dev cloud=GCP"`: o YAML aplicado tem `env: dev` e `cloud: Azure`;
  - `test_ja_importado`, com `STUB_OC_MC_AVAILABLE=1`: sai 0 e sem `request-credential`;
  - `test_sem_pull_secret` / `test_pull_secret_invalido`: retorno ≠ 0, a mensagem cita
    console.redhat.com e não há nenhuma linha `az` nem `oc` no log;
  - `test_contexto_do_hub_no_env_do_laboratorio`, com `HUB_CONTEXT=hub` e `ACM_HUB_CONTEXT=hub`: falha antes de qualquer `az`;
  - `test_hub_expirado`, com `STUB_OC_WHOAMI_FALHA=1`: falha com "renove", sem `request-credential`;
  - `test_espera_estoura`, com `IMPORTAR_ESPERA_SEGUNDOS=1`, `IMPORTAR_ESPERA_INTERVALO=0` e nunca Available: retorno ≠ 0;
  - `test_apply_falha_nao_vaza`, com `STUB_OC_APPLY_FALHA=1`: nem o pull secret nem o kubeconfig aparecem na saída;
  - `test_acesso_recusa_contexto_hub_em_env_de_laboratorio`: `criar-cluster.sh acesso`, com
    `ARO_HCP_ENV=<tmp>/aro-hcp.env.lab` e `HUB_CONTEXT=hub`, falha sem chamar `request-credential`.
- [ ] **Step 2:** Rode `python3 -W error -m unittest devops/aro-hcp/tests/test_importar.py`. O esperado
  é FAIL, porque o script ainda não existe.
- [ ] **Step 3:** Escreva `importar.sh` e a etapa, e atualize o stub `oc`. No `aro-hcp.env.example`,
  ficam as variáveis opcionais com padrão e o comentário "laboratório: HUB_CONTEXT = nome do laboratório".
- [ ] **Step 4:** Rode a suíte inteira. O esperado é `OK`.
- [ ] **Step 5:** Commit: `aro-hcp: etapa importar (pull secret de creds/, ManagedCluster, auto-import)`.

### Task 4: Retirar o chart e atualizar a documentação

**Files:**
- Delete: `charts/hcp/aro/` inteiro, `clusters-aro-hcp/`, `bootstrap/1-clusters/raiz/appset-aro-hcp.yaml`
- Modify: `devops/aro-hcp/README.md`, `bootstrap/README.md`, `plataforma/README.md`, `bootstrap/0-hub/scripts/keyvault-plataforma.sh` (só comentários e mensagens), `plataforma/operadores/eso/values.yaml` e `templates/20-clustersecretstore-azure-kv.yaml` (só comentários), `.gitignore` (conferir)
- Modify: `docs/superpowers/specs/2026-12-16-chart-hcp-aro-design.md` (primeira linha: "Substituído por `2026-12-17-laboratorios-aro-hcp-simples-design.md`")

- [ ] **Step 1:** `git rm -r` dos três caminhos.
- [ ] **Step 2:** `devops/aro-hcp/README.md`:
  - troque o bloco "Os scripts moram no chart" (linhas 22-25) por uma linha que aponta para o novo capítulo;
  - crie o capítulo **"10. Laboratórios (outros clusters)"**, com o fluxo da spec: `creds/pull-secret.txt`,
    `cp` do `.env` para `aro-hcp.env.<nome>` (com `HUB_CONTEXT=<nome>`), `export ARO_HCP_ENV`, os
    quatro comandos, o modelo B (`ENTRA_CLIENT_ID` + secret no stdin) e como remover um laboratório
    (`az group delete` do RG, `oc delete managedcluster <nome>` no hub, `az ad app delete`,
    `az keyvault secret delete -n entra-<nome>`);
  - no capítulo 9 (referência dos scripts), acrescente `entra` e `importar`.
- [ ] **Step 3:** Nos outros arquivos: troque as referências a `charts/hcp/aro`, a `sp-<apelido>` e
  ao `appset-aro-hcp.yaml` pelo capítulo 10, ou apague-as. Em `keyvault-plataforma.sh` e nos
  comentários do ESO, o cofre passa a guardar `entra-<cluster>` (gravado pela etapa `entra`), e não
  mais `sp-<apelido>`. O selector `hcp.gitops/cluster` do ClusterSecretStore fica, só com o
  comentário atualizado.
- [ ] **Step 4:** `grep -rn "hcp/aro\|clusters-aro-hcp\|appset-aro-hcp\|sp-<apelido>\|sp-principal" --exclude-dir=.git . | grep -v '^./docs/superpowers/'`
  deve sair vazio. A suíte deve dar `OK`.
- [ ] **Step 5:** Commit: `aro-hcp: remove o chart hcp/aro e o ApplicationSet; README com o capítulo de laboratórios`.

### Task 5: Limpeza no hub (ação no ambiente: pedir OK ao usuário antes)

Não muda arquivos. Toca no hub e no Key Vault, então **para e pede confirmação** antes de cada item.

- [ ] **Step 1:** Confira que o namespace `dev-aro-hcp`, o `ManagedCluster` e o
  `KlusterletAddonConfig` têm `argocd.argoproj.io/sync-options: Prune=false,Delete=false`. Com essas
  anotações, apagar a Application leva só os Jobs, o ConfigMap, o ExternalSecret/`azure-sp` e o RBAC.
- [ ] **Step 2 (com OK):** `oc --context hub -n openshift-gitops delete applicationset aro-hcp-clusters`.
  Depois espere a Application `aro-hcp-dev-aro-hcp` sumir.
- [ ] **Step 3:** O `ManagedCluster dev-aro-hcp` precisa seguir `Available=True`, com
  `version.openshift.io=4.22.25`. O namespace `dev-aro-hcp` continua.
- [ ] **Step 4 (com OK):** `az keyvault secret delete --vault-name kv-plataforma-gh6q4 -n sp-principal`
  (fica em soft-delete). O SP `api://openenv-mb89k` não é apagado.
- [ ] **Step 5 (com OK):** push da branch `devops`.
