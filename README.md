# Repositório de Infraestrutura de cluster gerenciados pelo Red Hat ACM através de GitOps.

Neste repositório está a definição de um OpenShift GitOps para importação e orquestração de clusters no Red Hat Advanced Cluster Management for Kubernetes.

## Branch `main` — provisionamento de OpenShift IPI na Azure

Esta branch entrega o fluxo completo, dirigido por **um único `values.yaml` por cluster**:

1. **Provisionamento** — cluster OpenShift IPI na Azure (BYO VNet, privado) via Hive/ACM, a partir de uma **única Credential do ACM** compartilhada por todos os clusters
2. **IngressControllers** — privado (LB interno, `pri.example.com`) e público (LB externo, `example.com`), separados pela label `ingress-type`; o `default` fica reservado às aplicações internas do OpenShift
3. **ExternalDNS** — uma instância para a Azure Private DNS Zone e outra para a Azure DNS Zone pública
4. **cert-manager** — `ClusterIssuer` ACME/DNS01 emitindo os wildcards `*.example.com` e `*.pri.example.com`
5. **NSG rule** — CronJob idempotente que sincroniza a inbound rule do NSG da Azure com o IP público do Load Balancer do IngressController (TCP 80/443 do Internet)

```bash
oc apply -f bootstrap/1-clusters/raiz/00-rbac-acm.yaml       # RBAC do ArgoCD sobre ACM/Hive (cluster-admin)
oc apply -f bootstrap/1-clusters/raiz/root-main.yaml      # uma única vez

cp -r clusters/azr-main-dev-01 clusters/<seu-cluster>
./docs/main/scripts/preparar-credenciais.sh <seu-cluster>   # namespace + credenciais
# preencher os <PREENCHER>, virar os enabled: true, commitar

./docs/main/scripts/diagnosticar.sh <seu-cluster>           # se algo não andar
./docs/main/scripts/limpar-argocd.sh                        # zerar o ArgoCD (dry-run)
```

📖 **Guia completo: [`docs/main/`](docs/main/00-visao-geral.md)** — inclui
[como adicionar novos operadores, manifestos e camadas](docs/main/05-estender.md).

| Diretório | Papel |
|---|---|
| `clusters/` | um `values.yaml` por cluster **provisionado** (IPI Azure) |
| `imports/` | um `values.yaml` por cluster **importado** (ROSA/ARO/GCP já existente) |
| `charts/cluster-bundle/` | o app-of-apps: emite as Applications de cada camada |
| `charts/azure-ipi-cluster/` | Hive `ClusterDeployment` + `install-config` + ACM (roda no hub) |
| `charts/cluster-operators/` | cert-manager e ExternalDNS Operator (roda no cluster gerenciado) |
| `charts/cert-manager-config/` | ClusterIssuers e Certificates |
| `charts/ingress-controllers/` | IngressController privado e público |
| `charts/external-dns-config/` | instâncias do ExternalDNS por zona |
| `charts/nsg-rule/` | CronJob que sincroniza a inbound rule do NSG com o IP do LB do ingress |
| `charts/cluster-autoscaling/` | ClusterAutoscaler + MachineAutoscaler (autoscaling do pool worker) |
| `charts/machine-pools/` | MachinePools adicionais do Hive: novos tipos de MachineSet no cluster, com autoscaling opcional (roda no hub) |

## Branch `seguranca` — demo do ACS para o time de segurança

Políticas do ACS como código, admission controller barrando deploys do Argo CD, cobertura do ACS
garantida pelo ACM e os 8 KPIs de segurança do Scorecard DevSecOps coletados ao vivo.

📖 **[`seguranca/`](seguranca/README.md)** — [roteiro da demo](seguranca/docs/roteiro-demo.md) ·
[os 8 KPIs](seguranca/docs/kpis-seguranca.md)

**Políticas mínimas do ACS** ([`seguranca/acs/policies/minimas/`](seguranca/acs/policies/minimas/README.md)):
43 políticas como código (CR `SecurityPolicy`) clonadas das defaults na categoria `Baseline-Minimo`,
com rollout por fase (Inform → enforce em build → deploy → runtime), KPIs antes × depois e um
[guia de demonstração](seguranca/acs/policies/minimas/docs/guia-demonstracao.md) por fase.

## Por onde começar: `bootstrap/`

As raízes que se aplicam à mão ficam em [`bootstrap/`](bootstrap/README.md), em três etapas:
`0-hub/` (o cluster-raiz vira hub), `1-clusters/` (deploy de clusters) e `2-aplicacoes/` (deploy de
aplicações).

