> **Substituído** por `docs/superpowers/specs/2026-12-17-laboratorios-aro-hcp-simples-design.md` (o chart `charts/hcp/aro` foi removido).

# Pendências do chart charts/hcp/aro

Registro da execução do plano `2026-12-16-chart-hcp-aro.md`: decisões tomadas durante a execução, pontos menores adiados e verificações que só podem ser feitas num hub real.

## Verificar uma vez num hub real (antes de criar um cluster)

- Task 1: ⚠️ README runbook verificado pelo controller: nenhum cp/source dos scripts no README; comandos ./devops/aro-hcp/*.sh resolvem pelos links
- Task 4: ⚠️ verificar que mcr.microsoft.com/azure-cli traz jq e bash — levar à revisão final/README
- Task 5: ⚠️ não verificado contra o az real: `keyvault secret download --file` e `request-credential --file` sem --context — levar à revisão final/README
- Task 5: ⚠️ não verificado contra az/oc reais: request-credential --context, secret set --tags, formato do whoami --show-server
- Task 7: ⚠️ confirmar no hub que o operador ESO cria o namespace de operandos external-secrets (onde vai o azure-kv-eso)
- Task 7: ⚠️ remoção assume applicationsSync padrão no controller de ApplicationSet (não visível no repo)

## Decisões tomadas na execução

- Ruling: T2 inclui azure.platformTenantId e azure.platformKeyVault na estrutura do values (T4/T5 consomem) — plano os cita só em T4/T5 — custo: nenhum
- Ruling: o ConfigMap de T2 leva só files/*.sh como scripts; aro-hcp.env.tpl é renderizado na chave aro-hcp.env — custo: nenhum
- Task 1: Ruling: corrigir achar_az (type -P az) dentro da Task 1 — o Job da Task 4 usa az só no PATH; portabilidade é o objetivo da Task 1 — custo: diff um pouco maior
- Task 2: Ruling: TDD retroativo (RED mostrado removendo templates/) aceito — os testes exercitam render real e falham sem o código — custo: teste que passaria por acaso não foi descartado antes
- Task 2: minor (deferred): test_render.py:48 conta exata de chaves do ConfigMap quebra quando outra task adicionar .sh (Tasks 4-6 adicionam!) — Ruling: não entra no loop; levado ao dispatch da Task 4 (primeira a adicionar .sh), que ajusta o assert
- Task 3: Ruling: segredo entra-<cluster> em soft-delete (cluster recriado com mesmo nome) — levar à Task 5: entra-id.sh trata segredo deletado (recover ou purge) — custo: recriação falharia no secret set
- Task 4: review → spec ❌ (timeoutSeconds 3600 ≠ 7200) + Ruling: `-p "$SECRET"` com segredo iniciado por "-" re-graduado de Minor para Important — falha o login de verdade (segredos do Entra podem conter "-") — custo: nenhum
- Task 4: minor (deferred): securityContext explícito (allowPrivilegeEscalation false, drop ALL, runAsNonRoot, seccomp RuntimeDefault) nos dois containers — Ruling: incluído na fix round 1 porque as Tasks 5/6 copiam o template do Job (load-bearing) — custo: round um pouco maior
- Task 4: Ruling: runAsNonRoot sem runAsUser é seguro no OpenShift — a SCC restricted-v2 injeta runAsUser do range do namespace, independentemente do USER da imagem — custo se errado: pod não sobe, erro visível no primeiro sync (fácil de corrigir com runAsUser)
- Task 5: Ruling: aceito o desvio do implementador — app criada nesta execução sempre gera secret novo (o entra-<cluster> no cofre seria da app antiga, apagada) — custo se errado: rotação extra do secret numa recriação
- Task 6: Ruling: verbo patch em secrets acrescentado ao Role — oc apply num auto-import-secret existente faz PATCH — custo: um verbo a mais no namespace do cluster
- Final: Ruling: Minor 1 (README diz que não há finalizer — há) re-graduado para Important — instrução de remoção errada para o operador — custo: nenhum
- Final: Ruling: Minor 5 (temp com kubeconfig/segredo no /tmp do container sobrevive a pod morto; Jobs sem TTL) re-graduado para Important — segredo em disco do nó — custo: nenhum

## Pontos menores adiados

- Task 1: testes de az no PATH/venv usam PATH do host (um az real poderia mascarar regressão) — usar PATH mínimo ou checar STUB_LOG
- Task 1: mensagens dos scripts citam ./devops/aro-hcp/... também no Job (cosmético)
- Task 2: test_render.py:48 conta exata de chaves do ConfigMap quebra quando outra task adicionar .sh (Tasks 4-6 adicionam!) — Ruling: não entra no loop; levado ao dispatch da Task 4 (primeira a adicionar .sh), que ajusta o assert
- Task 2: test_falha_kms_desligado só checa "kms" no stderr
- Task 2: números (replicas/callbackPort) via {{ }} podem virar notação científica
- Task 2: só 00-namespace inclui aro.validate (render falha inteiro mesmo assim)
- Task 2: placeholder em campo aroHcp agora falha com "caracteres invalidos" em vez da lista "ainda por preencher" — levar à Task 7 (test_modelo_renderiza espera mensagem de placeholder)
- Task 2: valor null em aroHcp vira "<nil>" e é recusado (não é bypass)
- Task 3: comentário em plataforma/operadores/eso/values.yaml diz que o script imprime appId/secret (não imprime)
- Task 3: keyvault-plataforma.sh `role assignment list || echo 0` esconde erro de leitura
- Task 3: --purge-protection ignorado em silêncio quando o cofre já existe
- Task 4: securityContext explícito (allowPrivilegeEscalation false, drop ALL, runAsNonRoot, seccomp RuntimeDefault) nos dois containers — Ruling: incluído na fix round 1 porque as Tasks 5/6 copiam o template do Job (load-bearing) — custo: round um pouco maior
- Task 4: documentar no README (Task 7) "Job falhou/para rodar de novo: apague o Job"; mudança só no ConfigMap não re-roda
- Task 4: checagem de tenant poderia vir antes do login (ordem mandada pelo plano)
- Task 4: segredo visível em /proc/<pid>/cmdline dentro do pod (aceito pelo plano)
- Task 5: admin removido da lista deixa o clusterrolebinding aro-admin-<i> antigo no cluster
- Task 5: consistência eventual do Entra pode gerar app duplicada numa repetição rápida (próxima execução para com mensagem clara)
- Task 5: segredo_existe/show-deleted engolem erros (throttling vira "ausente" → reset extra)
- Task 5: retry de credential reset --append pode deixar credenciais órfãs na app
- Task 5: `tenta az ad sp create` sai sem mensagem clara
- Task 5: teste do external-auth não confere extra-scopes por client
- Task 5: documentar no values que remover/reordenar admins não remove bindings antigos
- Task 5: normaliza_url falha alto em porta diferente (:6443) — nunca grava no cluster errado
- Task 6: ResourceWarning (arquivo de log não fechado) em test_entra_id.py — saída da suíte não está limpa
- Task 6: oc apply client-side grava o kubeconfig também na anotação last-applied (mesma fronteira; ACM apaga o Secret) — considerar --server-side
- Task 6: faltam testes para ManagedCluster sem Available e para falha do oc get
- Task 7: plataforma/README.md passo 3b antes do 4 mas depende do 4; frase colada
- Task 7: bootstrap/README.md:125 tabela lista o Secret do ESO antes do 02
- Task 7: chart README "e, se quiser:" ambíguo no delete+purge
- Task 7: passo 2 da remoção não diz para esperar NotFound antes do passo 3
- Task 7: teste de ordem não cobre git_rm < oc get application nem a linha oc delete application
- Final: vault compartilhado entre todos os namespaces de cluster (sp-* com Owner, entra-*); documentar o trade-off
- Final: ClusterSecretStore habilitado com placeholders <KEYVAULT_URL>/<TENANT_ID> ainda renderiza
- Final: estado_cluster transforma qualquer falha do az em "não existe" → create (PUT) — pré-existente, agora automatizado
- Final: comentário em eso/values.yaml diz que o script imprime appId/secret
- Final: mensagem genérica no apply falho não dá a causa (Forbidden/webhook)
- Final: Secrets criados antes por client-side apply mantêm a anotação last-applied com dados antigos
- Final: helper verifica_segredos_em_memoria importado de outro módulo de teste (mover para helpers.py)
- Final: cache do az login (AZURE_CONFIG_DIR) num emptyDir em disco, não Memory
- Final: Job em execução com spec alterada é morto e recriado (idempotente; documentar)
