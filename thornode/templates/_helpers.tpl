{{/* vim: set filetype=mustache: */}}
{{/*
Expand the name of the chart.
*/}}
{{- define "thornode.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "thornode.fullname" -}}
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
{{- define "thornode.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Common labels
*/}}
{{- define "thornode.labels" -}}
helm.sh/chart: {{ include "thornode.chart" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/net: {{ include "thornode.net" . }}
app.kubernetes.io/type: {{ .Values.type }}
{{- end -}}

{{/*
Selector labels
*/}}
{{- define "thornode.selectorLabels" -}}
app-name: {{ include "thornode.name" . }}
thornode-name: {{ .Release.Name }}
{{- end -}}

{{/*
Create the name of the service account to use
*/}}
{{- define "thornode.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
    {{ default (include "thornode.fullname" .) .Values.serviceAccount.name }}
{{- else -}}
    {{ default "default" .Values.serviceAccount.name }}
{{- end -}}
{{- end -}}

{{/*
Net
*/}}
{{- define "thornode.net" -}}
{{- default .Values.net .Values.global.net -}}
{{- end -}}

{{/*
Root required for some containers
TODO: Remove this over time
*/}}
{{- define "thornode.rootSecurityContext" -}}
securityContext:
  runAsNonRoot: false
  runAsUser: 0
  runAsGroup: 0
{{- end -}}

{{/*
Version check ENV for cosmos operator
*/}}
{{- define "thornode.versionCheckEnv" -}}
env:
  - name: DATA_DIR
    value: /home/operator/cosmos/.thornode/data
{{- end -}}

{{/*
Busybox image
*/}}
{{- define "thornode.canonicalBusybox" -}}
image: busybox:{{ .Values.global.images.busybox.tag }}@sha256:{{ .Values.global.images.busybox.hash }}
{{- end -}}

{{/*
No-op busybox image
*/}}
{{- define "thornode.noopBusybox" -}}
{{ include "thornode.canonicalBusybox" . }}
command: ['echo', 'no-op']
{{- end -}}

{{/*
RPC Port
*/}}
{{- define "thornode.rpc" -}}
{{- if eq (include "thornode.net" .) "mainnet" -}}
    {{ .Values.service.port.mainnet.rpc}}
{{- else if eq (include "thornode.net" .) "stagenet" -}}
    {{ .Values.service.port.stagenet.rpc}}
{{- else if eq (include "thornode.net" .) "chainnet" -}}
    {{ .Values.service.port.chainnet.rpc}}
{{- else -}}
    {{ .Values.service.port.mainnet.rpc}}
{{- end -}}
{{- end -}}

{{/*
GRPC Port
*/}}
{{- define "thornode.grpc" -}}
{{- if eq (include "thornode.net" .) "mainnet" -}}
    {{ .Values.service.port.mainnet.grpc}}
{{- else if eq (include "thornode.net" .) "stagenet" -}}
    {{ .Values.service.port.stagenet.grpc}}
{{- else if eq (include "thornode.net" .) "chainnet" -}}
    {{ .Values.service.port.chainnet.grpc}}
{{- else -}}
    {{ .Values.service.port.mainnet.grpc}}
{{- end -}}
{{- end -}}

{{/*
Enshrined Bifrost Port
*/}}
{{- define "thornode.ebifrost" -}}
{{- if eq (include "thornode.net" .) "stagenet" -}}
    {{ .Values.service.port.stagenet.ebifrost}}
{{- else if eq (include "thornode.net" .) "chainnet" -}}
    {{ .Values.service.port.chainnet.ebifrost}}
{{- else -}}
    {{ .Values.service.port.mainnet.ebifrost}}
{{- end -}}
{{- end -}}

{{/*
P2P Port
*/}}
{{- define "thornode.p2p" -}}
{{- if eq (include "thornode.net" .) "mainnet" -}}
    {{ .Values.service.port.mainnet.p2p}}
{{- else if eq (include "thornode.net" .) "stagenet" -}}
    {{ .Values.service.port.stagenet.p2p}}
{{- else if eq (include "thornode.net" .) "chainnet" -}}
    {{ .Values.service.port.chainnet.p2p}}
{{- else -}}
    {{ .Values.service.port.mainnet.p2p}}
{{- end -}}
{{- end -}}

{{/*
chain id
*/}}
{{- define "thornode.chainID" -}}
{{- if eq (include "thornode.net" .) "mainnet" -}}
    {{ .Values.chainID.mainnet}}
{{- else if eq (include "thornode.net" .) "stagenet" -}}
    {{ .Values.chainID.stagenet}}
{{- else if eq (include "thornode.net" .) "chainnet" -}}
    {{ .Values.chainID.chainnet}}
{{- else -}}
    {{ .Values.chainID.mainnet}}
{{- end -}}
{{- end -}}

{{/*
BIFROST PARAMS
*/}}

{{- define "bifrost.name" -}}
{{- default "bifrost" .Values.bifrost.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "bifrost.fullname" -}}
{{- if .Values.bifrost.fullnameOverride -}}
{{- .Values.bifrost.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default "bifrost" .Values.bifrost.nameOverride -}}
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
{{- define "bifrost.chart" -}}
{{- printf "%s-%s" "bifrost" .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Common labels
*/}}
{{- define "bifrost.labels" -}}
helm.sh/chart: {{ include "bifrost.chart" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{/*
Selector labels
*/}}
{{- define "bifrost.selectorLabels" -}}
app-name: {{ include "bifrost.name" . }}
thornode-name: {{ .Release.Name }}
{{- end -}}

{{/*
Create the name of the service account to use
*/}}
{{- define "bifrost.serviceAccountName" -}}
{{- if .Values.bifrost.serviceAccount.create -}}
    {{ default (include "bifrost.fullname" .) .Values.bifrost.serviceAccount.name }}
{{- else -}}
    {{ default "default" .Values.bifrost.serviceAccount.name }}
{{- end -}}
{{- end -}}

{{/*
Net
*/}}
{{- define "bifrost.net" -}}
{{- default .Values.bifrost.net .Values.global.net -}}
{{- end -}}

{{/*
Thor daemon
*/}}
{{- define "bifrost.thorDaemon" -}}
{{- if eq (include "bifrost.net" .) "mainnet" -}}
    {{ .Values.bifrost.thorDaemon.mainnet }}
{{- else if eq (include "bifrost.net" .) "stagenet" -}}
    {{ .Values.bifrost.thorDaemon.stagenet }}
{{- else if eq (include "bifrost.net" .) "chainnet" -}}
    {{ .Values.bifrost.thorDaemon.chainnet }}
{{- else -}}
    {{ .Values.bifrost.thorDaemon.mainnet }}
{{- end -}}
{{- end -}}

{{/*
Thor ebifrost
*/}}
{{- define "bifrost.thorEBifrost" -}}
{{- if eq (include "bifrost.net" .) "stagenet" -}}
    {{ .Values.bifrost.thorEBifrost.stagenet }}
{{- else if eq (include "bifrost.net" .) "chainnet" -}}
    {{ .Values.bifrost.thorEBifrost.chainnet }}
{{- else -}}
    {{ .Values.bifrost.thorEBifrost.mainnet }}
{{- end -}}
{{- end -}}

{{/*
Bitcoin
*/}}
{{- define "bifrost.bitcoinDaemon" -}}
{{- if eq (include "bifrost.net" .) "mainnet" -}}
    {{ .Values.bifrost.bitcoinDaemon.mainnet }}
{{- else if eq (include "bifrost.net" .) "stagenet" -}}
    {{ .Values.bifrost.bitcoinDaemon.stagenet }}
{{- else if eq (include "bifrost.net" .) "chainnet" -}}
    {{ .Values.bifrost.bitcoinDaemon.chainnet }}
{{- else -}}
    {{ .Values.bifrost.bitcoinDaemon.mainnet }}
{{- end -}}
{{- end -}}

{{/*
Bitcoin Cash
*/}}
{{- define "bifrost.bitcoinCashDaemon" -}}
{{- if eq (include "bifrost.net" .) "mainnet" -}}
    {{ .Values.bifrost.bitcoinCashDaemon.mainnet }}
{{- else if eq (include "bifrost.net" .) "stagenet" -}}
    {{ .Values.bifrost.bitcoinCashDaemon.stagenet }}
{{- else if eq (include "bifrost.net" .) "chainnet" -}}
    {{ .Values.bifrost.bitcoinCashDaemon.chainnet }}
{{- else -}}
    {{ .Values.bifrost.bitcoinCashDaemon.mainnet }}
{{- end -}}
{{- end -}}

{{/*
Litecoin
*/}}
{{- define "bifrost.litecoinDaemon" -}}
{{- if eq (include "bifrost.net" .) "mainnet" -}}
    {{ .Values.bifrost.litecoinDaemon.mainnet }}
{{- else if eq (include "bifrost.net" .) "stagenet" -}}
    {{ .Values.bifrost.litecoinDaemon.stagenet }}
{{- else if eq (include "bifrost.net" .) "chainnet" -}}
    {{ .Values.bifrost.litecoinDaemon.chainnet }}
{{- else -}}
    {{ .Values.bifrost.litecoinDaemon.mainnet }}
{{- end -}}
{{- end -}}

{{/*
Dogecoin
*/}}
{{- define "bifrost.dogecoinDaemon" -}}
{{- if eq (include "bifrost.net" .) "mainnet" -}}
    {{ .Values.bifrost.dogecoinDaemon.mainnet }}
{{- else if eq (include "bifrost.net" .) "stagenet" -}}
    {{ .Values.bifrost.dogecoinDaemon.stagenet }}
{{- else if eq (include "bifrost.net" .) "chainnet" -}}
    {{ .Values.bifrost.dogecoinDaemon.chainnet }}
{{- else -}}
    {{ .Values.bifrost.dogecoinDaemon.mainnet }}
{{- end -}}
{{- end -}}

{{/*
Gaia
*/}}
{{- define "bifrost.gaiaDaemon" -}}
{{- index (index .Values.bifrost.gaiaDaemon (include "bifrost.net" .)) "rpc" -}}
{{- end -}}
{{- define "bifrost.gaiaDaemonGRPC" -}}
{{- index (index .Values.bifrost.gaiaDaemon (include "bifrost.net" .)) "grpc" -}}
{{- end -}}
{{- define "bifrost.gaiaDaemonGRPCTLS" -}}
{{- index (index .Values.bifrost.gaiaDaemon (include "bifrost.net" .)) "grpcTLS" -}}
{{- end -}}

{{/*
Ethereum
*/}}
{{- define "bifrost.ethereumDaemon" -}}
{{ index .Values.bifrost.ethereumDaemon (include "bifrost.net" .) }}
{{- end -}}

{{/*
Base
*/}}
{{- define "bifrost.baseDaemon" -}}
{{ index .Values.bifrost.baseDaemon (include "bifrost.net" .) }}
{{- end -}}

{{/*
Avalanche
*/}}
{{- define "bifrost.avaxDaemon" -}}
{{ index .Values.bifrost.avaxDaemon (include "bifrost.net" .) }}
{{- end -}}

{{/*
chainID
*/}}
{{- define "bifrost.chainID" -}}
{{- if eq (include "bifrost.net" .) "mainnet" -}}
    {{ .Values.chainID.mainnet }}
{{- else if eq (include "bifrost.net" .) "stagenet" -}}
    {{ .Values.chainID.stagenet }}
{{- else if eq (include "bifrost.net" .) "chainnet" -}}
    {{ .Values.chainID.chainnet }}
{{- else -}}
    {{ .Values.chainID.mainnet }}
{{- end -}}
{{- end -}}
