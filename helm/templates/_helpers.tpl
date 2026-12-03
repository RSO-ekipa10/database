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

{{/* roles.conf, read by the setup Job and the access test: one login role per line,
"role database grant password_key connection_limit". grant is "owner" for a service's role and "connect" for an
extra role. The render fails on a database, role or Secret key that appears twice, on a role named like the
superuser, and when the limits leave fewer than 5 connections of max_connections for the superuser and maintenance. */}}
{{- define "database.rolesConf" -}}
{{- $reserved := 5 -}}
{{- $databases := dict -}}
{{- $roles := dict $.Values.superuser.name "the superuser" -}}
{{- $keys := dict $.Values.superuser.passwordKey "the superuser's" -}}
{{- $sum := 0 -}}
{{- $lines := list "# role database grant password_key connection_limit" -}}
{{- range $.Values.databases -}}
{{- $database := .name -}}
{{- if hasKey $databases $database -}}{{- fail (printf "databases: %s is listed twice" $database) -}}{{- end -}}
{{- $_ := set $databases $database true -}}
{{- $logins := list (dict "name" .role "passwordKey" .passwordKey "connectionLimit" .connectionLimit "grant" "owner") -}}
{{- range .extraRoles -}}
{{- $logins = append $logins (dict "name" .name "passwordKey" .passwordKey "connectionLimit" .connectionLimit "grant" "connect") -}}
{{- end -}}
{{- range $login := $logins -}}
{{- if hasKey $roles $login.name -}}
{{- fail (printf "databases: the role %s of %s is already %s" $login.name $database (get $roles $login.name)) -}}
{{- end -}}
{{- if hasKey $keys $login.passwordKey -}}
{{- fail (printf "databases: the Secret key %s of the role %s is already %s" $login.passwordKey $login.name (get $keys $login.passwordKey)) -}}
{{- end -}}
{{- $_ := set $roles $login.name (printf "a role of %s" $database) -}}
{{- $_ := set $keys $login.passwordKey (printf "the key of %s" $login.name) -}}
{{- $sum = add $sum $login.connectionLimit -}}
{{- $lines = append $lines (printf "%s %s %s %s %d" $login.name $database $login.grant $login.passwordKey (int $login.connectionLimit)) -}}
{{- end -}}
{{- end -}}
{{- $max := atoi (index $.Values.config "max_connections") -}}
{{- if gt (add $sum $reserved) $max -}}
{{- fail (printf "databases: the connection limits add up to %d; with %d kept for the superuser that is more than config.max_connections (%d)" $sum $reserved $max) -}}
{{- end -}}
{{- join "\n" $lines -}}
{{- end -}}

{{/* What the setup Job and the access test share: the server's address, the ConfigMap with the scripts and
roles.conf, the Secret as files readable by group 70, and a writable /tmp as HOME on the read-only root. */}}
{{- define "database.clientEnv" -}}
- name: PGHOST
  value: {{ include "database.name" . | quote }}
- name: PGPORT
  value: {{ .Values.port | quote }}
- name: HOME
  value: /tmp
{{- end -}}

{{- define "database.clientMounts" -}}
- name: setup
  mountPath: /etc/postgres-setup
  readOnly: true
- name: secrets
  mountPath: /run/secrets/database
  readOnly: true
- name: tmp
  mountPath: /tmp
{{- end -}}

{{- define "database.clientVolumes" -}}
- name: setup
  configMap:
    name: {{ include "database.name" . }}-setup
    defaultMode: 0444
- name: secrets
  secret:
    secretName: {{ .Values.existingSecret }}
    defaultMode: 0440
- name: tmp
  emptyDir:
    sizeLimit: 16Mi
{{- end -}}
