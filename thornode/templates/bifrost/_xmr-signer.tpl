{{/* A signer is local to one Bifrost identity; never expose it through a Service. */}}
{{- define "bifrost.xmrSigner.validate" -}}
{{- if .Values.bifrost.xmrSigner.enabled -}}
{{- $s := .Values.bifrost.xmrSigner -}}
{{- if not .Values.bifrost.enabled -}}
{{- fail "xmrSigner requires bifrost.enabled" -}}
{{- end -}}
{{- if ne (int .Values.replicaCount) 1 -}}
{{- fail "xmrSigner requires exactly one replica per node identity" -}}
{{- end -}}
{{- if contains "@" (default "" .Values.bifrost.env.BIFROST_CHAINS_XMR_RPC_HOST) -}}
{{- fail "xmrSigner requires an anonymous in-cluster daemon URL; credentialed daemon startup is not supported by this chart" -}}
{{- end -}}
{{- if has "BIFROST_CHAINS_XMR_RPC_HOST" (default (list) .Values.bifrost.secretEnv) -}}
{{- fail "xmrSigner requires BIFROST_CHAINS_XMR_RPC_HOST in bifrost.env so Bifrost and signer use the same daemon; remove the secretEnv override" -}}
{{- end -}}
{{- $_ := required "xmrSigner requires signer.mnemonicSecret or global.mnemonicSecret" (default .Values.signer.mnemonicSecret .Values.global.mnemonicSecret) -}}
{{- $_ := required "xmrSigner.authSecret is required" $s.authSecret -}}
{{- $_ := required "xmrSigner.image.tag is required" $s.image.tag -}}
{{- if not (regexMatch "^sha256:[a-f0-9]{64}$" $s.image.digest) -}}
{{- fail "xmrSigner.image.digest must be an immutable sha256 digest" -}}
{{- end -}}
{{- if not (regexMatch "^[a-f0-9]{40}$" $s.image.revision) -}}
{{- fail "xmrSigner.image.revision must be the full source commit" -}}
{{- end -}}
{{- $managedKeys := list "BIFROST_CHAINS_XMR_SIGNER_ENDPOINT" "BIFROST_CHAINS_XMR_SIGNER_AUTHORIZATION_BEARER" "BIFROST_CHAINS_XMR_SIGNER_USERNAME" "BIFROST_CHAINS_XMR_SIGNER_PASSWORD" "BIFROST_CHAINS_XMR_SIGNER_EXPECTED_NETWORK" "BIFROST_CHAINS_XMR_SIGNER_EXPECTED_COMMIT" -}}
{{- $aliases := list "XMR_SIGNER_ENDPOINT" "XMR_FROST_AUTH_BEARER" "XMR_FROST_AUTH_USERNAME" "XMR_FROST_AUTH_PASSWORD" "XMR_FROST_CHAIN_NETWORK" "XMR_FROST_EXPECTED_COMMIT" "SIGNER_SEED_PHRASE_FILE" "SIGNER_SEED_PHRASE" "XMR_HOST" "XMR_SIGNER_BACKEND" "BIFROST_CHAINS_XMR_SIGNER_BACKEND" -}}
{{- range $key := concat $managedKeys $aliases -}}
{{- if or (hasKey $.Values.bifrost.env $key) (has $key (default (list) $.Values.bifrost.secretEnv)) -}}
{{- fail (printf "xmrSigner owns %s; remove the conflicting env/secretEnv override" $key) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "bifrost.xmrSigner.init" -}}
- name: init-xmr-signer
  image: busybox:{{ .Values.global.images.busybox.tag }}@sha256:{{ .Values.global.images.busybox.hash }}
  command:
    - /bin/sh
    - -ec
    - |
      umask 077
      # State setup must not keep Bifrost from starting. If it fails, the
      # signer container's startup check refuses to run and restarts on its
      # own. Skip the chown when the dir is already the signer's: root may
      # not be allowed to repeat it (NFS root_squash, restored claims).
      if [ "$(stat -c %u:%g /state/signer 2>/dev/null || true)" != "10001:10001" ]; then
        if ! { mkdir -p /state/signer && chown 10001:10001 /state/signer; }; then
          echo "init-xmr-signer: cannot prepare /state/signer; the signer will fail, Bifrost is unaffected" >&2
        fi
      fi
      chmod 0700 /state/signer 2>/dev/null || true
      cp /source/signer-seed-phrase /seed/signer-seed-phrase
      chown 10001:10001 /seed/signer-seed-phrase
      chmod 0400 /seed/signer-seed-phrase
  securityContext:
    runAsUser: 0
    runAsNonRoot: false
    allowPrivilegeEscalation: false
    readOnlyRootFilesystem: true
    capabilities:
      drop: [ALL]
      add: [CHOWN, FOWNER, DAC_OVERRIDE]
  volumeMounts:
    - name: signer-seed-phrase
      mountPath: /source
      readOnly: true
    - name: xmr-signer-seed
      mountPath: /seed
    - name: xmr-signer-state
      mountPath: /state
    # No ServiceAccount token here either; see the signer container.
    - name: xmr-signer-no-api-token
      mountPath: /var/run/secrets/kubernetes.io/serviceaccount
      readOnly: true
{{- end -}}

