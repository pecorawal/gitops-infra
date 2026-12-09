# Scorecard ACS · medição por momento

Varre **todas as políticas customizadas** do ACS Central (a taxonomia criada pelo cliente; as nativas
do ACS ficam fora) e **tudo o que está violando essas regras**. Com isso, calcula cada KPI do
**Scorecard ACS (alpha)** conforme a coluna *Como calcular*, agrupado por Business Objective, e gera a
**Jornada de Fundação** com a linha de base preenchida.

- **Momento 0:** linha de base, medida com as políticas customizadas de hoje.
- **Momento 1:** segunda fase (ex.: 30 dias depois), com os mesmos parâmetros, comparada ao momento 0.

> A numeração é a do **Scorecard ACS** (21 KPIs), não a do Scorecard DevSecOps usada no workshop.

## Uso

```bash
export OC_CONTEXT=<contexto do hub>     # opcional: inventário ACM, Compliance Operator, EST-02
cd seguranca/scorecard
# O script pergunta o endpoint do Central e a credencial. O token (ou a senha do
# admin, com Enter em branco) é lido sem eco e não fica no histórico do shell.

# Ver as políticas customizadas e quais KPIs cada uma alimenta
./medir-scorecard.py politicas                    # --filtro '^BNB-' se a taxonomia usar prefixo no nome

# Momento 0 — linha de base
./medir-scorecard.py medir --cliente "BNB" --momento 0 --rotulo "linha de base" \
    --ns-producao 'bnb-.*-prd' --perfis-compliance pci-dss \
    --valor total_clusters=<n> --valor EFC-03=<h/mês> --valor REC-01=<dias> \
    --valor build_reprovados=<n> --valor build_violacoes=<n>

# Momento 1 — mesmos parâmetros, ~30 dias depois
./medir-scorecard.py medir --cliente "BNB" --momento 1 --rotulo "30 dias" ...
./medir-scorecard.py comparar --cliente "BNB"
```

Saída em `medicoes/<cliente>/` (fora do Git, contém dados do cliente):

| Arquivo | Conteúdo |
|---|---|
| `momento-N_AAAA-MM-DD/snapshot.json` | tudo o que foi medido: KPIs, políticas, categorias, parâmetros, avisos |
| `momento-N_AAAA-MM-DD/kpis.csv` | os 21 KPIs: Business Objective, fórmula, valor, origem (auto, manual ou n/d) e detalhe |
| `momento-N_AAAA-MM-DD/politicas.csv` | cada política customizada: categorias, modo, origem, violações e KPIs |
| `jornada-fundacao.html` / `.md` | Jornada (8 KPIs; metas e responsáveis hachurados), os 21 KPIs por Business Objective, taxonomia por categoria e políticas |

## Como a política customizada vira KPI

O script lê de cada política o estágio, a categoria, o enforcement e os critérios. Daí deduz quais KPIs
ela alimenta, sem nenhuma lista configurada. Só entram as violações das políticas customizadas em
namespaces de aplicação (`--excluir-ns` tira os de plataforma), dentro da janela (`--janela`, padrão 30
dias).

| KPI | Como calcular (Scorecard ACS) | Como o script mede | Políticas customizadas usadas |
|---|---|---|---|
| RSK-01 | Clusters com Secured Cluster saudável ÷ total de clusters | `HEALTHY` no ACS ÷ `total_clusters` (ou ManagedClusters do ACM) | — |
| RSK-02 | Builds reprovados + deploys bloqueados, por mês | violações `DEPLOY` em `ATTEMPTED` + `build_reprovados`, normalizado para 30 dias | todas |
| RSK-03 | (build + deploy) ÷ (build + deploy + runtime) | estágio de cada violação + `build_violacoes` do CI | todas |
| RSK-04 | CVEs críticas/importantes com correção em produção | CVEs únicas com `fixedBy` nas imagens de `--ns-producao` | — |
| RSK-05 | Dias entre detecção e deploy da imagem corrigida | `resolvedAt − firstOccurred` das violações de CVE resolvidas | categoria *Vulnerability Management* ou critério de CVE |
| RSK-06 | Ações diretas (exec, edição manual, Secret) por mês | violações de runtime, normalizado para 30 dias | runtime com *Kubernetes Events*, audit log ou critério `Kubernetes Resource`/`API Verb` |
| RSK-07 | Deployments de produção sem NetworkPolicy ÷ total | deployments com violação ativa ÷ deployments em `--ns-producao` | critério `Has Ingress/Egress Network Policy` |
| RSK-08 | Controles aprovados ÷ avaliados (CIS, NIST, PCI-DSS) | PASS ÷ (PASS + FAIL), ACS Compliance (fallback: Compliance Operator) | — |
| RSK-09 | CVEs com exceção vencida em produção | CVEs de exceções aprovadas e vencidas (confirmar se seguem em produção) | — |
| EST-01 | Ativas geridas pelo Git ÷ total de ativas | origem declarativa ÷ ativas no Central; o detalhe traz o recorte das customizadas | — |
| EST-02 | Dias entre publicar no Git e a frota avaliando | commit → `AcceptedByCentral` da SecurityPolicy (`--politicas-dir`) | as do diretório |

Os KPIs EFC-*, REC-*, RSK-10, EST-03 e EST-04 vêm de fora do ACS (timesheet, ITSM, CI, inventário) e
entram com `--valor KPI=N`.

## Credenciais

- **Interativo (padrão):** o script pergunta o endpoint e o *API Token* do ACS (papel **Analyst**), sem
  eco. Com Enter em branco no token, pede a senha do usuário `admin`. Nada aparece na tela nem fica no
  histórico do shell.
- **Não interativo (CI):** defina `ROX_ENDPOINT` e `ROX_API_TOKEN` (ou `ROX_ADMIN_PASSWORD`) pelo
  mecanismo de secrets da ferramenta. Sem terminal e sem as variáveis, o script para com erro.
- Token do OpenShift (`sha256~…`) não serve: o Central o recusa.

## Para a comparação valer

- Use os mesmos `--filtro`, `--ns-producao`, `--excluir-ns` e `--janela` nos dois momentos. O `comparar` avisa se divergirem.
- RSK-02 tende a **subir** no começo (mais visibilidade) e cair depois. Leia sempre junto com RSK-03.
- Sem `total_clusters` e sem hub ACM, o RSK-01 usa o próprio ACS como denominador e tende a 100%. O script avisa.
