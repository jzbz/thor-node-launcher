{{/* vim: set filetype=mustache: */}}
{{/*

Expand the name of the chart.
*/}}
{{- define "gaia-daemon.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "gaia-daemon.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "gaia-daemon.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Common labels
*/}}
{{- define "gaia-daemon.labels" -}}
helm.sh/chart: {{ include "gaia-daemon.chart" . }}
{{ include "gaia-daemon.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{/*
Selector labels
*/}}
{{- define "gaia-daemon.selectorLabels" -}}
app.kubernetes.io/name: {{ include "gaia-daemon.name" . }}
{{- end -}}

{{/*
Images for the containers cosmos-operator injects into the pod. The operator
binary hardcodes ghcr.io/strangelove-ventures for them, an org since renamed
to amygdala-labs; the old registry path no longer serves pulls, so a pod that
has to pull fresh cannot start (see thornode.cosmosOperatorImage in the
thornode chart). Keep in sync with cosmos-operator/values.yaml.
*/}}
{{- define "gaia-daemon.cosmosOperatorImage" -}}
ghcr.io/amygdala-labs/cosmos-operator:{{ .Values.global.images.cosmosOperator.tag }}@sha256:{{ .Values.global.images.cosmosOperator.hash }}
{{- end -}}

{{- define "gaia-daemon.infraToolkitImage" -}}
ghcr.io/amygdala-labs/infra-toolkit:{{ .Values.global.images.infraToolkit.tag }}@sha256:{{ .Values.global.images.infraToolkit.hash }}
{{- end -}}
