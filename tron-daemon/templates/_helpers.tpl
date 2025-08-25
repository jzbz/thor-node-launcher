{{/* vim: set filetype=mustache: */}}
{{/*

Expand the name of the chart.
*/}}
{{- define "tron-daemon.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "tron-daemon.fullname" -}}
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
{{- define "tron-daemon.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Common labels
*/}}
{{- define "tron-daemon.labels" -}}
helm.sh/chart: {{ include "tron-daemon.chart" . }}
{{ include "tron-daemon.selectorLabels" . }}
app.kubernetes.io/version: {{ .Values.image.tag | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{/*
Selector labels
*/}}
{{- define "tron-daemon.selectorLabels" -}}
app.kubernetes.io/name: {{ include "tron-daemon.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{/*
Net
*/}}
{{- define "tron-daemon.net" -}}
{{- default .Values.net .Values.net -}}
{{- end -}}

{{/*
Snapshot
*/}}
{{- define "tron-daemon.snapshot" -}}
{{- if eq (include "tron-daemon.net" .) "stagenet" -}}
    {{ .Values.snapshot.stagenet }}
{{- else if eq (include "tron-daemon.net" .) "mainnet" -}}
    {{ .Values.snapshot.mainnet }}
{{- end -}}
{{- end -}}


{{/*
Fullnode HTTP API Port
*/}}
{{- define "tron-daemon.fullnode_http_api" -}}
{{- if eq (include "tron-daemon.net" .) "mainnet" -}}
    {{ .Values.service.port.mainnet.fullnode_http_api }}
{{- else if eq (include "tron-daemon.net" .) "stagenet" -}}
    {{ .Values.service.port.stagenet.fullnode_http_api }}
{{- else -}}
    {{ .Values.service.port.mainnet.fullnode_http_api }}
{{- end -}}
{{- end -}}

{{/*
Solidity HTTP API Port
*/}}
{{- define "tron-daemon.solidity_http_api" -}}
{{- if eq (include "tron-daemon.net" .) "mainnet" -}}
    {{ .Values.service.port.mainnet.solidity_http_api }}
{{- else if eq (include "tron-daemon.net" .) "stagenet" -}}
    {{ .Values.service.port.stagenet.solidity_http_api }}
{{- else -}}
    {{ .Values.service.port.mainnet.solidity_http_api }}
{{- end -}}
{{- end -}}

{{/*
P2P Port
*/}}
{{- define "tron-daemon.p2p" -}}
{{- if eq (include "tron-daemon.net" .) "mainnet" -}}
    {{ .Values.service.port.mainnet.p2p }}
{{- else if eq (include "tron-daemon.net" .) "stagenet" -}}
    {{ .Values.service.port.stagenet.p2p }}
{{- else -}}
    {{ .Values.service.port.mainnet.p2p }}
{{- end -}}
{{- end -}}

{{/*
Fullnode JSON RPC Port
*/}}
{{- define "tron-daemon.fullnode_json_rpc" -}}
{{- if eq (include "tron-daemon.net" .) "mainnet" -}}
    {{ .Values.service.port.mainnet.fullnode_json_rpc }}
{{- else if eq (include "tron-daemon.net" .) "stagenet" -}}
    {{ .Values.service.port.stagenet.fullnode_json_rpc }}
{{- else -}}
    {{ .Values.service.port.mainnet.fullnode_json_rpc }}
{{- end -}}
{{- end -}}

{{/*
Solidity JSON RPC Port
*/}}
{{- define "tron-daemon.solidity_json_rpc" -}}
{{- if eq (include "tron-daemon.net" .) "mainnet" -}}
    {{ .Values.service.port.mainnet.solidity_json_rpc }}
{{- else if eq (include "tron-daemon.net" .) "stagenet" -}}
    {{ .Values.service.port.stagenet.solidity_json_rpc }}
{{- else -}}
    {{ .Values.service.port.mainnet.solidity_json_rpc }}
{{- end -}}
{{- end -}}

{{/*
gRPC RPC Port
*/}}
{{- define "tron-daemon.grpc_rpc" -}}
{{- if eq (include "tron-daemon.net" .) "mainnet" -}}
    {{ .Values.service.port.mainnet.grpc_rpc }}
{{- else if eq (include "tron-daemon.net" .) "stagenet" -}}
    {{ .Values.service.port.stagenet.grpc_rpc }}
{{- else -}}
    {{ .Values.service.port.mainnet.grpc_rpc }}
{{- end -}}
{{- end -}}
