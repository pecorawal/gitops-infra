# Plano de implementação do bootstrap único

> **Para agentes:** sub-skill obrigatória: use superpowers:subagent-driven-development ou
> superpowers:executing-plans para executar este plano tarefa a tarefa. Os passos usam checkbox
> (`- [ ]`).

**Objetivo:** juntar os pontos de entrada do repositório em `bootstrap/0-hub`,
`bootstrap/1-clusters/{raiz,manifestos}` e `bootstrap/2-aplicacoes`, sem mudar o comportamento de
nada que já roda.

**Arquitetura:** só movimentação de arquivos (`git mv`) e reescrita de caminhos. Nenhum manifesto
muda de conteúdo além de `path:` e dos comentários "aplicar com `oc apply -f ...`".

**Ferramentas:** Git, YAML do Argo CD e do ACM, Helm (só para validar os charts), Bash.

**Spec:** `docs/superpowers/specs/2026-12-16-bootstrap-unico-design.md`

## Restrições globais

- Branch: `devops`. Não fazer push nem merge sem pedido do usuário.
- Todo `targetRevision` continua exatamente como está.
- Usar `git mv` em toda movimentação.
- Caminhos novos, copiados da spec:
  - `plataforma/bootstrap/*` vai para `bootstrap/0-hub/`.
  - `argocd/{root-main,root-clusters,provision-standalone,00-rbac-acm}.yaml` vão para
    `bootstrap/1-clusters/raiz/`.
  - `bootstrap/*.yaml` vai para `bootstrap/1-clusters/manifestos/`.
  - `argocd/root-apps.yaml` e `devops/argocd/root-devops.yaml` vão para `bootstrap/2-aplicacoes/`.
  - `seguranca/argocd/*.yaml` vai para `bootstrap/2-aplicacoes/seguranca/`.
- `root-main` e `root-clusters` passam a usar `path: bootstrap/1-clusters/manifestos`.
- Texto em português, no tom dos READMEs que já existem.

## Foco da revisão

1. **Raiz lendo a si mesma.** Nenhuma Application com `recurse: true` pode ter um `path` que
   contenha o próprio arquivo dela. Teste T1.4.
2. **Referência antiga esquecida.** Um grep pelos caminhos antigos tem que voltar vazio, com exceção
   da spec e deste plano. Teste T2.3.
3. **Links relativos quebrados nos READMEs.** Um link como `../../plataforma/README.md` precisa
   apontar para um arquivo que existe. Teste T3.3.
4. **Script com caminho embutido.** Exemplos: `quay-storage-azure.sh`, `preparar.sh`,
   `diagnosticar.sh` e `limpar-argocd.sh`. Cada um precisa passar no `bash -n` e não pode ter caminho
   antigo (coberto pelo T2.3). Teste T2.4.
5. **Merge para a `main` sem reaplicar `root-main`.** O aviso tem que estar no `bootstrap/README.md`.
   Teste T3.2.

---

### Task 1: mover os manifestos e corrigir os `path:`

**Arquivos:** todos os da tabela das restrições globais, mais os `path:` e comentários dentro deles.

- [ ] **T1.1** Rodar os `git mv` conforme as restrições globais. Ao final, `argocd/`,
  `devops/argocd/`, `seguranca/argocd/` e `plataforma/bootstrap/` não existem mais.
- [ ] **T1.2** Em `bootstrap/1-clusters/raiz/root-main.yaml` e `root-clusters.yaml`, trocar
  `path: bootstrap` por `path: bootstrap/1-clusters/manifestos`.
- [ ] **T1.3** Atualizar os comentários `oc apply -f <caminho>` dentro de todos os arquivos movidos.
- [ ] **T1.4** Verificar que nenhuma raiz lê a si mesma:
  `grep -rn "path: bootstrap" bootstrap/` deve mostrar só `bootstrap/1-clusters/manifestos`, e nenhum
  arquivo de `raiz/` pode estar dentro de `manifestos/`.
- [ ] **T1.5** Validar o YAML:
  `for f in $(git ls-files 'bootstrap/**.yaml'); do python3 -c "import sys,yaml;list(yaml.safe_load_all(open(sys.argv[1])))" "$f" || echo FAIL $f; done`
  Resultado esperado: nenhum `FAIL`.

### Task 2: referências em charts, scripts e documentação

**Arquivos:** os que aparecem em
`git grep -lE "plataforma/bootstrap|argocd/(root|provision|00-rbac)|devops/argocd|seguranca/argocd|(^|[ (\`'\"/])bootstrap/[0-9a-z]"`.
Entre eles estão `docs/main/*`, `docs/main/scripts/*`, `README.md`, `gitops-workflow.md`,
`devops/README.md`, `devops/aro-hcp/README.md`, `devops/aro-hcp/aro-hcp.env.example`,
`devops/scripts/preparar.sh`, `plataforma/README.md`, `plataforma/catalogo/values.yaml`,
`plataforma/operadores/quay/values.yaml`, `seguranca/README.md`, `seguranca/docs/roteiro-demo.md` e
comentários em `charts/*`.

- [ ] **T2.1** Reescrever cada caminho antigo para o novo. Nos casos em que o texto diz "a pasta
  `bootstrap/`" no sentido do fluxo de clusters, usar `bootstrap/1-clusters/manifestos/`.
- [ ] **T2.2** Nas referências a `charts/hub-*` ou `bootstrap/hub` que tenham sobrado do commit
  `1f9c8cc`, apontar para `plataforma/operadores/<operador>`.
- [ ] **T2.3** O grep do item "Arquivos" acima, excluindo `docs/superpowers/` e os caminhos novos
  (`bootstrap/0-hub`, `bootstrap/1-clusters`, `bootstrap/2-aplicacoes`), deve voltar vazio.
- [ ] **T2.4** `bash -n` em todos os `.sh` alterados. Resultado esperado: nenhum erro.
- [ ] **T2.5** `helm template` em cada chart de `charts/` cujo comentário tenha mudado: renderiza
  igual a antes (`diff` vazio contra a renderização feita no `HEAD~`).

### Task 3: `bootstrap/README.md` e commit

- [ ] **T3.1** Criar `bootstrap/README.md`. Ele precisa ter:
  - a árvore das três etapas;
  - o que se aplica à mão em cada uma: `0-hub/00..02`, `1-clusters/raiz/root-main.yaml` e as raízes
    de `2-aplicacoes/`;
  - um link para o guia de cada etapa (`../devops/aro-hcp/README.md`, `../plataforma/README.md`,
    `../docs/main/`).
- [ ] **T3.2** Incluir no README uma seção "Antes do merge para a main" dizendo que é preciso
  reaplicar `bootstrap/1-clusters/raiz/root-main.yaml`. O motivo: a `main-bootstrap` que está no hub
  ainda usa `path: bootstrap` com `recurse`.
- [ ] **T3.3** Conferir os links relativos de todos os `.md` alterados: cada link `](caminho)` local
  deve resolver para um arquivo existente. Resultado esperado: nenhum link quebrado.
- [ ] **T3.4** Fazer um único commit na `devops`:
  `bootstrap: ponto de entrada único (0-hub, 1-clusters, 2-aplicacoes)`, com a linha Co-Authored-By.
