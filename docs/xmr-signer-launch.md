# XMR signer deployment — pre-launch preparation

This chart provisions one signer beside each Bifrost, and Bifrost loads its XMR
chain client by default (`BIFROST_CHAINS_XMR_DISABLED: "false"` in
`thornode/values.yaml`). It sets no mimirs, deploys no cluster, and does not
certify the remaining launch MRs. The XMR scanner stays paused until
`HALTSCANNERXMR` is explicitly `0`.

The default image is the Linux/amd64 image built and published by
[org Serai CI](https://gitlab.com/thorchain/devops/serai/-/pipelines/2922731059)
after [Serai !77](https://gitlab.com/thorchain/devops/serai/-/merge_requests/77)
merged: commit `e3630682d2f94486c888c31bbf2ec0dd679ec987`, tag `e3630682`,
manifest digest
`sha256:70c3b7cdb6dc916815bdbdc9f74d08d6cb4e52f4d9fa5f61948844f319a36065`.
Its OCI revision label is that commit. Against the earlier pin `460abbd5`, it
adds the migration payout, scanner recovery and reorg reobservation fixes.
MR approval and exact-stack acceptance remain required.

## Image and rollout prerequisites

1. Review and land the agreed signer fixes. The pinned candidate is Linux/amd64;
   verify that matches every target node. Future image updates must use the
   repository Dockerfile (`--locked`, `VERSION`, and full `VCS_REF`) and the
   approved publication path.
2. Inspect the published image by digest, not just tag. Verify its OCI revision
   and the signer's authenticated `/v1/monero/info` response match the full source
   commit. Bifrost checks the reported revision's format, not equality with
   `BIFROST_CHAINS_XMR_SIGNER_EXPECTED_COMMIT`; that value is deployment metadata.
   Operators must verify revision equality and enforce the immutable image
   digest. A local Docker image ID is **not** a registry manifest digest.
3. The chart reads the bearer token from Secret `xmr-signer-auth`, key `bearer`.
   On validator and genesis nodes, `make install` and `make update` create it
   with 32 random bytes if it is missing (`scripts/pre-install.sh`) and never
   replace an existing one; fullnodes run no Bifrost and get none. Bifrost
   and the signer share it. Bifrost reads it optionally: without the Secret,
   Bifrost still starts on every chain, but the signer container does not start
   and Bifrost cannot use it. If you deploy another way, create a unique random
   token per validator. Both containers read it only at start, so restart the
   Bifrost pod after creating or changing it. If the signer is healthy but
   Bifrost's XMR calls get HTTP 401, Bifrost started before the Secret existed:
   restart the Bifrost pod. Do not store the token in Helm values, source
   control, shell history, or logs.
4. Set `global.mnemonicSecret` (or `signer.mnemonicSecret`) to the existing node
   identity Secret, whose `mnemonic` key Bifrost also uses. The init container
   copies it only to a memory-backed volume, owned by signer UID 10001, mode 0400.
   Do not generate a second identity or change the mnemonic on an existing PVC.
   The signer mounts this volume read-only at `/run/xmr-signer`, leaving
   `/run/secrets` free for the mount at the ServiceAccount token path. The
   Debian signer image aliases `/var/run` to `/run`; mounting a read-only volume
   over `/run/secrets` prevents the container runtime from creating that mount.
   The signer and its `init-xmr-signer` container do not receive the pod's
   ServiceAccount token. Neither calls the Kubernetes API. The bifrost pod sets
   `automountServiceAccountToken: false`, and an empty volume at
   `/var/run/secrets/kubernetes.io/serviceaccount` in both containers keeps a
   token out even if automount is turned back on. Only `init-external-ip`
   mounts the token, explicitly; the bifrost container has none.

For the `thornode` chart, supply these values. With `thornode-stack`, put the
`bifrost` section under `thornode`; `global` remains at the top level.

```yaml
global:
  mnemonicSecret: YOUR_EXISTING_NODE_IDENTITY_SECRET
bifrost:
  xmrSigner:
    enabled: true
    authSecret: xmr-signer-auth # the default; make install/update create it
```

Do not set `BIFROST_CHAINS_XMR_DISABLED: "true"` in your values, and remove it if
an earlier rollout step had you add it: it overrides the chart default and keeps
Bifrost off XMR, so the node is named absent at every FROST keygen. Bifrost also
needs `BIFROST_CHAINS_XMR_CHAIN_NETWORK`, the Monero network of the daemon at
`BIFROST_CHAINS_XMR_RPC_HOST` (chart default `mainnet`); without it the XMR
client does not load.

Replace the mnemonic Secret name with your node's (`make install` uses
`thornode-mnemonic`). The `thornode` chart keeps the signer disabled by
default. `thornode-stack/mainnet.yaml` enables it, with `thornode.signer.mnemonicSecret:
thornode-mnemonic`, so `make install` and `make update` run it beside Bifrost on
mainnet validator and genesis nodes; a fullnode runs no Bifrost and no signer.
The chart uses `global.mnemonicSecret` when it is set, and
`signer.mnemonicSecret` when it is not. `make install` and `make update` always
set `global.mnemonicSecret=thornode-mnemonic`. The `mainnet.yaml` value names the
Secret only for a direct Helm deploy that does not set `global.mnemonicSecret`.
Enabling it uses the published pin above.

On mainnet, the first `make update` with the signer on changes each validator:

- The Bifrost pod restarts once, with the `init-xmr-signer` init container and
  the `xmr-frost-signer` container.
- The pod requests 1 more CPU and 1Gi more memory (signer limit 4Gi). A node
  without that headroom leaves the Bifrost pod Pending.
- A new 20Gi PVC, `bifrost-xmr-signer`, is created. It uses
  `xmrSigner.persistence.storageClass`, then Bifrost's storage class, then the
  cluster default. With `bifrost.persistence.hostPath` and no default class,
  pre-create a claim and set `xmrSigner.persistence.existingClaim`, or the
  Bifrost pod stays Pending.
- These overrides now fail the render, and must be removed first:
  `thornode.replicaCount` other than 1, `BIFROST_CHAINS_XMR_RPC_HOST` in
  `bifrost.secretEnv`, an XMR RPC URL with credentials, and the legacy daemon
  and signer keys in `bifrost.env` (such as `XMR_HOST`; see
  `thornode/templates/bifrost/_xmr-signer.tpl`). An operator who cannot remove them sets
  `thornode.bifrost.xmrSigner.enabled=false`.
- A validator with `monero-daemon.enabled: false` still gets the default
  `BIFROST_CHAINS_XMR_RPC_HOST`, `http://monero-daemon:18081`, which has no
  Service there. The signer does not connect at startup, so the container
  starts and its probes (`/health`) pass. The signer's own `/ready` endpoint
  fails until a daemon answers. Point
  `thornode.bifrost.env.BIFROST_CHAINS_XMR_RPC_HOST` at a reachable daemon
  before your next `make update`: with XMR on by default, Bifrost otherwise logs
  `failed to load chain` for XMR every minute and the node is not ready for the
  FROST keygen.

Configure the existing Monero daemon
chart/service separately. Set `BIFROST_CHAINS_XMR_RPC_HOST` in `bifrost.env` so
both containers receive the same daemon URL. Supplying that key through
`bifrost.secretEnv` is rejected while the signer is enabled, as are legacy
`XMR_HOST` overrides, to avoid divergent daemon views. This
deployment supports the anonymous in-cluster daemon service, not a URL containing
credentials: the upstream digest-auth constructor requires a reachable daemon
before constructing its client. A credentialed deployment needs a separate
reviewed startup/auth design, not relaxed liveness or signing checks.
The network follows `global.net`/the Bifrost chart network; do not override it in
environment variables. Signer endpoint, authentication, and image revision
metadata are chart-owned while this feature is enabled.

## Before enabling XMR

Render and validate the exact release values, then rehearse on an isolated
validator stack. No Kubernetes cluster rollout was performed during preparation.
Confirm the cosmos-operator preserves the sidecar, init container, mounts, and
probes in the generated Pod, and that the storage class can attach the retained
PVC to the replacement Pod. Defaults request 1 CPU/1 GiB and limit memory to
4 GiB; measure DKG, rescan, and churn peaks before treating those as sufficient.

The signer PVC uses `xmrSigner.persistence.storageClass`, then
`bifrost.persistence.storageClass`, then the cluster default. It is created even
when Bifrost uses `bifrost.persistence.hostPath` or has persistence disabled.
Where no class can provision it, pre-create a claim and set
`xmrSigner.persistence.existingClaim`: a Pending signer PVC leaves the whole
Bifrost pod unschedulable. The signer's init container runs before Bifrost in
the same pod, so its state setup is non-fatal. If it cannot prepare
`/state/signer`, for example where root cannot change ownership (NFS with
`root_squash`) or on a restored claim, it logs a warning and continues. The
signer then refuses to start, and restarts on its own while Bifrost runs: its
container first checks that the data directory is writable, owned by 10001 and
closed to group and other, and it also exits non-zero if it cannot open its
database. A directory already owned by 10001 is left alone.
The seed copy is still fatal; it only fails if the mnemonic Secret is unusable,
which stops Bifrost anyway. Rehearse on the exact storage.

Run the following with the selected namespace and actual Bifrost pod name:

```sh
kubectl -n "$NAMESPACE" exec "$BIFROST_POD" -c xmr-frost-signer -- \
  curl --fail --silent --max-time 5 http://127.0.0.1:8283/health
kubectl -n "$NAMESPACE" exec "$BIFROST_POD" -c xmr-frost-signer -- \
  curl --fail --silent --max-time 5 http://127.0.0.1:8283/ready
```

The listener is loopback-only; no Service or host port exposes it. Kubelet probes
use container-local `curl`. Kubernetes readiness/liveness use `/health`, not
`/ready`: a daemon outage or temporarily keyless registered vault must not remove
the shared Bifrost P2P endpoint or create a restart loop during DKG/recovery.
When the signer is enabled, the Bifrost Service sets
`publishNotReadyAddresses: true`: a signer crash can still make the Pod unready,
but must not withdraw the healthy Bifrost endpoint. This applies to every port
on that Service, including HTTP and metrics; it does not certify process health.
It also gives up Bifrost's own withdrawal: Bifrost has no probes, so with the
signer enabled its endpoint stays published while Bifrost is crashed, starting
or terminating, and signer-on and signer-off nodes route differently.
In the isolated rehearsal, keep Bifrost healthy while forcing signer restarts
and verify new P2P connections through the actual Service/load balancer. Check
the cloud load balancer's health checks as well as Kubernetes EndpointSlices.
Monitor Bifrost health and signer `/ready` separately. After the intended initial
DKG, require all expected
vaults registered and signable, no unknown reconciliation, a synced daemon, and
correct `/v1/monero/info` identity before enabling user deposits/trading.
`ready=true` with zero
registered vaults is only bootstrap readiness, not evidence of a working vault.

Alert on daemon unreachability, missing expected vault/keyshares, unknown
reconciliation, scanner lag, signer restarts, and PVC pressure. Require a complete
deposit → outbound → restart/rebroadcast → churn rehearsal using the exact
Bifrost and signer release candidates. The S08c scanner catch-up and small S20
release candidates must be available; no claim is made about unpushed code.

### Restricted-RPC broadcast acceptance

The mainnet Monero daemon uses `--restricted-rpc`. The signer can receive an
accepted submission while its subsequent transaction lookup still returns no
transaction. If visibility does not arrive within the brief lookup attempts,
the signer returns HTTP 503 and retains the signed transaction and input
ownership. A 503 alone does not prove that the transaction was rejected.

Include these cases in the isolated launch rehearsal with the exact Bifrost and
org-CI signer images, retained volumes, and the daemon's production restricted-RPC
setting:

1. Complete an ordinary outbound through restricted RPC and confirm the exact
   transaction is eventually observed and finalized.
2. Delay only the submitted transaction's lookup responses beyond the signer's
   initial visibility checks, using a controlled test RPC proxy if necessary.
   Confirm the daemon accepted the transaction and the signer returns 503 while
   retaining its signed bytes and reserved/spent input state.
3. Let Bifrost retry. Confirm the transaction hash, transaction bytes, message ID,
   and input set remain identical, with no second FROST ceremony or replacement
   transaction. Compare signed bytes within the test; do not put transaction
   keys, bearer tokens, or the mnemonic in logs.
4. Repeat with Bifrost and signer restarts during the ambiguous interval, using
   the same identity and persistent state. Verify retries still use the original
   transaction and no input becomes available for another outbound.
5. Restore normal lookup responses, or mine the accepted transaction if the
   restricted endpoint hides it until confirmation. Require eventual outbound
   observation/finality and correct vault debit without duplicate payment.
6. Record the image digests, revisions, daemon flags, transaction hash, visibility
   delay, 503/retry counts, and completion time. If exact retry or eventual
   accounting fails, keep XMR activation blocked and investigate with state
   preserved; do not release inputs or start a new signing ceremony to clear it.

## State, backup, and recovery

The signer has a separate persistent volume, never an `emptyDir`. Secret keyshare
material is encrypted by the signer with its mnemonic-derived key; the entire
database is not claimed to be encrypted. Use encrypted storage and encrypted,
access-controlled backups. Helm's `keep` annotation prevents automatic PVC
removal, not deliberate `kubectl delete` or storage-provider loss. The existing
`make backup` and `make full-backup` commands do not include signer state, and
`make destroy` deletes the namespace and, with it, the signer PVC.
`make recycle` gives the node a new identity, so it deletes the signer PVC
and the `xmr-signer-auth` Secret with Bifrost's PVC. It deletes only the
`bifrost-xmr-signer` claim, the name under the stack's default
`bifrost.fullnameOverride: bifrost`. With `xmrSigner.persistence.existingClaim`
or another name override, delete that claim
yourself, or point `existingClaim` at a new, empty claim before you run
`make recycle`.

- Back up the signer PVC and Bifrost's durable scanner/claim state as a coordinated
  pair with both writers quiesced. Keep the identity backup separately protected.
  Retain image digest, source revisions, network, and scanner heights with the
  snapshot. Test restore on an isolated stack with no second signer using the same
  identity; never mount a live sled/LevelDB database in another writer.
- Restore a known-good pair, the same node identity, and compatible pinned images.
  Use `xmrSigner.persistence.existingClaim` for the restored signer volume. The
  directory layout is `signer/`, owned by UID/GID 10001. Do not recursively change
  ownership on unrelated Bifrost storage.
- Do not delete signer state or keyshares to fix a cursor mismatch. Do not use a
  one-sided LevelDB cursor reset, skip-to-tip, or invented rewind command. The
  current launcher has no reviewed paired scanner-reset tool; obtain the matching
  S08c recovery procedure and rehearse it before launch. Preserve durable signed
  payloads/reservations through recovery to prevent duplicate payments.
- For a software regression, halt XMR through the approved operational process,
  preserve both state stores, and use a known-compatible prior image only after
  checking state/API compatibility. Do not roll back to a signer that credits
  unsupported locked/miner deposits. Disabling the sidecar is not an economic halt.

## Local chart checks

```sh
python3 scripts/test-xmr-signer.py  # requires Helm and PyYAML; also run by lint CI
helm lint thornode
```

The tests render real mainnet/stagenet/chainnet charts and check loopback, auth,
image revision metadata, durable/retained PVCs, non-root seed access, bootstrap-safe
probes, Bifrost endpoint publication, a shared daemon URL, disabled defaults, and
rejected conflicting/missing settings. They do
not replace a cosmos-operator deployment or a full-fleet signing rehearsal.
