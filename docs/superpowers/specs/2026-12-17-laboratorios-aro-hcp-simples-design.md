# Laboratórios ARO HCP: o fluxo do cluster raiz para todo cluster novo

## Por quê

O chart `charts/hcp/aro` cria clusters com Jobs no hub, ESO, Key Vault e a credencial de um SP.
Na primeira tentativa (`dev-aro-hcp`), três correções nos Jobs não bastaram. Ainda faltaram o pull
secret e o login, e o cluster ficou incompleto. O cluster raiz, feito com os scripts, funcionou na
primeira vez.

Objetivo: **um cenário novo de laboratório é um arquivo `.env` e quatro comandos.** Os passos que
dependem do cliente, como o app no Entra ID, continuam existindo, mas cada um vira um único comando.

## Fluxo de um cluster novo

Pré-requisito único, para todos os laboratórios: o pull secret da Red Hat em `creds/pull-secret.txt`
(ver [Pull secret](#pull-secret-da-red-hat-credspull-secrettxt)).

```text
1. cp devops/aro-hcp/aro-hcp.env.example devops/aro-hcp/aro-hcp.env.<nome>   # preencher (fora do Git)
2. export ARO_HCP_ENV=devops/aro-hcp/aro-hcp.env.<nome>
3. ./devops/aro-hcp/prereqs-azure.sh                  # rede, identidades, Key Vault do etcd
4. ./devops/aro-hcp/criar-cluster.sh                  # cluster + node pool (igual ao hub)
5. ./devops/aro-hcp/criar-cluster.sh entra            # NOVO: app no Entra ID + external-auth
6. ./devops/aro-hcp/criar-cluster.sh importar         # NOVO: importa no ACM do hub
```

Os scripts já aceitam `ARO_HCP_ENV`, e o `.gitignore` já ignora `aro-hcp.env.*`. Cada laboratório
tem o próprio arquivo, sem mudança nenhuma nisso.

### Etapa `entra` (nova)

São os comandos do capítulo 6 (modelo A) do README do `aro-hcp`. Eles já funcionaram no hub e no
`dev-aro-hcp`:

- `az ad app create` com o nome `<cluster>-auth` e as redirect URIs do console e de `localhost:8000`,
  seguido de `az ad sp create` e de `az ad app credential reset` (1 ano);
- `az aro hcp cluster external-auth create` (`entra`, com os clientes console e cli);
- o client secret vai, sem aparecer na tela, para o Secret `openshift-config/entra-console-openshift-console`
  e para o Key Vault da plataforma (`entra-<cluster>`);
- `cluster-admin` para quem rodou (UPN da conta logada no `az`).

Roda com a conta da pessoa, não com um SP. Quem não pode criar apps no tenant (modelo B) recebe os
dados da equipe de nuvem e roda a mesma etapa com `ENTRA_CLIENT_ID` informado: nesse caso a etapa
pula a criação do app e pede o secret com `read -s`.

**Sem essa etapa o cluster não termina de instalar.** O console fica parado, o `ClusterVersion` não
completa e o ACM mostra só a versão do Kubernetes.

### Etapa `importar` (nova)

No cluster novo, com o kubeconfig admin temporário (sem arquivo em disco):

- cria o `kube-system/additional-pull-secret` a partir de `creds/pull-secret.txt` (seção abaixo).

No hub, com o contexto `hub`:

- cria o `ManagedCluster` com os rótulos do `.env`, que são novas variáveis opcionais:
  `ACM_CLUSTERSET` (padrão `non-pro`) e `ACM_LABELS` (ex.: `env=dev`);
- cria o `auto-import-secret` a partir do kubeconfig admin temporário. Ele vai direto do `az` para o
  `oc` por pipe, sem arquivo nem tela. O ACM apaga esse Secret depois de importar;
- espera o `ManagedCluster` ficar `Available`.

Alternativa sem script: a tela **Infrastructure → Clusters → Import cluster** do ACM, com o
kubeconfig do `criar-cluster.sh acesso`.

### Pull secret da Red Hat: `creds/pull-secret.txt`

Um ARO HCP novo só baixa imagens do registry da Microsoft. O agente do ACM vem do
`registry.redhat.io` e, sem o pull secret da Red Hat, fica em `ImagePullBackOff`.

**O usuário coloca o pull secret em `creds/pull-secret.txt`, na raiz do repositório.** A pasta
`creds/` está no `.gitignore` e nunca vai para o Git. É o mesmo arquivo do passo 0 do
`plataforma/README.md`, usado no hub. Basta fazer isso uma vez, e ele serve para todos os
laboratórios:

```bash
# baixar em https://console.redhat.com/openshift/downloads (Pull secret)
mkdir -p creds && mv ~/Downloads/pull-secret.txt creds/ && chmod 600 creds/pull-secret.txt
git status --short creds/        # não deve listar nada
```

Antes de importar, a etapa `importar` cria, a partir desse arquivo, o Secret
`kube-system/additional-pull-secret` no cluster novo. É o mesmo mecanismo do ARO HCP usado no hub:
o `global-pull-secret-syncer` junta esse Secret ao pull secret dos nodes. Se `creds/pull-secret.txt`
não existir, a etapa para logo no começo e diz onde baixar o arquivo.

## O que vai para o Git

Nada por cluster. Os `.env` e o `creds/pull-secret.txt` ficam fora do Git, como no hub, e segredo
nenhum passa pelo Git.

## O que sai

| Item | Destino |
|---|---|
| Jobs do `charts/hcp/aro` (`criar`, `entra-id`, `importar`, `job-*.sh`, `login-az.sh`) e templates | removidos |
| `values.yaml` → `aro-hcp.env` gerado pelo chart, testes do chart | removidos |
| `bootstrap/1-clusters/raiz/appset-aro-hcp.yaml` e `clusters-aro-hcp/` | removidos |
| Segredo `sp-principal` no Key Vault | removido |
| `prereqs-azure.sh`, `criar-cluster.sh`, `lib-az.sh` | voltam a morar em `devops/aro-hcp/` (hoje são links para o chart) |
| ESO + `ClusterSecretStore azure-kv-plataforma` | ficam: guardam o secret do Entra ID e servem às aplicações |

**Cuidado ao tirar o ApplicationSet do `dev-aro-hcp`:** a Application tem finalizer, e o namespace
`dev-aro-hcp` do hub é o namespace do cluster no ACM. A remoção tem de ser **sem cascata**: tirar o
finalizer da Application antes de apagá-la. Assim o `ManagedCluster` e o namespace continuam.

## Fora do escopo

- Criar ARO HCP pelo ACM. O ACM não oferece isso, e a credencial Azure do ACM serve só para clusters
  IPI pelo Hive.
- Outras subscriptions ou tenants: basta logar o `az` na outra subscription antes do passo 3.
