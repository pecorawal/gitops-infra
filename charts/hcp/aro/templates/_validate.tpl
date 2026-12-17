{{/*
  Coleta, recursivamente, os caminhos do values cujo valor e <MAIUSCULAS> ou
  PLACEHOLDER. Uso: include "aro.pendentes" (dict "v" .Values.x "p" "x" "acc" $lista)
  Devolve JSON com a lista.
*/}}
{{- define "aro.pendentes" -}}
{{- $acc := .acc -}}
{{- if kindIs "map" .v -}}
  {{- range $k, $x := .v -}}
    {{- $acc = include "aro.pendentes" (dict "v" $x "p" (printf "%s.%s" $.p $k) "acc" $acc) | fromJsonArray -}}
  {{- end -}}
{{- else if kindIs "slice" .v -}}
  {{- range $i, $x := .v -}}
    {{- $acc = include "aro.pendentes" (dict "v" $x "p" (printf "%s[%d]" $.p $i) "acc" $acc) | fromJsonArray -}}
  {{- end -}}
{{- else if kindIs "string" .v -}}
  {{- if or (regexMatch "<[A-Z_]{2,}>" .v) (contains "PLACEHOLDER" .v) -}}
    {{- $acc = append $acc $.p -}}
  {{- end -}}
{{- end -}}
{{- toJson $acc -}}
{{- end -}}

{{/* Falha o render quando falta o essencial, sobra placeholder ou o KMS esta desligado. */}}
{{- define "aro.validate" -}}
{{- if not .Values.clusterName -}}
{{- fail "clusterName vazio: o values.yaml do cluster nao foi carregado ou nao define clusterName." -}}
{{- end -}}
{{- if not .Values.azure.credentials -}}
{{- fail "azure.credentials vazio: informe o apelido do segredo sp-<apelido> no Key Vault da plataforma." -}}
{{- end -}}
{{- /* Placeholders primeiro: quem preenche o modelo vê a lista completa antes de qualquer outra regra. */ -}}
{{- $pend := include "aro.pendentes" (dict "v" .Values "p" "" "acc" (list)) | fromJsonArray -}}
{{- if $pend -}}
{{- fail (printf "\n\nCluster %q: valor(es) ainda por preencher no values.yaml:\n  - %s\n" .Values.clusterName (join "\n  - " (sortAlpha (mustUniq $pend)))) -}}
{{- end -}}
{{- /* expectedClusterName vem do ApplicationSet (nome do diretório em clusters-aro-hcp/). */ -}}
{{- if and .Values.expectedClusterName (ne (toString .Values.expectedClusterName) (toString .Values.clusterName)) -}}
{{- fail (printf "clusterName %q diferente do diretorio clusters-aro-hcp/%s (expectedClusterName): use clusterName: %s ou renomeie o diretorio." (toString .Values.clusterName) (toString .Values.expectedClusterName) (toString .Values.expectedClusterName)) -}}
{{- end -}}
{{- if not .Values.aroHcp.kms.enabled -}}
{{- fail "aroHcp.kms.enabled=false nao e aceito: o KMS e sempre obrigatorio no ARO HCP." -}}
{{- end -}}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" .Values.clusterName) -}}
{{- fail (printf "clusterName %q invalido: use um label DNS-1123 (minusculas, numeros e hifen; comeca e termina com alfanumerico)." .Values.clusterName) -}}
{{- end -}}
{{- /* Todo valor que vai para o aro-hcp.env (lido com source) so aceita caracteres seguros. */ -}}
{{- $a := .Values.aroHcp -}}
{{- $env := dict
  "aroHcp.location" $a.location "aroHcp.resourceGroup" $a.resourceGroup
  "aroHcp.vnet.name" $a.vnet.name "aroHcp.vnet.cidr" $a.vnet.cidr
  "aroHcp.subnets.workers.name" $a.subnets.workers.name "aroHcp.subnets.workers.cidr" $a.subnets.workers.cidr
  "aroHcp.subnets.integration.name" $a.subnets.integration.name "aroHcp.subnets.integration.cidr" $a.subnets.integration.cidr
  "aroHcp.nsg" $a.nsg "aroHcp.kms.enabled" $a.kms.enabled
  "aroHcp.kms.keyVaultName" $a.kms.keyVaultName "aroHcp.kms.keyName" $a.kms.keyName
  "aroHcp.version" $a.version "aroHcp.channelGroup" $a.channelGroup
  "aroHcp.nodePool.name" $a.nodePool.name "aroHcp.nodePool.version" $a.nodePool.version
  "aroHcp.nodePool.vmSize" $a.nodePool.vmSize "aroHcp.nodePool.replicas" $a.nodePool.replicas -}}
{{- range $campo, $valor := $env -}}
{{- if not (regexMatch "^[A-Za-z0-9._/:@-]*$" (toString $valor)) -}}
{{- fail (printf "%s com caracteres invalidos (%q): so letras, numeros e . _ / : @ - sao aceitos, pois o valor entra no aro-hcp.env." $campo (toString $valor)) -}}
{{- end -}}
{{- end -}}
{{- /* entraId vai para o Job por env (não pelo aro-hcp.env), mas o script confia nesses formatos. */ -}}
{{- $e := .Values.entraId -}}
{{- if $e.enabled -}}
{{- range $i, $u := ($e.admins | default list) -}}
{{- if not (regexMatch "^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$" (toString $u)) -}}
{{- fail (printf "entraId.admins[%d] %q invalido: use o UPN (preferred_username), ex.: fulano@empresa.com." $i (toString $u)) -}}
{{- end -}}
{{- end -}}
{{- if not (regexMatch "^[1-9][0-9]?y$" (toString $e.secretValidity)) -}}
{{- fail (printf "entraId.secretValidity %q invalido: use anos inteiros, ex.: 1y." (toString $e.secretValidity)) -}}
{{- end -}}
{{- $porta := toString $e.callbackPort -}}
{{- if or (not (regexMatch "^[0-9]{1,5}$" $porta)) (lt (atoi $porta) 1) (gt (atoi $porta) 65535) -}}
{{- fail (printf "entraId.callbackPort %q invalido: porta de 1 a 65535." $porta) -}}
{{- end -}}
{{- if not (regexMatch "^[A-Za-z0-9-]{3,24}$" (toString $.Values.azure.platformKeyVault)) -}}
{{- fail (printf "azure.platformKeyVault %q invalido: nome de Key Vault (3 a 24 letras, numeros e hifen)." (toString $.Values.azure.platformKeyVault)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
