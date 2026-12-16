# eso — External Secrets Operator for Red Hat OpenShift

Ligado em `plataforma/catalogo/values.yaml` (`operadores.eso.enabled: true`), sobe:

| Objeto | Onde | O que é |
|---|---|---|
| Namespace, OperatorGroup (AllNamespaces) e Subscription | `external-secrets-operator` | o operador |
| `ExternalSecretsConfig` `cluster` | cluster | a instância: controller, webhook e cert-controller em `external-secrets` |
| NetworkPolicy `eso-user-allow-https-egress-provedores` | `external-secrets` | saída 443 do controller (o operador cria deny-all) |

O `ExternalSecretsManager` `cluster` (configuração global) é criado pelo próprio operador.

`SecretStore`, `ClusterSecretStore` e `ExternalSecret` **não** ficam aqui: dependem de
cada cofre e de cada time. Com Azure Key Vault e managed identity, cada namespace usa uma
ServiceAccount anotada com `azure.workload.identity/client-id` e `tenant-id`, e o store usa
`authType: WorkloadIdentity`.

A única exceção é o `ClusterSecretStore` `azure-kv-plataforma` (`clusterSecretStore.azureKv`,
desligado por padrão): o cofre da plataforma dos clusters ARO HCP, restrito aos namespaces com o
label `hcp.gitops/cluster: "true"`. Veja o `values.yaml` e `bootstrap/0-hub/scripts/keyvault-plataforma.sh`.

Validar a renderização:

```bash
helm template eso plataforma/operadores/eso --set catalogo.canal=stable-v1
```
