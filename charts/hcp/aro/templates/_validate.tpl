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
{{- if not .Values.aroHcp.kms.enabled -}}
{{- fail "aroHcp.kms.enabled=false nao e aceito: o KMS e sempre obrigatorio no ARO HCP." -}}
{{- end -}}
{{- $pend := include "aro.pendentes" (dict "v" .Values "p" "" "acc" (list)) | fromJsonArray -}}
{{- if $pend -}}
{{- fail (printf "\n\nCluster %q: valor(es) ainda por preencher no values.yaml:\n  - %s\n" .Values.clusterName (join "\n  - " (sortAlpha (mustUniq $pend)))) -}}
{{- end -}}
{{- end -}}