{{- define "bifrost.xmrSigner.env" -}}
- name: BIFROST_CHAINS_XMR_SIGNER_ENDPOINT
  value: http://127.0.0.1:8283
- name: BIFROST_CHAINS_XMR_SIGNER_EXPECTED_NETWORK
  value: {{ include "bifrost.net" . | quote }}
- name: BIFROST_CHAINS_XMR_SIGNER_EXPECTED_COMMIT
  value: {{ .Values.bifrost.xmrSigner.image.revision | quote }}
# Optional here so a missing Secret can't stop Bifrost on every chain; the
# signer keeps it required. Both read it only at start.
- name: BIFROST_CHAINS_XMR_SIGNER_AUTHORIZATION_BEARER
  valueFrom:
    secretKeyRef:
      name: {{ .Values.bifrost.xmrSigner.authSecret | quote }}
      key: bearer
      optional: true
{{- end -}}

{{- define "bifrost.xmrSigner.container" -}}
- name: xmr-frost-signer
  image: {{ printf "%s:%s@%s" .Values.bifrost.xmrSigner.image.repository .Values.bifrost.xmrSigner.image.tag .Values.bifrost.xmrSigner.image.digest | quote }}
  imagePullPolicy: IfNotPresent
  # The init container's state setup is non-fatal, so a volume that refuses
  # the ownership or mode change stops the signer here instead of Bifrost.
  command:
    - /bin/sh
    - -ec
    - |
      d=/var/lib/xmr-frost
      owner=$(stat -c %u "$d")
      mode=$(stat -c %a "$d")
      if [ "$owner" != 10001 ] || [ ! -w "$d" ] || [ $((0$mode & 077)) -ne 0 ]; then
        echo "xmr-frost-signer: refusing to start: $d must be writable, owned by 10001 and closed to group and other (owner=$owner mode=$mode)" >&2
        exit 1
      fi
      exec /usr/local/bin/xmr-frost-signer
  securityContext:
    runAsNonRoot: true
    runAsUser: 10001
    runAsGroup: 10001
    readOnlyRootFilesystem: true
    allowPrivilegeEscalation: false
    capabilities:
      drop: [ALL]
  env:
    - name: XMR_FROST_LISTEN_ADDR
      value: 127.0.0.1:8283
    - name: XMR_FROST_DAEMON_URL
      value: {{ required "BIFROST_CHAINS_XMR_RPC_HOST is required" .Values.bifrost.env.BIFROST_CHAINS_XMR_RPC_HOST | quote }}
    - name: XMR_FROST_CHAIN_NETWORK
      value: {{ include "bifrost.net" . | quote }}
    - name: XMR_FROST_DATA_DIR
      value: /var/lib/xmr-frost
    - name: SIGNER_SEED_PHRASE_FILE
      value: /run/xmr-signer/signer-seed-phrase
    - name: XMR_FROST_AUTH_BEARER
      valueFrom:
        secretKeyRef:
          name: {{ .Values.bifrost.xmrSigner.authSecret | quote }}
          key: bearer
    - name: XMR_SIM_HELPER_ENABLED
      value: "false"
  volumeMounts:
    - name: xmr-signer-state
      mountPath: /var/lib/xmr-frost
      subPath: signer
    - name: xmr-signer-seed
      mountPath: /run/xmr-signer
      readOnly: true
    # The signer never calls the Kubernetes API, so it gets no token. A mount at
    # the token path stops ServiceAccount admission injecting the pod's token
    # into this container only.
    - name: xmr-signer-no-api-token
      mountPath: /var/run/secrets/kubernetes.io/serviceaccount
      readOnly: true
  # Kubelet cannot HTTP-probe a loopback-only listener from outside the pod.
  # /ready is an activation/monitoring gate, not pod routing or restart policy:
  # daemon outages/key recovery must not remove Bifrost's P2P endpoint.
  startupProbe:
    exec:
      command: [curl, --fail, --silent, --max-time, "2", http://127.0.0.1:8283/health]
    timeoutSeconds: 3
    periodSeconds: 5
    failureThreshold: 60
  livenessProbe:
    exec:
      command: [curl, --fail, --silent, --max-time, "2", http://127.0.0.1:8283/health]
    timeoutSeconds: 3
    periodSeconds: 20
    failureThreshold: 6
  readinessProbe:
    exec:
      command: [curl, --fail, --silent, --max-time, "2", http://127.0.0.1:8283/health]
    timeoutSeconds: 3
    periodSeconds: 10
  resources:
    {{- toYaml .Values.bifrost.xmrSigner.resources | nindent 4 }}
{{- end -}}

{{- define "bifrost.xmrSigner.volumes" -}}
- name: xmr-signer-state
  persistentVolumeClaim:
    claimName: {{ default (printf "%s-xmr-signer" (include "bifrost.fullname" .)) .Values.bifrost.xmrSigner.persistence.existingClaim }}
- name: xmr-signer-seed
  emptyDir:
    medium: Memory
    sizeLimit: 1Mi
- name: xmr-signer-no-api-token
  emptyDir:
    medium: Memory
    sizeLimit: 1Ki
{{- end -}}
