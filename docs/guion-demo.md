# Guion de la demo — Red Hat GitOps (45 min + 15 min de preguntas)

**Mensaje central:** el desarrollador solo hace commit; la plataforma prueba, construye, publica y
despliega, y todo cambio queda en Git.

| Bloque | Tiempo | Diapositivas |
|---|---|---|
| Apertura y agenda | 0:00 – 2:00 | 1–2 |
| Metodología: multirepo, flujo, repos, Helm, ACM | 2:00 – 13:30 | 3–8 |
| Plataforma: secretos, pipeline, promoción | 13:30 – 18:00 | 9–11 |
| **Demo en vivo** | **18:00 – 43:00** | 12 |
| Cierre | 43:00 – 45:00 | 13–14 |
| Preguntas | 45:00 – 60:00 | 14 |

> La versión larga, para que los alumnos repitan el lab paso a paso, está en [`guion-lab.md`](guion-lab.md).

---

## Antes de la presentación (D-1, checklist)

Toda la preparación está en la **Parte 0** de `guion-lab.md`. Para la demo, verificar:

- [ ] `crear-secrets.sh hub` y `crear-secrets.sh webhook` ejecutados; webhook con entrega `200` en GitHub.
- [ ] Primer build hecho: `pagamentos-api-dev` y `checkout-frontend-dev` **Synced/Healthy**.
- [ ] Cluster de prod etiquetado con `puc-lab/entorno=prod`, `entornos/prod/config.yaml` activo y
      `crear-secrets.sh prod <ctx>` ejecutado; apps de prod generadas (con tag `sin-promocion`).
- [ ] Clon local de `pagamentos-api-app-gitops` en la rama `lab`, terminal con letra grande.
- [ ] Pestañas abiertas: GitHub (3 repos), consola OpenShift → Pipelines, Argo CD, frontend dev y prod.

```bash
oc get applications.argoproj.io -n openshift-gitops      # "applications" a secas es el CRD de ACM
oc get route checkout-frontend -n puc-lab-dev -o jsonpath='https://{.spec.host}{"\n"}'
```

### Reset de `pagamentos-api` en prod (entre ensayos)

```bash
sed -i -E 's|^([[:space:]]+tag:).*|\1 "sin-promocion"|' values/pagamentos-api/values-prod.yaml
git commit -am "prod: retirar pagamentos-api (reset demo)" && git push origin lab
git push origin --delete promocion/pagamentos-api-<tag>      # si quedó la rama del ensayo
oc --context <prod> delete deploy pagamentos-api -n puc-lab-prod   # Argo CD lo recrea sin los pods viejos
```

Por qué borrar el Deployment: con una tag inexistente, el rolling update mantiene los pods
anteriores en el aire (protección normal). Recreado desde Git, queda solo la versión sin imagen
y el frontend de prod vuelve a mostrar *Error de conexión*.

---

## Demo (25 min)

### 1 · Recorrido: repos y ApplicationSet (3 min)

- `pagamentos-api@lab`: `server.js`, `test/`, `Dockerfile`, `chart/`.
- `gitops-infra@lab`: `values/pagamentos-api/values-dev.yaml` (la tag) y `argocd/appset-aplicaciones.yaml`.
- Argo CD: las Applications `<app>-dev` y `<app>-prod` generadas por el ApplicationSet.

### 2 · Commit → pipeline → dev (8 min)

```bash
cd pagamentos-api-app-gitops && git pull
sed -i "s/Pago procesado con éxito/Pago aprobado - ¡Hola PUC Chile!/" server.js
git commit -am "feat: mensaje para PUC" && git push origin lab
```

Seguir el pipeline (elegir una opción):

