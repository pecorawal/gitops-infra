# KPIs do baseline mínimo: antes × depois

`acs-baseline-kpis.sh` tira uma fotografia do ACS Central **antes** da implantação das políticas
mínimas ([`../politicas/`](../politicas/catalogo.yaml)). Rodado de novo a cada fase do rollout, ele
gera o **comparativo** e mostra, política por política, onde o enforce já está ligado e o que ele
efetivamente barrou.

- **Somente leitura:** só faz `GET` na API REST do Central.
- **Sem dependências:** `bash` 4+, `curl` e `jq` 1.6+, de qualquer máquina que alcance a rota do
  Central.

## O que mudou em relação à versão 1

A v1 tentava achar as políticas por expressões regulares sobre os nomes das defaults. Isso não
distinguia o clone da original, contava a mesma violação duas vezes e não via o efeito do enforce.

| Problema na v1 | v2 |
|---|---|
| Mapa por regex sobre o nome da default | Catálogo embutido com os **43 IDs** (B1a…R8b), casado pelo prefixo `BM-<id> ` do clone |
| Não distinguia clone de original | Para cada item: clone implantado, habilitado, em enforce, e se a **default original** continua habilitada (KPI BM-07) |
| "Enforce" sem olhar a fase | Enforce contado **na fase certa** (FAIL_BUILD no build, scale-to-zero/admission no deploy, kill pod no runtime) |
| Só contava ACTIVE e RESOLVED | Conta **ATTEMPTED**: deploys negados pelo Admission Controller (ENF-01/02) |
| Não via o enforce em runtime | Pods mortos (ENF-03), deployments escalados a zero (ENF-04), uso de break-glass (ENF-05) |
| Runtime acumulado desde sempre | Janela de eventos recentes (`-d`, padrão 7 dias) |
| Sem visão do build | BM-10: workloads rodando imagem que o gate de build barraria |
| Categoria fixa | `ROX_BASELINE_CATEGORY` / `ROX_BASELINE_PREFIX` configuráveis |

## Pré-requisitos

| Item | Detalhe |
|---|---|
| Token de API | *Platform Configuration → Integrations → API Token*, papel **Analyst**. Não use Admin. |
| Endpoint | Rota do Central, ex.: `central-stackrox.apps.<cluster>:443` |
| TLS | CA do Central em `ROX_CA_CERT` / `-C`; `-k` só em laboratório |

Em laboratório, sem token, dá para usar `ROX_ADMIN_PASSWORD` (usuário `admin`).

## Execução

```bash
export ROX_ENDPOINT=central-stackrox.apps.<cluster>:443
export ROX_API_TOKEN=<token Analyst>

./seguranca/acs/policies/minimas/kpis/acs-baseline-kpis.sh -o kpi-s0                 # dia 0, antes de tudo
./seguranca/acs/policies/minimas/kpis/acs-baseline-kpis.sh -o kpi-s2 -c kpi-s0       # fim da fase Inform
./seguranca/acs/policies/minimas/kpis/acs-baseline-kpis.sh -o kpi-s3 -c kpi-s2       # depois do enforce de build
# ... e assim por diante; -c aceita o diretório ou o kpis.json
```

Opções: `-o` saída · `-c` coleta anterior · `-d` janela em dias · `-C` CA · `-k` ignora TLS · `-l`
itens por página.

Os diretórios de saída contêm nomes de clusters, namespaces e imagens: **não os versione** num
repositório público.

**Cadência sugerida:** dia 0, fim de cada fase do rollout e mensalmente.

## Saída

| Arquivo | Conteúdo |
|---|---|
| `resumo.md` | KPIs por categoria; tabela das 43 políticas (clone × original); deploys barrados recentes; top políticas e namespaces |
| `kpis.csv` | KPIs com separador `;` (abre direto no Excel pt-BR) |
| `kpis.json` | Tudo estruturado: é o arquivo que o `-c` lê |
| `baseline-politicas.csv` | Por política: fase, modo-alvo, implantada, habilitada, enforce, violações, workloads, default original e se ela está habilitada |
| `comparativo.md` / `.csv` | Com `-c`: antes, depois, Δ, Δ% e tendência |
| `raw/` | Respostas brutas da API (evidência); `raw/erros.log` lista endpoints indisponíveis |

## Catálogo de KPIs

**Melhor** diz para que lado o KPI deve andar e define a tendência no comparativo. `info` é contexto.

### Inventário e vulnerabilidades

