{{/* vim: set filetype=mustache: */}}
{{/*
Expand the name of the chart.
*/}}
{{- define "gateway.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "gateway.fullname" -}}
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
{{- define "gateway.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Common labels
*/}}
{{- define "gateway.labels" -}}
helm.sh/chart: {{ include "gateway.chart" . }}
{{ include "gateway.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{/*
Selector labels
*/}}
{{- define "gateway.selectorLabels" -}}
app.kubernetes.io/name: {{ include "gateway.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{/*
Create the name of the service account to use
*/}}
{{- define "gateway.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
    {{ default (include "gateway.fullname" .) .Values.serviceAccount.name }}
{{- else -}}
    {{ default "default" .Values.serviceAccount.name }}
{{- end -}}
{{- end -}}

{{/*
Net
*/}}
{{- define "gateway.net" -}}
{{- default .Values.net .Values.global.net -}}
{{- end -}}

{{/*
RPC Port
*/}}
{{- define "gateway.rpc" -}}
{{- if eq (include "gateway.net" .) "mainnet" -}}
    {{ .Values.service.port.mainnet.rpc}}
{{- else if eq (include "gateway.net" .) "stagenet" -}}
    {{ .Values.service.port.stagenet.rpc}}
{{- else if eq (include "gateway.net" .) "chainnet" -}}
    {{ .Values.service.port.chainnet.rpc}}
{{- else -}}
    {{ .Values.service.port.mainnet.rpc}}
{{- end -}}
{{- end -}}

{{/*
GRPC Port
*/}}
{{- define "gateway.grpc" -}}
{{- if eq (include "gateway.net" .) "mainnet" -}}
    {{ .Values.service.port.mainnet.grpc}}
{{- else if eq (include "gateway.net" .) "stagenet" -}}
    {{ .Values.service.port.stagenet.grpc}}
{{- else if eq (include "gateway.net" .) "chainnet" -}}
    {{ .Values.service.port.chainnet.grpc}}
{{- else -}}
    {{ .Values.service.port.mainnet.grpc}}
{{- end -}}
{{- end -}}

{{/*
P2P Port
*/}}
{{- define "gateway.p2p" -}}
{{- if eq (include "gateway.net" .) "mainnet" -}}
    {{ .Values.service.port.mainnet.p2p}}
{{- else if eq (include "gateway.net" .) "stagenet" -}}
    {{ .Values.service.port.stagenet.p2p}}
{{- else if eq (include "gateway.net" .) "chainnet" -}}
    {{ .Values.service.port.chainnet.p2p}}
{{- else -}}
    {{ .Values.service.port.mainnet.p2p}}
{{- end -}}
{{- end -}}

{{/*
Effective fine-grained limit toggles.

Each returns "true" when the control is ON and "" (empty, falsy) when OFF, so
callers test them with `if (include "gateway.rpc.rateLimited" .)`. Do NOT compare
the result to a boolean — a non-empty string such as "false" reads as truthy.

Resolution is via `hasKey`, NOT sprig `default`: `default` treats an explicit
`false` as unset, which would silently ignore e.g. `rpc.rateLimited: false`.

Each fine knob inherits its coarse switch when unset: rpc.* inherit rpc.limited,
bifrost.* inherit bifrost.limited. Both coarse switches gate BOTH axes (surface
and rate), so `limited: false` fully opens that server; the fine knobs let you
change one axis alone.
*/}}
{{- define "gateway.rpc.rateLimited" -}}
{{- $v := .Values.rpc.limited -}}
{{- if hasKey .Values.rpc "rateLimited" -}}{{- $v = .Values.rpc.rateLimited -}}{{- end -}}
{{- if $v -}}true{{- end -}}
{{- end -}}

{{- define "gateway.rpc.apiLimited" -}}
{{- $v := .Values.rpc.limited -}}
{{- if hasKey .Values.rpc "apiLimited" -}}{{- $v = .Values.rpc.apiLimited -}}{{- end -}}
{{- if $v -}}true{{- end -}}
{{- end -}}

{{- define "gateway.bifrost.rateLimited" -}}
{{- $v := .Values.bifrost.limited -}}
{{- if hasKey .Values.bifrost "rateLimited" -}}{{- $v = .Values.bifrost.rateLimited -}}{{- end -}}
{{- if $v -}}true{{- end -}}
{{- end -}}

{{- define "gateway.bifrost.apiLimited" -}}
{{- $v := .Values.bifrost.limited -}}
{{- if hasKey .Values.bifrost "apiLimited" -}}{{- $v = .Values.bifrost.apiLimited -}}{{- end -}}
{{- if $v -}}true{{- end -}}
{{- end -}}
