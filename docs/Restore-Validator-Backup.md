# Restore Validator Backup

The `make backup` and `make restore` commands are used to backup and restore to the same namespace. If intending to restore a backup into a new node namespace, the following steps should be followed to migrate secrets and ensure the new node keyring is consistent.

**Nodes with the XMR signer enabled:** `make backup` and `make full-backup` do not include the signer's state volume (the `-xmr-signer` PVC, or the claim set in `bifrost.xmrSigner.persistence.existingClaim`), and `make destroy` deletes the namespace, which deletes that PVC regardless of its `helm.sh/resource-policy: keep` annotation. Do not follow this procedure on such a node until the signer state has a coordinated backup and a verified restore; see [State, backup, and recovery](xmr-signer-launch.md#state-backup-and-recovery).

1. Create backups of the original node.

```bash
NAME=node1 TYPE=validator NET=mainnet SERVICE=thornode make backup
NAME=node1 TYPE=validator NET=mainnet SERVICE=bifrost make backup
NAME=node1 TYPE=validator NET=mainnet make mnemonic > mnemonic.txt
NAME=node1 TYPE=validator NET=mainnet make password > password.txt
# check the mnemonic and password file contents for correctness
```

2. Destroy the original node.

```bash
NAME=node1 TYPE=validator NET=mainnet make destroy
```

3. Install the new node - enter the saved mnemonic and password when prompted.

```bash
NAME=node2 TYPE=validator NET=mainnet make install
```

4. Restore the backups.

```bash
NAME=node2 TYPE=validator NET=mainnet SERVICE=thornode make restore-backup
NAME=node2 TYPE=validator NET=mainnet SERVICE=bifrost make restore-backup
```

## Seed phrase check at start-up

Every start of the thornode and bifrost pods runs a `keyring-init` init container. It
creates the signer keyring from the `thornode-mnemonic` secret when the volume has none,
and otherwise verifies that the keyring on the volume was derived from that secret. A node
whose keyring does not match refuses to start with an explanation in the init container's
logs (`kubectl -n <namespace> logs thornode-0 -c keyring-init`, `... bifrost-0 -c init-keyring`),
because its mnemonic is not a backup of the key it signs with.

- Never bonded: delete the `keyring-file` directory on both the thornode and the bifrost
  volume and restart; the keyrings are recreated from the secret.
- Already bonded: export the keyrings before changing anything, then either keep the key
  (and treat the keyring backups as the only backup) or unbond and re-bond with the key the
  secret derives to.
- To start anyway, set `thornode.signer.seedPhraseMismatch=warn` (helm value); the mismatch is
  then only logged.

A 24-word mnemonic with an invalid checksum is accepted by thornode for legacy
compatibility, but no keyring can be derived from it (the SDK rejects it), so it cannot be
verified by this check: with a keyring on the volume the check logs a warning and leaves it
unverified; on a fresh volume it logs a warning, creates nothing and lets the pod start.
Such a node can only be moved by copying the `keyring-file` directory of both the thornode
and the bifrost volume to the new node (`make backup` does not include it) before the node
bonds. Any other phrase that cannot be recovered stops the pod.
