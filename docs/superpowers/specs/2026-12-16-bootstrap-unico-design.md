# Bootstrap único: clusters e aplicações

## Por quê

A subida do ARO HCP pela branch `devops` funcionou e virou o caminho de referência. Mas os pontos de
entrada do repositório estão em seis lugares (`bootstrap/`, `argocd/`, `plataforma/bootstrap/`,
`devops/argocd/`, `seguranca/argocd/`, `workloads/`). O objetivo é ter **um só `bootstrap/`**, lido
na ordem em que se sobe um ambiente, separando o deploy de clusters do deploy de aplicações.

## Objetivos

- Um único diretório `bootstrap/` com três etapas numeradas:
  - `0-hub/`: o que transforma o cluster-raiz em hub.
  - `1-clusters/`: provisionamento e import de clusters pelo ACM.
  - `2-aplicacoes/`: as raízes das aplicações.
- Fazer as mudanças com `git mv`, para que o histórico continue legível.
- Atualizar todas as referências a caminhos no mesmo commit. São cerca de 40 arquivos, entre
  manifestos, charts, scripts e READMEs.
- Criar um `bootstrap/README.md` com a ordem de aplicação.

## Fora do escopo

- Unificar as branches. Cada raiz continua com o `targetRevision` que tem hoje (`main`, `devops` ou
  `seguranca`).
- Mudar o conteúdo dos manifestos além dos caminhos.
- Mexer em `plataforma/catalogo`, `plataforma/operadores`, `charts/`, `clusters/`, `imports/` e
  `workloads/`. Eles continuam onde estão.

## O que seria um fracasso

- Uma Application que passe a se incluir no próprio `path`, como uma raiz recursiva lendo a pasta
  onde ela mesma está.
- Uma referência antiga esquecida em script ou README.

## Abordagens consideradas

1. **Bootstrap único numerado por etapa (escolhida).** `0-hub`, `1-clusters` e `2-aplicacoes`. A
   ordem de subida fica visível e a plataforma do hub ganha um lugar próprio.
2. **Bootstrap com só duas pastas (clusters e aplicações).** A plataforma do hub precisaria entrar
   à força em uma das duas, e ela não é nenhuma das duas coisas.
3. **Só mover `plataforma/bootstrap` para dentro de `bootstrap/`.** Resolve a duplicidade do nome,
   mas deixa as raízes de `argocd/`, `devops/argocd` e `seguranca/argocd` espalhadas.

## Mapa de movimentação

| De | Para |
|---|---|
| `plataforma/bootstrap/*` (incluindo `scripts/`) | `bootstrap/0-hub/` |
| `argocd/root-main.yaml`, `argocd/root-clusters.yaml`, `argocd/provision-standalone.yaml`, `argocd/00-rbac-acm.yaml` | `bootstrap/1-clusters/raiz/` |
| `bootstrap/*.yaml` (GitOpsCluster, ApplicationSets, ClusterSets, Placements, credenciais) | `bootstrap/1-clusters/manifestos/` |
| `argocd/root-apps.yaml` | `bootstrap/2-aplicacoes/root-apps.yaml` |
| `devops/argocd/root-devops.yaml` | `bootstrap/2-aplicacoes/root-devops.yaml` |
| `seguranca/argocd/*.yaml` | `bootstrap/2-aplicacoes/seguranca/` |

A pasta `argocd/` da raiz deixa de existir. O mesmo vale para `devops/argocd/`, `seguranca/argocd/`
e `plataforma/bootstrap/`.

**Decisão minha:** `1-clusters` foi dividido em `raiz/`, que é aplicado à mão, e `manifestos/`, que
é o que a raiz lê. Assim `root-main` e `root-clusters` passam a usar
`path: bootstrap/1-clusters/manifestos` e não leem a si mesmos.

## Riscos e o que fazer

- **O hub em execução não muda.** As raízes que já estão no cluster guardam o `path` antigo. Na
  `devops`, só os caminhos de `plataforma-raiz` (`plataforma/catalogo`) e `root-devops`
  (`devops/gitops/argocd`) importam, e eles não mudam.
- **Merge para a `main`.** A Application `main-bootstrap` que está no hub usa `path: bootstrap` com
  `recurse: true`. Depois do merge, ela passaria a ler `bootstrap/` inteiro, incluindo `0-hub` e as
  raízes. **Antes do merge**, é preciso reaplicar `bootstrap/1-clusters/raiz/root-main.yaml` com o
  novo `path`. Isso tem que estar escrito no `bootstrap/README.md` e na descrição do PR.
- **Comentários de "aplicar com `oc apply -f ...`" dentro dos manifestos** são atualizados junto.

## Fica para quem implementar

- O texto exato do `bootstrap/README.md`. Ele deve ser curto: as três etapas, o que se aplica à mão
  em cada uma e um link para o guia detalhado de cada uma (`devops/aro-hcp`, `plataforma/README.md`
  e `docs/main/`).
- Atualizar a árvore de diretórios do `README.md` raiz. Há um workflow `readme-tree.yaml`: conferir
  se ele gera essa árvore sozinho.
