# Plantillas de Secrets (NO se sincronizan con Argo CD)

Estos archivos documentan **la forma** de cada Secret del lab. Contienen solo
*placeholders* (`<...>`): **nunca** commitear valores reales.

La forma recomendada de crearlos es `scripts/crear-secrets.sh`, que pide los
valores en la terminal (sin eco) y los aplica directo al cluster, sin escribir
nada a disco ni a Git.

| Secret | Namespace | Montado en | Uso |
|---|---|---|---|
| `git-credenciales` | `puc-lab-cicd` | workspace `basic-auth` de git-clone / git-cli | clonar y hacer push al repo GitOps, abrir PR |
| `quay-robot` | `puc-lab-cicd` | workspace `dockerconfig` de buildah | push de la imagen a Quay |
| `github-webhook-secret` | `puc-lab-cicd` | interceptor `github` del EventListener | validar la firma HMAC del webhook |
| `acs-api-token` (opcional) | `puc-lab-cicd` | workspace `acs-token` | `roxctl image check` |
| `quay-pull` | `puc-lab-dev` / `puc-lab-prod` | `imagePullSecrets` del Deployment | descargar la imagen |
| `pagamentos-api-credenciales` | `puc-lab-dev` / `puc-lab-prod` | volumen en `/etc/pagamentos/credenciales` | credencial de la app |
