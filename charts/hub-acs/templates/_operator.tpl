{{- /*
  hub.operator: Namespace + OperatorGroup + Subscription de um operador do OLM.
  Recebe o bloco .Values.operator:
    name             pacote no OperatorHub
    namespace        onde a Subscription vive
    createNamespace  false para namespaces que já existem (openshift-operators)
    operatorGroup    none | own (OwnNamespace) | all (AllNamespaces)
    channel, source, sourceNamespace, installPlanApproval, startingCSV (opcional)
  Waves: namespace -3, operatorgroup -2, subscription -1. Os CRs ficam em >= 0.
*/ -}}
{{- define "hub.operator" -}}
{{- $o := .Values.operator -}}
{{- if $o.createNamespace }}
apiVersion: v1
kind: Namespace
metadata:
  name: {{ $o.namespace }}
  labels:
    openshift.io/cluster-monitoring: "true"
  annotations:
    argocd.argoproj.io/sync-wave: "-3"
---
{{- end }}
{{- if ne $o.operatorGroup "none" }}
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: {{ $o.name }}
  namespace: {{ $o.namespace }}
  annotations:
    argocd.argoproj.io/sync-wave: "-2"
spec:
  {{- if eq $o.operatorGroup "own" }}
  targetNamespaces:
    - {{ $o.namespace }}
  {{- end }}
  upgradeStrategy: Default
---
{{- end }}
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: {{ $o.name }}
  namespace: {{ $o.namespace }}
  annotations:
    argocd.argoproj.io/sync-wave: "-1"
spec:
  name: {{ $o.name }}
  channel: {{ $o.channel }}
  source: {{ $o.source | default "redhat-operators" }}
  sourceNamespace: {{ $o.sourceNamespace | default "openshift-marketplace" }}
  installPlanApproval: {{ $o.installPlanApproval | default "Automatic" }}
  {{- with $o.startingCSV }}
  startingCSV: {{ . }}
  {{- end }}
{{- end }}
