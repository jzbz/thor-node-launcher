# RSA-2048 break (unconfirmed): node operator readiness

**Status: rumor, unconfirmed.** No paper, no evidence, no named source. The steps
below are worth doing either way.

Run `make rsa-check` first. It is read-only. It lists every RSA key under 3072 bits
that your kubectl context, your kubeconfig credentials, the TLS Secrets in your
cluster and your local SSH keys rely on. `make rsa-check` fails (make exits 2)
unless the audit is clean. Run `./scripts/rsa-check.sh` directly for its own exit
status: 0 clean, 1 RSA below 3072 bits found, 2 `openssl` is missing, 3 nothing
found but some checks could not run (lines marked `skip`). With `timeout`
(coreutils) installed, an unreachable API server costs at most about 30 seconds
per network check.

## What is not affected

| Component                                   | Crypto                        | Why it is safe                          |
| ------------------------------------------- | ----------------------------- | --------------------------------------- |
| THORNode validator and node keys            | secp256k1, ed25519            | Elliptic curves, not RSA                |
| CometBFT p2p (SecretConnection)             | X25519 + ed25519              | Elliptic curves                         |
| Bifrost libp2p identity and transport       | secp256k1, Noise/X25519       | Elliptic curves                         |
| Sealed pull tokens (`pullkey`)              | secp256k1 ECIES + AES-256-GCM | Elliptic curves                         |
| `make relay` attachments                    | age (X25519)                  | Elliptic curves                         |
| Execution/consensus engine auth (`jwt.hex`) | HMAC-SHA256                   | Symmetric                               |
| Keyring files at rest, encrypted disks      | AES / scrypt                  | Symmetric                               |
| Image pulls in the charts                   | pinned `@sha256` digests      | A forged TLS cert cannot swap the image |
| pullkey binary, helm installer              | pinned SHA-256                | Checksums, not signatures               |

## What is affected

### 1. Kubernetes API server and kubeconfig

Kubeadm and most managed providers (EKS, GKE, AKS, DOKS) issue RSA-2048 cluster
CAs. An attacker who can forge that CA can impersonate the API server to
`kubectl`. Every node-launcher command goes through `kubectl`, so they would
capture your mnemonic (`make mnemonic`) and password, or answer with false data.
k3s and RKE2 issue their cluster CAs and API server certificates with ECDSA P-256
by default. This covers the default TLS certificates only. The audit does
not inspect service-account token signing keys.

- Managed clusters: you usually cannot change the CA. Make the API endpoint
  private, or IP-allowlist it (EKS `publicAccessCidrs`, GKE authorized networks,
  DOKS firewall). Use exec-plugin auth (short-lived tokens), not a long-lived
  client certificate.
- Self-managed (kubeadm 1.31+): set `encryptionAlgorithm: ECDSA-P256` in the
  `ClusterConfiguration`, then rotate the CA and every certificate. This
  recreates the cluster PKI, so plan it as a maintenance window. Back up first
  (`make full-backup`, `make mnemonic`).
- Rotate kubeconfigs and service account tokens if you think traffic to the
  API server was ever recorded behind RSA key exchange (TLS 1.2 without ECDHE).

### 2. SSH to your nodes and bastions

- Replace RSA user keys: `ssh-keygen -t ed25519`, add the new public key to
  `authorized_keys` on every server, and log in with it in a second session.
  Only then remove every `ssh-rsa` line from `authorized_keys`.
- In `sshd_config`, remove `HostKey /etc/ssh/ssh_host_rsa_key`. Set
  `HostKeyAlgorithms ssh-ed25519` and `PubkeyAcceptedAlgorithms ssh-ed25519`
  (add `sk-ssh-ed25519@openssh.com` for hardware keys). Restart sshd, and keep
  your current session open until you have tested a fresh login.
- Update `known_hosts` to the ed25519 host keys.

### 3. TLS on endpoints you expose

The node-launcher charts publish RPC/API through the gateway as plain TCP. TLS
only applies if you have enabled an `ingress`. For each ingress you enable, add
the cert-manager annotation shown in every chart's `values.yaml`:

```yaml
ingress:
  annotations:
    cert-manager.io/cluster-issuer: letsencrypt-production
    cert-manager.io/private-key-algorithm: ECDSA # P-256 instead of RSA-2048
```

Prefer TLS 1.3 (always forward secret). On ingress-nginx, set
`ssl-protocols: "TLSv1.3"` in its ConfigMap, or `"TLSv1.2 TLSv1.3"` with ECDHE-only
ciphers. Do the same for Grafana, Prometheus or anything else you expose.
Better still, do not expose monitoring at all: use `kubectl port-forward`.

### 4. Downloads and signatures

The WebPKI (Let's Encrypt R10/R11 and most other intermediates) and many
release signing keys are RSA-2048. HTTPS alone, or a GPG signature alone, could
then be forged. node-launcher now relies on pinned checksums:

- The charts deploy images only by `@sha256` digest.
- Midgard's genesis file is checked only if you set `genesis.sha256` in its
  values. It is empty by default, so set it: otherwise HTTPS alone vouches for it.
- The `ci/images/*` builds of bitcoin, litecoin, dogecoin, bitcoin-cash, gaia,
  bsc and tron pin the SHA-256 of the release archives they download, as well as
  checking signatures where upstream signs. The rest of those builds is not
  pinned that way yet: base images are pulled by tag (only `pullkey` pins its
  base by digest), apt/apk packages by version, and some sources by git commit.
  Litecoin's glibc packages are signed with an RSA-2048 key
  (`sgerrand.rsa.pub`). That key is now vendored and the packages are pinned by
  checksum. **When you bump an image's `version`, update its
  `*_SHA256`.** Take the value from the upstream checksum file, and check it
  against a second source.
- Verify node-launcher itself by git commit hash, not by a signed tag alone.

### 5. Secrets to rotate

Rotate anything that was ever sent over a channel without forward secrecy, or
encrypted to an RSA key: legacy TLS 1.2 RSA key exchange, PGP/RSA email, RSA
`age`/`sops` recipients. That covers cloud API keys, RPC provider URLs that
carry an API key, PagerDuty/Snitch tokens, and registry tokens. **Never send a
mnemonic this way.** If you ever did, treat the node as compromised: leave,
churn out, and use a new node.

## Checklist

- [ ] `make rsa-check` is clean, or every flagged item is understood
- [ ] Kubernetes API endpoint is private or IP-allowlisted
- [ ] SSH: ed25519 user and host keys only, `ssh-rsa` removed from `authorized_keys`
- [ ] Every enabled ingress uses an ECDSA certificate and TLS 1.3
- [ ] Monitoring UIs are not public
- [ ] Midgard `genesis.sha256` is set
- [ ] Secrets sent without forward secrecy are rotated