## Plataforma do cluster-raiz — operadores padrão via Argo CD

Todo cluster que recebe o OpenShift GitOps (o cluster-raiz) sobe os demais operadores como
Applications do Argo CD, escolhidos por `true`/`false` num catálogo com a versão estável de cada um.

| Diretório | Papel |
|---|---|
| `bootstrap/0-hub/` | o que é manual: operador do GitOps, RBAC do Argo CD e a Application raiz |
| `plataforma/catalogo/` | **liga/desliga e canal estável** de GitOps, Pipelines, ACM, ACS, Quay e ESO |
| `plataforma/operadores/<operador>/` | um chart por operador: instâncias, customizações e versão de laboratório (sobrepõe o catálogo) |

📖 **[`plataforma/`](plataforma/README.md)**

## Branch `devops` — esteira Pipelines + esteira GitOps com dois clusters

OpenShift Pipelines no hub testa, constrói e publica a imagem no Quay do cluster gerenciado; o Argo CD do hub,
integrado ao ACM, implanta no cluster gerenciado (DEV com auto-sync, PROD com sync manual), com drift e rollback por Git.

📖 **[`devops/`](devops/README.md)** — [guion de la demo](devops/docs/guion-demo.md) ·
[métricas DORA](devops/docs/kpis-devops.md)

