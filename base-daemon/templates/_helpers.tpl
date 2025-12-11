{{/* vim: set filetype=mustache: */}}

{{/*
Expand the name of the chart.
*/}}
{{- define "base-daemon.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "base-daemon.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "base-daemon.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "base-daemon.labels" -}}
helm.sh/chart: {{ include "base-daemon.chart" . }}
{{ include "base-daemon.selectorLabels" . }}
app.kubernetes.io/version: {{ .Values.image.tag | default .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "base-daemon.selectorLabels" -}}
app.kubernetes.io/name: {{ include "base-daemon.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
L1 & Engine Configuration
*/}}
{{- define "base-daemon.env" -}}
- name: BASE_NODE_L1_ETH_RPC
  value: {{ .Values.l1Rpc }}
- name: BASE_NODE_L1_BEACON
  value: {{ .Values.l1Beacon }}
- name: BASE_NODE_L1_TRUST_RPC
  value: {{ .Values.l1TrustRpc | quote }}
- name: BASE_NODE_L2_ENGINE_AUTH_RAW
  value: {{ .Values.engineAuthRaw | quote }}
{{- end }}
