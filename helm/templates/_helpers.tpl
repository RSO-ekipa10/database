{{/* Name of the server's objects: the StatefulSet and the client Service (the schema pins "postgres"). */}}
{{- define "database.name" -}}
{{- .Values.serviceName -}}
{{- end -}}

{{/* The image, always by digest. */}}
{{- define "database.image" -}}
{{- printf "%s:%s@%s" .Values.image.repository .Values.image.tag .Values.image.digest -}}
{{- end -}}

{{/* Labels of every object and Pod of the chart. app.kubernetes.io/name stays "postgres": the egress rules of markets,
trading and market-data select the database Pods by app.kubernetes.io/name: postgres. */}}
{{- define "database.labels" -}}
app.kubernetes.io/name: {{ include "database.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: chance
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}

{{/* Labels that select the server Pod only. */}}
{{- define "database.serverSelectorLabels" -}}
app.kubernetes.io/name: {{ include "database.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: server
{{- end -}}

{{/* Pod security: the alpine image's postgres user (uid and gid 70), no service account token and no Service
environment variables (a Service called postgres would put POSTGRES_PORT and friends into the environment of the
image's entrypoint). */}}
{{- define "database.podSecurity" -}}
automountServiceAccountToken: false
enableServiceLinks: false
securityContext:
  runAsNonRoot: true
  runAsUser: 70
  runAsGroup: 70
  fsGroup: 70
  fsGroupChangePolicy: OnRootMismatch
  seccompProfile:
    type: RuntimeDefault
{{- end -}}

{{- define "database.containerSecurity" -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: ["ALL"]
{{- end -}}