<!-- readme-tree start -->
```
.
├── .github
│   └── workflows
│       ├── acs-image-check.yaml
│       └── readme-tree.yaml
├── .gitignore
├── README.md
├── bootstrap
│   ├── 0-hub
│   │   ├── 00-gitops-operator.yaml
│   │   ├── 01-argocd-rbac.yaml
│   │   ├── 02-raiz-plataforma.yaml
│   │   └── scripts
│   │       ├── keyvault-plataforma.sh
│   │       └── quay-storage-azure.sh
│   ├── 1-clusters
│   │   ├── manifestos
│   │   │   ├── 00-namespaces.yaml
│   │   │   ├── 01-gitops-cluster.yaml
│   │   │   ├── 02-appset-main.yaml
│   │   │   ├── 03-cluster-set-bindings.yaml
│   │   │   ├── 04-placements-por-clusterset.yaml
│   │   │   ├── 05-acm-credentials-store.yaml
│   │   │   ├── app-set-import.yaml
│   │   │   ├── channel.yaml
│   │   │   ├── cluster-set-binding.yaml
│   │   │   ├── cluster-set.yaml
│   │   │   └── main-placement.yaml
│   │   └── raiz
│   │       ├── 00-rbac-acm.yaml
│   │       ├── appset-aro-hcp.yaml
│   │       ├── provision-standalone.yaml
│   │       ├── root-clusters.yaml
│   │       └── root-main.yaml
│   ├── 2-aplicacoes
│   │   ├── root-apps.yaml
│   │   ├── root-devops.yaml
│   │   └── seguranca
│   │       ├── app-acs-policies.yaml
│   │       └── app-pagamentos-demo.yaml
│   └── README.md
├── charts
│   ├── azure-ipi-cluster
│   │   ├── Chart.yaml
│   │   ├── templates
│   │   │   ├── 00-namespace.yaml
│   │   │   ├── 01-externalsecret-credentials.yaml
│   │   │   ├── 02-install-config-secret.yaml
│   │   │   ├── 03-clusterdeployment.yaml
│   │   │   ├── 04-machinepool-worker.yaml
│   │   │   ├── 05-managedcluster.yaml
│   │   │   └── 06-klusterletaddonconfig.yaml
│   │   └── values.yaml
│   ├── cert-manager-config
│   │   ├── Chart.yaml
│   │   ├── templates
│   │   │   ├── 00-certmanager-operator-config.yaml
│   │   │   ├── 10-clusterissuer-selfsigned.yaml
│   │   │   ├── 11-clusterissuer-internal-ca.yaml
│   │   │   ├── 12-clusterissuer-letsencrypt.yaml
│   │   │   ├── 20-certificate-ingress-private.yaml
│   │   │   ├── 21-certificate-ingress-public.yaml
│   │   │   └── 30-certificates-apps.yaml
│   │   └── values.yaml
│   ├── cluster-autoscaling
│   │   ├── Chart.yaml
│   │   ├── templates
│   │   │   ├── 10-clusterautoscaler.yaml
│   │   │   └── 20-machineautoscaler.yaml
│   │   └── values.yaml
│   ├── cluster-bundle
│   │   ├── Chart.yaml
│   │   ├── templates
│   │   │   ├── 00-provision-app.yaml
│   │   │   ├── 05-machinepools-app.yaml
│   │   │   ├── 10-operators-app.yaml
│   │   │   ├── 20-cert-manager-app.yaml
│   │   │   ├── 30-ingress-app.yaml
│   │   │   ├── 40-external-dns-app.yaml
│   │   │   ├── 50-nsg-app.yaml
│   │   │   ├── 60-autoscaling-app.yaml
│   │   │   ├── 70-identity-provider-app.yaml
│   │   │   ├── 99-bundle-info.yaml
│   │   │   ├── _helpers.tpl
│   │   │   └── _validate.tpl
│   │   └── values.yaml
│   ├── cluster-operators
│   │   ├── Chart.yaml
│   │   ├── templates
│   │   │   ├── 00-namespaces.yaml
│   │   │   ├── 10-cert-manager-operator.yaml
│   │   │   ├── 20-external-dns-operator.yaml
│   │   │   └── 90-extra-operators.yaml
│   │   └── values.yaml
│   ├── external-dns-config
│   │   ├── Chart.yaml
│   │   ├── templates
│   │   │   ├── 00-azure-config-secret-private.yaml
│   │   │   ├── 01-azure-config-secret-public.yaml
│   │   │   ├── 10-externaldns-private.yaml
│   │   │   └── 20-externaldns-public.yaml
│   │   └── values.yaml
│   ├── hcp
│   │   └── aro
│   │       ├── Chart.yaml
│   │       ├── README.md
│   │       ├── files
│   │       │   ├── aro-hcp.env.tpl
│   │       │   ├── criar-cluster.sh
│   │       │   ├── entra-id.sh
│   │       │   ├── importar.sh
│   │       │   ├── job-criar.sh
│   │       │   ├── lib-az.sh
│   │       │   ├── login-az.sh
│   │       │   └── prereqs-azure.sh
│   │       ├── templates
│   │       │   ├── 00-namespace.yaml
│   │       │   ├── 05-externalsecret.yaml
│   │       │   ├── 10-configmap.yaml
│   │       │   ├── 20-rbac.yaml
│   │       │   ├── 30-job-criar.yaml
│   │       │   ├── 40-job-entra-id.yaml
│   │       │   ├── 50-managedcluster.yaml
│   │       │   ├── 51-klusterletaddonconfig.yaml
│   │       │   ├── 60-job-importar.yaml
│   │       │   └── _validate.tpl
│   │       ├── tests
│   │       │   ├── fixtures
│   │       │   │   └── valido.yaml
│   │       │   ├── helpers.py
│   │       │   ├── stubs
│   │       │   │   ├── az
│   │       │   │   └── oc
│   │       │   ├── test_appset.py
│   │       │   ├── test_credenciais.py
│   │       │   ├── test_entra_id.py
│   │       │   ├── test_importar.py
│   │       │   ├── test_job_criar.py
│   │       │   ├── test_render.py
│   │       │   └── test_scripts.py
│   │       └── values.yaml
│   ├── identity-provider
│   │   ├── Chart.yaml
│   │   ├── templates
│   │   │   ├── 00-oauth.yaml
│   │   │   └── _validate.tpl
│   │   └── values.yaml
│   ├── import-cluster
│   │   ├── Chart.yaml
│   │   └── templates
│   │       ├── 00-namespace.yaml
│   │       ├── 01-external-secret-kubeconfig.yaml
│   │       ├── 02-managed-cluster.yaml
│   │       └── placement.yaml
│   ├── ingress-controllers
│   │   ├── Chart.yaml
│   │   ├── templates
│   │   │   ├── 00-default-route-selector.yaml
│   │   │   ├── 10-ingresscontroller-private.yaml
│   │   │   └── 20-ingresscontroller-public.yaml
│   │   └── values.yaml
│   ├── machine-pools
│   │   ├── Chart.yaml
│   │   ├── templates
│   │   │   ├── 10-machinepools.yaml
│   │   │   └── _validate.tpl
│   │   └── values.yaml
│   └── nsg-rule
│       ├── Chart.yaml
│       ├── templates
│       │   ├── 00-namespace.yaml
│       │   ├── 10-serviceaccount.yaml
│       │   ├── 11-role.yaml
│       │   ├── 12-rolebinding.yaml
│       │   ├── 20-configmap-script.yaml
│       │   ├── 30-cronjob.yaml
│       │   └── _validate.tpl
│       └── values.yaml
├── clusters
│   └── azr-main-dev-01
│       └── values.yaml
├── clusters-aro-hcp
│   └── modelo
│       └── values.yaml
├── devops
│   ├── README.md
│   ├── acm
│   │   ├── 00-clusterset-bindings.yaml
│   │   ├── 01-gitopscluster.yaml
│   │   └── 10-policy-acesso-quay.yaml
│   ├── app
│   │   ├── Dockerfile
│   │   ├── lib.js
│   │   ├── package.json
│   │   ├── server.js
│   │   └── test
│   │       └── app.test.js
│   ├── aro-hcp
│   │   ├── README.md
│   │   ├── aro-hcp.env.example
│   │   ├── criar-cluster.sh -> ../../charts/hcp/aro/files/criar-cluster.sh
│   │   ├── lib-az.sh -> ../../charts/hcp/aro/files/lib-az.sh
│   │   └── prereqs-azure.sh -> ../../charts/hcp/aro/files/prereqs-azure.sh
│   ├── config.env
│   ├── demo
│   │   ├── etapa.sh
│   │   └── etapas
│   │       ├── 00-lib.js
│   │       ├── 01-lib.js
│   │       ├── 02-lib.js
│   │       └── 03-lib.js
│   ├── docs
│   │   ├── guion-demo.md
│   │   └── kpis-devops.md
│   ├── gitops
│   │   ├── argocd
│   │   │   ├── appset-pagamentos-dev.yaml
│   │   │   └── appset-pagamentos-prod.yaml
│   │   ├── chart
│   │   │   ├── Chart.yaml
│   │   │   ├── templates
│   │   │   │   ├── deployment.yaml
│   │   │   │   ├── route.yaml
│   │   │   │   └── service.yaml
│   │   │   └── values.yaml
│   │   ├── values-dev.yaml
│   │   └── values-prod.yaml
│   ├── kpis
│   │   └── coletar-kpis.sh
│   ├── pipeline
│   │   ├── 00-namespace.yaml
│   │   ├── kustomization.yaml
│   │   ├── manual
│   │   │   └── pipelinerun.yaml
│   │   ├── pipeline.yaml
│   │   ├── secrets-modelo.yaml.example
│   │   ├── tasks
│   │   │   ├── generate-short-sha.yaml
│   │   │   ├── npm-test.yaml
│   │   │   └── update-gitops.yaml
│   │   └── triggers
│   │       ├── 10-rbac.yaml
│   │       └── 20-trigger.yaml
│   └── scripts
│       └── preparar.sh
├── docs
│   ├── main
│   │   ├── 00-visao-geral.md
│   │   ├── 01-pre-requisitos.md
│   │   ├── 02-provisionar-cluster.md
│   │   ├── 03-day2-ingress-dns-certs.md
│   │   ├── 04-troubleshooting.md
│   │   ├── 05-estender.md
│   │   ├── 06-identity-provider.md
│   │   ├── 07-replicar.md
│   │   ├── 08-machine-pools.md
│   │   └── scripts
│   │       ├── criar-secrets-day2.sh
│   │       ├── diagnosticar.sh
│   │       ├── limpar-argocd.sh
│   │       ├── preparar-credenciais.sh
│   │       ├── restaurar-ingress-default.sh
│   │       ├── verificar-rbac-acm.sh
│   │       └── verificar-values.sh
│   └── superpowers
│       ├── plans
│       │   ├── 2026-12-16-bootstrap-unico.md
│       │   ├── 2026-12-16-chart-hcp-aro-pendencias.md
│       │   └── 2026-12-16-chart-hcp-aro.md
│       └── specs
│           ├── 2026-12-16-bootstrap-unico-design.md
│           └── 2026-12-16-chart-hcp-aro-design.md
├── gitops-workflow.md
├── imports
│   └── rosaqa
│       └── values.yaml
├── plataforma
│   ├── README.md
│   ├── catalogo
│   │   ├── Chart.yaml
│   │   ├── templates
│   │   │   └── applications.yaml
│   │   └── values.yaml
│   └── operadores
│       ├── acm
│       │   ├── Chart.yaml
│       │   ├── templates
│       │   │   ├── 00-operator.yaml
│       │   │   ├── 10-multiclusterhub.yaml
│       │   │   └── _operator.tpl
│       │   └── values.yaml
│       ├── acs
│       │   ├── Chart.yaml
│       │   ├── templates
│       │   │   ├── 00-operator.yaml
│       │   │   ├── 10-central.yaml
│       │   │   ├── 20-securedcluster.yaml
│       │   │   ├── 30-registro-securedcluster.yaml
│       │   │   └── _operator.tpl
│       │   └── values.yaml
│       ├── eso
│       │   ├── Chart.yaml
│       │   ├── README.md
│       │   ├── templates
│       │   │   ├── 00-operator.yaml
│       │   │   ├── 10-externalsecretsconfig.yaml
│       │   │   ├── 20-clustersecretstore-azure-kv.yaml
│       │   │   └── _operator.tpl
│       │   └── values.yaml
│       ├── gitops
│       │   ├── Chart.yaml
│       │   ├── templates
│       │   │   ├── 00-operator.yaml
│       │   │   └── _operator.tpl
│       │   └── values.yaml
│       ├── pipelines
│       │   ├── Chart.yaml
│       │   ├── templates
│       │   │   ├── 00-operator.yaml
│       │   │   └── _operator.tpl
│       │   └── values.yaml
│       └── quay
│           ├── Chart.yaml
│           ├── templates
│           │   ├── 00-operator.yaml
│           │   ├── 10-quayregistry.yaml
│           │   └── _operator.tpl
│           └── values.yaml
├── policies
│   ├── enforce-gitops-labels.yaml
│   └── pci-compliance-policy.yaml
├── seguranca
│   ├── README.md
│   ├── acm
│   │   ├── policy-acs-cobertura.yaml
│   │   └── policy-compliance-pci.yaml
│   ├── acs
│   │   ├── policies
│   │   │   ├── 10-cve-corrigivel-bloqueada.yaml
│   │   │   ├── 20-tag-latest-proibida.yaml
│   │   │   ├── 30-container-privilegiado.yaml
│   │   │   ├── 40-exec-em-pod-pci.yaml
│   │   │   ├── 50-ferramenta-de-rede-em-runtime.yaml
│   │   │   └── minimas
│   │   │       ├── README.md
│   │   │       ├── argocd
│   │   │       │   ├── 00-rbac.yaml
│   │   │       │   └── 10-application.yaml
│   │   │       ├── demo
│   │   │       │   ├── 00-namespace.yaml
│   │   │       │   └── deploy
│   │   │       │       ├── 01-ok.yaml
│   │   │       │       ├── 02-privilegiado.yaml
│   │   │       │       ├── 03-segredo-env.yaml
│   │   │       │       ├── 04-host-network.yaml
│   │   │       │       ├── 05-latest.yaml
│   │   │       │       ├── 06-escalation.yaml
│   │   │       │       └── 07-break-glass.yaml
│   │   │       ├── docs
│   │   │       │   └── guia-demonstracao.md
│   │   │       ├── kpis
│   │   │       │   ├── README.md
│   │   │       │   └── acs-baseline-kpis.sh
│   │   │       ├── politicas
│   │   │       │   ├── base
│   │   │       │   │   ├── bm-b1a-fixable-severity-critical.yaml
│   │   │       │   │   ├── bm-b1b-fixable-severity-at-least-important.yaml
│   │   │       │   │   ├── bm-b2-log4shell.yaml
│   │   │       │   │   ├── bm-b3-spring4shell-e-spring-cloud-function.yaml
│   │   │       │   │   ├── bm-b4-latest-tag.yaml
│   │   │       │   │   ├── bm-b5-registry-nao-aprovado.yaml
│   │   │       │   │   ├── bm-b7-imagem-com-mais-de-90-dias.yaml
│   │   │       │   │   ├── bm-b8a-red-hat-package-manager-in-image.yaml
│   │   │       │   │   ├── bm-b8b-ubuntu-package-manager-in-image.yaml
│   │   │       │   │   ├── bm-b8c-alpine-package-manager-in-image.yaml
│   │   │       │   │   ├── bm-b8d-curl-in-image.yaml
│   │   │       │   │   ├── bm-b9-labels-obrigatorios-na-imagem.yaml
│   │   │       │   │   ├── bm-d1-privileged-container.yaml
│   │   │       │   │   ├── bm-d10-token-da-service-account-montado.yaml
│   │   │       │   │   ├── bm-d11-sem-networkpolicy-de-ingress.yaml
│   │   │       │   │   ├── bm-d2-privilege-escalation-permitida.yaml
│   │   │       │   │   ├── bm-d3a-host-network.yaml
│   │   │       │   │   ├── bm-d3b-host-pid.yaml
│   │   │       │   │   ├── bm-d3c-host-ipc.yaml
│   │   │       │   │   ├── bm-d4a-diretorios-sensiveis-do-host-montados.yaml
│   │   │       │   │   ├── bm-d4b-socket-do-runtime-montado.yaml
│   │   │       │   │   ├── bm-d5-segredo-em-variavel-de-ambiente.yaml
│   │   │       │   │   ├── bm-d6a-cap-sys-admin-adicionada.yaml
│   │   │       │   │   ├── bm-d6b-drop-all-capabilities.yaml
│   │   │       │   │   ├── bm-d7-container-rodando-como-root.yaml
│   │   │       │   │   ├── bm-d8-root-filesystem-gravavel.yaml
│   │   │       │   │   ├── bm-d9-sem-cpu-request-ou-memory-limit.yaml
│   │   │       │   │   ├── bm-r1-shell-iniciado-por-aplicacao-java.yaml
│   │   │       │   │   ├── bm-r2-mineracao-de-criptomoeda.yaml
│   │   │       │   │   ├── bm-r3a-netcat.yaml
│   │   │       │   │   ├── bm-r3b-nmap.yaml
│   │   │       │   │   ├── bm-r3c-copia-remota-de-arquivos.yaml
│   │   │       │   │   ├── bm-r4a-processo-mirando-o-kubelet.yaml
│   │   │       │   │   ├── bm-r4b-iptables.yaml
│   │   │       │   │   ├── bm-r5a-execucao-de-gerenciador-de-pacotes-red-hat.yaml
│   │   │       │   │   ├── bm-r5b-execucao-de-gerenciador-de-pacotes-ubuntu.yaml
│   │   │       │   │   ├── bm-r5c-execucao-de-gerenciador-de-pacotes-alpine.yaml
│   │   │       │   │   ├── bm-r6a-exec-em-pod.yaml
│   │   │       │   │   ├── bm-r6b-port-forward-para-pod.yaml
│   │   │       │   │   ├── bm-r7a-secret-do-kubeadmin-acessado.yaml
│   │   │       │   │   ├── bm-r7b-secret-do-admin-do-central-acessado.yaml
│   │   │       │   │   ├── bm-r8a-processo-fora-do-baseline.yaml
│   │   │       │   │   ├── bm-r8b-fluxo-de-rede-fora-do-baseline.yaml
│   │   │       │   │   └── kustomization.yaml
│   │   │       │   ├── catalogo.yaml
│   │   │       │   ├── fases
│   │   │       │   │   ├── 1-inform
│   │   │       │   │   │   └── kustomization.yaml
│   │   │       │   │   ├── 2-enforce-build
│   │   │       │   │   │   └── kustomization.yaml
│   │   │       │   │   ├── 3-enforce-deploy
│   │   │       │   │   │   └── kustomization.yaml
│   │   │       │   │   ├── 4-enforce-runtime
│   │   │       │   │   │   └── kustomization.yaml
│   │   │       │   │   └── demo
│   │   │       │   │       └── kustomization.yaml
│   │   │       │   └── opcionais
│   │   │       │       └── bm-b6-imagem-assinada.yaml
│   │   │       └── scripts
│   │   │           ├── desabilitar-originais.sh
│   │   │           └── gerar-politicas.py
│   │   └── rbac
│   │       └── argocd-securitypolicies.yaml
│   ├── demo-apps
│   │   ├── etapa.sh
│   │   ├── etapas
│   │   │   ├── 00-inicial.yaml
│   │   │   ├── 01-cve-log4shell.yaml
│   │   │   ├── 02-tag-latest.yaml
│   │   │   ├── 03-privilegiado.yaml
│   │   │   ├── 04-ferramenta-de-rede.yaml
│   │   │   └── 06-final.yaml
│   │   ├── pagamentos-demo
│   │   │   ├── 00-namespace.yaml
│   │   │   └── 10-deployment.yaml
│   │   └── variacoes
│   │       ├── privilegiado.yaml
│   │       └── tag-latest.yaml
│   ├── docs
│   │   ├── kpis-seguranca.md
│   │   └── roteiro-demo.md
│   ├── kpis
│   │   └── coletar-kpis.sh
│   └── pipeline
│       └── roxctl-check.sh
├── tree.bak
└── workloads
    ├── checkout-frontend-api-appset.yaml
    └── pagamentos-api-appset.yaml

117 directories, 337 files
```
<!-- readme-tree end -->