| ID | KPI | Melhor | Fonte |
|---|---|---|---|
| INV-01..05 | Clusters, clusters HEALTHY, namespaces, deployments, imagens | info | `/v1/clusters`, `/v1/namespaces`, `/v1/*count` |
| VUL-01/02 | Imagens com CVE Critical / Important corrigível | menor | `/v1/imagescount` |
| VUL-03/04 | Deployments (e %) com CVE Critical corrigível | menor | `/v1/deploymentscount` |
| VUL-05/06 | % imagens com CVE corrigível; soma de CVEs corrigíveis | menor | `/v1/images` |
| VUL-07/08 | Imagens com tag `latest`; com mais de 90 dias | menor | `/v1/imagescount` |
| VUL-09 | Exceções de CVE aprovadas | info | `/v2/vulnerability-exceptions` |

### Políticas (todas)

| ID | KPI | Melhor |
|---|---|---|
| POL-01..03 | Cadastradas, habilitadas, customizadas | info |
| POL-04 | Habilitadas com enforcement (qualquer fase) | maior |
| POL-05..07 | Enforcement em BUILD / DEPLOY / RUNTIME | maior |
| POL-08 | Habilitadas com notifier | maior |
| POL-09 | Na categoria `Baseline-Minimo` | maior |
| POL-10 | Gerenciadas como código (`source: DECLARATIVE`) | maior |

### Baseline mínimo (as 43)

| ID | KPI | Melhor | Como ler |
|---|---|---|---|
| BM-01/02 | Implantadas / habilitadas (de 43) | maior | 43 depois da fase 1 |
| BM-03..05 | Em enforce no BUILD / DEPLOY / RUNTIME (alvo 5 / 8 / 7) | maior | Acompanha o rollout |
| BM-06 | % do rollout de enforce concluído | maior | 20 políticas-alvo de enforce = 100% |
| BM-07 | Defaults clonadas ainda habilitadas | menor | Deve ser 0: senão as violações contam em dobro |
| BM-08 | Violações ativas das políticas do baseline | menor | A lista de trabalho |
| BM-09 | Workloads com violação de DEPLOY do baseline | menor | |
| BM-10 | Workloads rodando imagem que o gate de build barraria | menor | O débito que já está em produção |
| BM-11 | Violações RUNTIME do baseline na janela | menor | |

### Enforcement aplicado: o que o ACS efetivamente barrou

| ID | KPI | Melhor | Origem |
|---|---|---|---|
| ENF-01 | Deploys negados pelo Admission Controller (janela) | info | Alertas `Violation State: ATTEMPTED` |
| ENF-02 | Deploys negados (histórico) | info | idem, contagem total |
| ENF-03 | Pods mortos em runtime | info | Alertas com `KILL_POD_ENFORCEMENT` (soma de `enforcementCount`) |
| ENF-04 | Deployments escalados para zero | info | `SCALE_TO_ZERO_ENFORCEMENT`, sem os de break-glass |
| ENF-05 | Deployments liberados por break-glass | menor | Default *Emergency Deployment Annotation* |

São `info` porque o número certo depende do momento: na demo, subir é a prova de que funciona; em
produção, um ENF-01 alto e estável indica um time sem acesso ao `roxctl deployment check` na esteira.

### Violações e prontidão

| ID | KPI | Melhor |
|---|---|---|
| VIO-01 | Violações ativas (todas) | menor |
| VIO-02..04 | Ativas em BUILD / DEPLOY / RUNTIME | menor (BUILD é info: o `roxctl` não grava alerta) |
| VIO-05/06 | Ativas Critical / High | menor |
| VIO-07/08 | Deployments com violação; % com violação de DEPLOY | menor |
| VIO-09 | Violações RUNTIME na janela | menor |
| VIO-10 | Violações com enforcement aplicado | info |
| VIO-11 | Namespaces com violação Critical | menor |
| VIO-12 | Violações resolvidas (histórico) | maior |
| PRT-01/02 | Clusters com Admission Controller ativo; avaliando updates | maior |
| PRT-03 | Clusters com break-glass desabilitado | info |
| PRT-04..06 | Notifiers; integrações de registry; integrações de assinatura | maior |

## Limites da medição

- **Build não deixa rastro no Central.** `roxctl image check` e `deployment check` avaliam e devolvem
  o resultado, mas não gravam violação. A prova do gate de build é o log do pipeline; o BM-10 mede o
  que já roda e seria barrado.
- **Violações resolvidas somem da lista ativa.** Um workload apagado leva junto as violações de deploy
  e runtime; o histórico fica só em VIO-12 e ENF-02 (contagens).
- **O catálogo está embutido no script** (bloco `def catalogo`, entre marcadores), para o script
  rodar sozinho em qualquer máquina. Não edite à mão: o `scripts/gerar-politicas.py` reescreve o
  bloco a partir de `politicas/catalogo.yaml`.