- **Consola (recomendado para la audiencia):** [consola del hub](https://console-openshift-console.apps.aro.cluster.p5ls7.canadacentral.aroapp-hcp.io) →
  **Pipelines → Pipelines**, proyecto `puc-lab-cicd` → pestaña **PipelineRuns** → abrir el run nuevo
  `pagamentos-api-ci-…`. Se ve el grafo de tasks; clic en cada task para ver el log en vivo.
- **Terminal:** `tkn pipelinerun logs -f --last -n puc-lab-cicd`

Mostrar en orden: PipelineRun → imagen nueva en Quay → commit del bot
`dev: pagamentos-api -> <sha>` en `gitops-infra` → Argo CD sincroniza (forzar *Refresh*) →
el frontend de dev (barra azul) muestra el mensaje y la versión `<sha>`.

> Sugerencia: dos pestañas lado a lado, *PipelineRuns* en la consola y `pagamentos-api-dev` en Argo CD,
> para que se vea el paso de CI a CD sin comandos.

> **Plan B** (si el webhook no llega):
> `oc create -n puc-lab-cicd -f https://raw.githubusercontent.com/pecorawal/pagamentos-api-app-gitops/lab/ci/pipelinerun-manual.yaml`
> (o en la consola: pestaña **PipelineRuns** → menú ⋮ del run `pagamentos-api-ci-manual-…` → **Rerun**; construye la punta de `lab`).

### 3 · Prueba rota: nada se despliega (3 min, opcional si falta tiempo)

```bash
sed -i "s/estado: 'Aprobado'/estado: 'Rechazado'/" server.js
git commit -am "bug: estado incorrecto" && git push origin lab
```

El pipeline falla en `pruebas`: no hay imagen, no hay commit en GitOps, dev no cambia.
Revertir sin esperar: `git revert --no-edit HEAD && git push origin lab`.

### 4 · Rotación del Secret sin reinicio (3 min)

```bash
oc get pods -n puc-lab-dev                       # anotar RESTARTS
./scripts/crear-secrets.sh rotar puc-lab-dev     # ingresar un valor nuevo (sin eco)
```

Refrescar el frontend durante ~1 min: la **huella** cambia y los pods son los mismos.

### 5 · Drift y self-heal (2 min)

```bash
oc scale deploy/checkout-frontend -n puc-lab-dev --replicas=5
oc get deploy checkout-frontend -n puc-lab-dev -w
```

Argo CD vuelve a 1 réplica: *el cluster no se administra a mano, se administra el repositorio*.

### 6 · Promoción a prod por PR (4 min)

Antes de empezar: el frontend de prod (barra verde) muestra *Error de conexión*, porque
`pagamentos-api` todavía no fue promovida (`checkout-frontend` ya se promovió en la preparación).

Iniciar la promoción (elegir una opción):

- **Consola:** **Pipelines → Pipelines** → `promocion-prod-pagamentos-api` → **Actions → Start** → **Start**
  (sin completar nada: la app ya viene fijada y la credencial se monta del Secret). Seguir el run en el grafo; el log de `abrir-pull-request` muestra el link del PR.
- **Terminal:**
  ```bash
  tkn pipeline start promocion-prod-pagamentos-api -n puc-lab-cicd --use-param-defaults --showlog
  ```

Abrir el PR en `gitops-infra`: el diff es **una línea** (la tag). Merge (*Create a merge commit*) →
Argo CD sincroniza el cluster de prod → el frontend de prod pasa a mostrar el pago aprobado con
**la misma versión** de la API que dev.

### 7 · Rollback con git revert (2 min)

```bash
git -C gitops-infra pull && git -C gitops-infra revert --no-edit -m 1 <commit-del-merge> && git -C gitops-infra push origin lab
```

`-m 1` aplica a PR con *merge commit*; si el PR se hizo con *squash*, quitar `-m 1`.
Prod vuelve a la versión anterior. El historial de Git **es** el historial de despliegues.

---

## Después de la demo

Cierre (diapositivas 13–14) y preguntas. Si alguien pregunta por gestión externa de secretos o por
seguridad de la imagen en el pipeline, se tratan como próximos pasos (fuera del alcance de hoy).
