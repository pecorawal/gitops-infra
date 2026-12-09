# gitops-infra — rama `lab` · Lab PUC Chile: ciclo completo CI/CD + GitOps

Repositorio **GitOps de plataforma** del laboratorio. Contiene el estado deseado
de los entornos y la plataforma de CI; el código y los charts de las
aplicaciones viven en sus propios repositorios (multi-repo):

- [pagamentos-api-app-gitops@lab](https://github.com/pecorawal/pagamentos-api-app-gitops/tree/lab)
- [checkout-frontend-app-gitops@lab](https://github.com/pecorawal/checkout-frontend-app-gitops/tree/lab)

👉 **Demo de 45 min:** [docs/guion-demo.md](docs/guion-demo.md) (ES) · [docs/roteiro-demo.md](docs/roteiro-demo.md) (PT) — **Lab completo:** [docs/guion-lab.md](docs/guion-lab.md)

```
bootstrap/            se aplica UNA vez (oc apply -k bootstrap/): namespaces, AppProject,
                      GitOpsCluster de ACM y la Application raíz (App of Apps)
argocd/               lo que crea la raíz: Application de CI + ApplicationSet de aplicaciones
cicd/                 Tekton: pipeline de CI, pipeline de promoción, webhook (Triggers) y RBAC
entornos/<env>/       config.yaml = a qué cluster/namespace va el entorno y qué versión del chart
values/<app>/         values-<env>.yaml = tag de imagen, réplicas, recursos por entorno
secrets-plantillas/   forma de los Secrets, SOLO placeholders (no se sincroniza)
scripts/              crear-secrets.sh: crea Secrets en el cluster sin pasar por Git
```

## Reglas del juego

1. **Nadie** hace `oc apply` contra dev o prod: se hace commit y Argo CD reconcilia.
2. El pipeline de CI **no despliega**: construye la imagen y hace commit en `values/<app>/values-dev.yaml`.
3. Producción cambia **solo por Pull Request** a `values/<app>/values-prod.yaml`.
4. Los Secrets **no** están en Git: se crean con `scripts/crear-secrets.sh` y se **montan** (workspaces de Tekton / volumen del pod).
5. Siempre que sea posible, el despliegue es un **chart Helm** (Application multi-source: chart del repo de la app + values de este repo).

## Entornos

| Entorno | Cluster | Namespace | Chart | Cómo cambia |
|---|---|---|---|---|
| dev | hub (`in-cluster`) | `puc-lab-dev` | rama `lab` | commit automático del pipeline |
| prod | cluster gestionado por ACM (`puc-lab/entorno=prod`) | `puc-lab-prod` | tag `v1.1.0` | Pull Request + merge |

> `entornos/prod/config.yaml.pendiente` se activa cuando el cluster de producción esté importado en ACM (ver guion, Parte 7).
