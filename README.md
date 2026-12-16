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
├── argocd
│   ├── 00-rbac-acm.yaml
│   ├── provision-standalone.yaml
│   ├── root-apps.yaml
│   ├── root-clusters.yaml
│   └── root-main.yaml
├── bootstrap
│   ├── 00-namespaces.yaml
│   ├── 01-gitops-cluster.yaml
│   ├── 02-appset-main.yaml
│   ├── 03-cluster-set-bindings.yaml
│   ├── 04-placements-por-clusterset.yaml
│   ├── 05-acm-credentials-store.yaml
│   ├── app-set-import.yaml
│   ├── channel.yaml
│   ├── cluster-set-binding.yaml
│   ├── cluster-set.yaml
│   └── main-placement.yaml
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
├── docs
│   └── main
│       ├── 00-visao-geral.md
│       ├── 01-pre-requisitos.md
│       ├── 02-provisionar-cluster.md
│       ├── 03-day2-ingress-dns-certs.md
│       ├── 04-troubleshooting.md
│       ├── 05-estender.md
│       ├── 06-identity-provider.md
│       ├── 07-replicar.md
│       ├── 08-machine-pools.md
│       └── scripts
│           ├── criar-secrets-day2.sh
│           ├── diagnosticar.sh
│           ├── limpar-argocd.sh
│           ├── preparar-credenciais.sh
│           ├── restaurar-ingress-default.sh
│           ├── verificar-rbac-acm.sh
│           └── verificar-values.sh
├── gitops-workflow.md
├── imports
│   └── rosaqa
│       └── values.yaml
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
│   │   │   └── 50-ferramenta-de-rede-em-runtime.yaml
│   │   └── rbac
│   │       └── argocd-securitypolicies.yaml
│   ├── argocd
│   │   ├── app-acs-policies.yaml
│   │   └── app-pagamentos-demo.yaml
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

50 directories, 145 files
```
<!-- readme-tree end -->
