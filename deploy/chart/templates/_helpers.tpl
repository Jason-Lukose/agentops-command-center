{{- define "agentops.selector" -}}
app.kubernetes.io/name: agentops
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{- define "agentops.labels" -}}
{{ include "agentops.selector" . }}
app.kubernetes.io/version: {{ .root.Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
helm.sh/chart: {{ .root.Chart.Name }}-{{ .root.Chart.Version }}
{{- end }}

{{- define "agentops.image" -}}
{{- $i := index .root.Values.images .component -}}
{{- if $i.digest -}}
{{ $i.repository }}@{{ $i.digest }}
{{- else -}}
{{ $i.repository }}:{{ $i.tag | default .root.Chart.AppVersion }}
{{- end -}}
{{- end }}

{{/* Settings shared by every pod. uid and gid are numbers so that Kubernetes can verify them. */}}
{{- define "agentops.podSecurity" -}}
automountServiceAccountToken: false
{{- with .root.Values.images.pullSecrets }}
imagePullSecrets:
  {{- range . }}
  - name: {{ . }}
  {{- end }}
{{- end }}
securityContext:
  runAsNonRoot: true
  runAsUser: {{ .uid }}
  runAsGroup: {{ .gid }}
  fsGroup: {{ .gid }}
  fsGroupChangePolicy: OnRootMismatch
  seccompProfile: { type: RuntimeDefault }
{{- end }}

{{- define "agentops.containerSecurity" -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities: { drop: [ALL] }
{{- end }}

{{- define "agentops.secretEnv" -}}
- name: {{ .name }}
  valueFrom:
    secretKeyRef: { name: {{ .root.Values.existingSecret }}, key: {{ .key }} }
{{- end }}

{{/* $(NAME) is filled in by Kubernetes from the variable above it, so no password is ever rendered. */}}
{{- define "agentops.databaseEnv" -}}
{{- if .Values.postgresql.enabled }}
{{ include "agentops.secretEnv" (dict "root" . "name" "POSTGRES_PASSWORD" "key" "postgres-password") }}
- name: DATABASE_URL
  value: postgresql://agentops:$(POSTGRES_PASSWORD)@{{ .Release.Name }}-postgresql:5432/agentops
{{- else }}
{{ include "agentops.secretEnv" (dict "root" . "name" "DATABASE_URL" "key" "database-url") }}
{{- end }}
{{- end }}

{{- define "agentops.appEnv" -}}
{{ include "agentops.databaseEnv" . }}
{{- if .Values.redis.enabled }}
{{ include "agentops.secretEnv" (dict "root" . "name" "REDIS_PASSWORD" "key" "redis-password") }}
- name: REDIS_URL
  value: redis://:$(REDIS_PASSWORD)@{{ .Release.Name }}-redis:6379
{{- else }}
{{ include "agentops.secretEnv" (dict "root" . "name" "REDIS_URL" "key" "redis-url") }}
{{- end }}
- name: PROVIDER_MODE
  value: {{ .Values.provider.mode }}
{{- if eq .Values.provider.mode "live" }}
- name: LLM_BASE_URL
  value: {{ .Values.provider.baseUrl | quote }}
- name: LLM_MODEL
  value: {{ .Values.provider.model | quote }}
{{ include "agentops.secretEnv" (dict "root" . "name" "LLM_API_KEY" "key" "llm-api-key") }}
{{- end }}
- name: STEP_TIMEOUT_SECONDS
  value: {{ .Values.limits.stepTimeoutSeconds | int | quote }}
- name: LLM_MAX_OUTPUT_TOKENS
  value: {{ .Values.limits.maxOutputTokens | int | quote }}
{{- end }}
