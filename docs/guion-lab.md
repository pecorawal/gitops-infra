# Guion del laboratorio — Ciclo completo CI/CD + GitOps en OpenShift

**PUC Chile** · Duración sugerida: **2 h** (45 min de presentación + 75 min de lab)

## Objetivo

Recorrer **de punta a punta** el camino de un cambio de código hasta producción,
sin que ninguna persona ni pipeline ejecute `oc apply` contra un entorno:

```
git push (rama lab)
   └─► webhook GitHub ─► Tekton: clonar → pruebas → buildah → [ACS] → commit en GitOps
                                                                     │
                     Argo CD (hub) ◄────────── values-dev.yaml ◄──────┘
                        │  sincroniza
                        ▼
                  DEV  (hub, ns puc-lab-dev)
                        │  pipeline promocion-prod abre un Pull Request
                        ▼
               revisión humana + MERGE  (values-prod.yaml)
                        │
                        ▼
      Argo CD ─► PROD (cluster gestionado por ACM, ns puc-lab-prod)
```

## Repositorios (multi-repo, no monorepo)

| Repo | Rama | Responsable | Contenido |
|---|---|---|---|
| [pagamentos-api-app-gitops](https://github.com/pecorawal/pagamentos-api-app-gitops/tree/lab) | `lab` | equipo de la API | código, pruebas, Dockerfile, **chart Helm** |
| [checkout-frontend-app-gitops](https://github.com/pecorawal/checkout-frontend-app-gitops/tree/lab) | `lab` | equipo del frontend | código, pruebas, Dockerfile, **chart Helm** |
| [gitops-infra](https://github.com/pecorawal/gitops-infra/tree/lab) | `lab` | plataforma | bootstrap, Argo CD, entornos, **values por entorno**, pipelines |

## Componentes

| Pieza | Dónde | Para qué |
|---|---|---|
| OpenShift Pipelines (Tekton) 1.24 | hub, ns `puc-lab-cicd` | CI: build, pruebas, imagen, commit en GitOps |
| Tekton Triggers | hub, ns `puc-lab-cicd` | webhook de GitHub → PipelineRun |
| Red Hat Quay | hub | registro de imágenes (dev y prod usan la **misma** imagen) |
| OpenShift GitOps (Argo CD) 1.22 | hub, ns `openshift-gitops` | CD: reconcilia Git → clusters |
| Red Hat ACM 5.0 | hub | registra el cluster de prod en Argo CD (`GitOpsCluster`) |
| Red Hat ACS (opcional) | hub | política de seguridad de la imagen en el pipeline |

---

## Parte 0 — Preparación del instructor (antes de la clase, ~30 min)

### 0.0 Operadores del hub

GitOps, Pipelines, ACM y Quay vienen del chart `hub-platform` de la rama `devops` (ver README, *Requisitos del hub*).
Verificar: `oc get subscriptions.operators.coreos.com -n openshift-operators` y `oc get tektonconfig config` (READY=True).

### 0.1 Quay: organización y robots

En la consola de Quay del hub (`https://registry-quay-quay-enterprise.apps.aro.cluster.p5ls7.canadacentral.aroapp-hcp.io`):

1. Crear la organización **`puc-lab`**.
2. Crear los repositorios **`pagamentos-api`** y **`checkout-frontend`** (privados).
3. Crear dos *robot accounts*:
   - `puc-lab+tekton` → permiso **Write** en ambos repos (push desde el pipeline).
   - `puc-lab+lectura` → permiso **Read** en ambos repos (pull desde dev y prod).

### 0.2 Token de GitHub

Crear un *fine-grained token* con acceso solo a `pecorawal/gitops-infra`:
**Contents: Read and write** y **Pull requests: Read and write**.

### 0.3 Bootstrap de GitOps en el hub (una sola vez)

```bash
git clone -b lab https://github.com/pecorawal/gitops-infra.git && cd gitops-infra
oc apply -k bootstrap/
```

Esto crea: namespaces `puc-lab-cicd` y `puc-lab-dev`, el AppProject `puc-lab`,
el `GitOpsCluster` de ACM y la Application raíz `puc-lab-root` (App of Apps).
Desde aquí, **todo lo demás sale de Git**.

```bash
# usar el nombre completo: "applications" a secas resuelve al CRD de Application de ACM
oc get applications.argoproj.io -n openshift-gitops | grep -E 'puc-lab|-dev|-prod'
```

Esperado: `puc-lab-root` y `puc-lab-cicd` *Synced/Healthy*; `pagamentos-api-dev` y `checkout-frontend-dev`
*Synced/Progressing* con `ImagePullBackOff` (tag `sin-build`) hasta el primer build.

### 0.4 Secrets (fuera de Git) y webhooks

```bash
./scripts/crear-secrets.sh hub       # pide los valores sin eco y crea los Secrets
# (solo el token de GitHub: ./scripts/crear-secrets.sh git)
./scripts/crear-secrets.sh webhook   # registra el webhook en los 2 repos de apps (gh CLI)
```

> Los Secrets **nunca** están en Git. `secrets-plantillas/` solo documenta su forma con placeholders.
> No se usa External Secrets Operator: los Secrets se **montan** como workspaces de Tekton
> y como volumen en el pod.

### 0.5 Primer build (deja dev funcionando antes de la clase)

```bash
oc create -n puc-lab-cicd -f https://raw.githubusercontent.com/pecorawal/pagamentos-api-app-gitops/lab/ci/pipelinerun-manual.yaml
oc create -n puc-lab-cicd -f https://raw.githubusercontent.com/pecorawal/checkout-frontend-app-gitops/lab/ci/pipelinerun-manual.yaml
tkn pipelinerun list -n puc-lab-cicd
```

Al terminar, cada pipeline deja un commit `dev: <app> -> <sha>` en `gitops-infra@lab`
y Argo CD despliega en `puc-lab-dev`.

```bash
oc get route checkout-frontend -n puc-lab-dev -o jsonpath='https://{.spec.host}{"\n"}'
```

---

## Parte 1 — Recorrido de los repositorios (10 min)

Mostrar en GitHub:

1. **Repo de aplicación** (`pagamentos-api@lab`): `server.js`, `test/`, `Dockerfile`, `chart/`.
   *El chart es de la aplicación* — lo versiona el mismo equipo que escribe el código.
2. **Repo GitOps** (`gitops-infra@lab`):
   - `entornos/dev/config.yaml` → a qué cluster/namespace va dev y qué versión del chart usa.
   - `values/pagamentos-api/values-dev.yaml` → la **tag de imagen** que corre en dev.
   - `argocd/appset-aplicaciones.yaml` → matriz *entornos × aplicaciones*, Application **multi-source**
     (chart desde el repo de la app + `$values` desde el repo GitOps).
3. Preguntar a los alumnos: *“¿Dónde está la verdad sobre lo que corre en producción?”* → en un archivo de Git.

## Parte 2 — Pipeline de CI (15 min)

En la consola de OpenShift: **Pipelines → puc-lab-cicd → ci-nodejs-gitops**.

| Task | Qué hace | Punto a destacar |
|---|---|---|
| `clonar` | task oficial `git-clone` (cluster resolver) | no copiamos tasks: las reutilizamos |
| `version` | tag = SHA corto del commit | imagen **inmutable** y trazable al commit |
| `pruebas` | `npm test` | si falla, no hay imagen |
| `construir-imagen` | `buildah` → Quay | sin daemon Docker, sin privilegios de root en el nodo |
| `escaneo-acs` | `roxctl image check` (opcional, `ACS_ENABLED=true`) | *shift-left* de seguridad |
| `actualizar-gitops` | `git-cli`: commit en `values-dev.yaml` | **el pipeline no despliega**: escribe en Git |

Mostrar los Secrets montados: `git-credenciales` (workspace `basic-auth`) y `quay-robot` (workspace `dockerconfig`).

## Parte 3 — Primer cambio de código, de punta a punta (15 min)

```bash
git clone -b lab https://github.com/pecorawal/pagamentos-api-app-gitops.git && cd pagamentos-api-app-gitops
sed -i "s/Pago procesado con éxito/Pago aprobado - ¡Hola PUC Chile!/" server.js
git commit -am "feat: mensaje para PUC" && git push origin lab
```

Observar en vivo:

1. **GitHub → Settings → Webhooks**: entrega `200`.
2. **Pipelines**: nuevo PipelineRun `pagamentos-api-ci-xxxxx` (`tkn pipelinerun logs -f --last -n puc-lab-cicd`).
3. **GitHub `gitops-infra@lab`**: commit del bot `dev: pagamentos-api -> <sha>`.
4. **Argo CD**: `pagamentos-api-dev` pasa a *OutOfSync → Syncing → Synced/Healthy* (≈3 min por polling; refrescar para acelerar).
5. **Navegador**: el frontend en dev muestra el nuevo mensaje y la **versión** `<sha>`.

## Parte 4 — Calidad: un cambio que rompe las pruebas (5 min)

```bash
sed -i "s/estado: 'Aprobado'/estado: 'Rechazado'/" server.js
git commit -am "bug: estado incorrecto" && git push origin lab
```

El pipeline falla en `pruebas` → no hay imagen → no hay commit en GitOps → **dev no cambia**.
Revertir: `git revert --no-edit HEAD && git push origin lab`.

## Parte 5 — Secret montado y rotación en caliente (10 min)

```bash
oc exec -n puc-lab-dev deploy/pagamentos-api -- ls -l /etc/pagamentos/credenciales
./scripts/crear-secrets.sh rotar puc-lab-dev
```

Refrescar el frontend durante ~1 min: la **huella** de la credencial cambia **sin reiniciar el pod**
(`oc get pods -n puc-lab-dev` → mismos pods, mismos `RESTARTS`). Discutir: variable de entorno vs volumen,
por qué la app nunca imprime el valor, y que el chart solo referencia el Secret por nombre.

## Parte 6 — Drift y self-heal (5 min)

```bash
oc scale deploy/checkout-frontend -n puc-lab-dev --replicas=5
oc get deploy checkout-frontend -n puc-lab-dev -w
```

Argo CD detecta la diferencia con Git y vuelve a 1 réplica (`selfHeal: true`).
*“El cluster no se administra a mano: se administra el repositorio.”*

## Parte 7 — Producción con ACM (20 min)

### 7.1 Incorporar el cluster de producción (instructor)

```bash
oc get managedclusters                                   # el cluster nuevo ya importado en ACM
oc label managedcluster prod puc-lab/entorno=prod
oc get secret -n openshift-gitops -l apps.open-cluster-management.io/acm-cluster=true
```

El `GitOpsCluster` crea el Secret de cluster en Argo CD. Luego, en `gitops-infra@lab`:

```bash
sed -i 's/prod/nombre-real/' entornos/prod/config.yaml.pendiente
git mv entornos/prod/config.yaml.pendiente entornos/prod/config.yaml
git commit -m "prod: habilitar entorno" && git push origin lab
./scripts/crear-secrets.sh prod <contexto-oc-prod>   # quay-pull + credencial de prod
```

El ApplicationSet genera `pagamentos-api-prod` y `checkout-frontend-prod` **sin tocar el ApplicationSet**:
agregar un entorno = agregar un archivo. Quedan *Degraded* con tag `sin-promocion` (esperado).

### 7.2 Promoción por Pull Request

```bash
for app in pagamentos-api checkout-frontend; do
  tkn pipeline start promocion-prod -n puc-lab-cicd -p APP_NAME=$app --use-param-defaults \
    -w name=source,emptyDir= -w name=git-credenciales,secret=git-credenciales --showlog
done
```

En GitHub aparecen dos PRs `prod: promover <app> a <sha>`. Revisar el diff (una línea: la tag),
aprobar y hacer **merge**. Argo CD sincroniza el cluster de prod.

```bash
oc --context <contexto-oc-prod> get pods,route -n puc-lab-prod
```

El frontend de prod (barra **verde**) muestra **la misma versión** que pasó por dev: misma imagen, mismo digest.
Notar también: prod usa el chart en el tag **`v1.1.0`** (fijo) y 2 réplicas + PodDisruptionBudget.

## Parte 8 — Rollback (5 min)

```bash
git revert --no-edit -m 1 <commit-del-merge> && git push origin lab
# -m 1 para merge commit; sin -m 1 si el PR se hizo con squash
```

Argo CD vuelve prod a la versión anterior. El historial de Git **es** el historial de despliegues (auditoría).

---

## Limpieza

```bash
oc delete application puc-lab-root -n openshift-gitops          # cascada: apps de dev/prod y CI
oc delete -k bootstrap/
oc label managedcluster prod puc-lab/entorno-
```

## Problemas frecuentes

| Síntoma | Causa probable | Solución |
|---|---|---|
| App de dev `Degraded`, `ImagePullBackOff` con tag `sin-build` | todavía no corrió el pipeline | Parte 0.5 |
| `ImagePullBackOff` con tag real | falta `quay-pull` o el robot no tiene Read | `crear-secrets.sh hub` / permisos del robot |
| `construir-imagen` → `unauthorized` | robot sin Write o secret `quay-robot` incorrecto | revisar robot `puc-lab+tekton` |
| `actualizar-gitops` → `403` / `Authentication failed` | token sin *Contents: write* | regenerar token, `crear-secrets.sh hub` |
| Webhook en GitHub con `202` pero sin PipelineRun | push a otra rama o filtro CEL | solo la rama `lab` dispara |
| Webhook con error de firma | secreto distinto en GitHub y en el cluster | volver a correr `crear-secrets.sh webhook` |
| Apps de prod no aparecen | falta la etiqueta `puc-lab/entorno=prod` o `config.yaml` | Parte 7.1 |
| `promocion-prod` → “No hay build en dev” | values-dev todavía en `sin-build` | correr primero el CI |
