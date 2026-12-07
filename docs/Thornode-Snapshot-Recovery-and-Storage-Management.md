# Thornode Snapshot Recovery and Storage Management

There are a number of ways to recover `thornode` from snapshot to sync quickly time and reclaim disk space, these options will be outlined below.

## 1. Recover Snapshot

Liquify provides pruned snapshots created from a node recovered from statesync, since the network-native statesync process can be resource intensive. Also provided are archive snapshots with full history.

```bash
make restore-external-snapshot # select "liquify", then "mainnet-archive" or "mainnet-pruned"
```

Liquify download URLs expire after 600 seconds. The script downloads in attempts of `SNAPSHOT_URL_REFRESH_SECS` seconds and gets a new signed URL before each attempt. After an attempt without progress, or a failure to get a URL, it waits 30 seconds. It stops after `SNAPSHOT_MAX_STALLS` consecutive attempts without progress, or after `SNAPSHOT_MAX_STALLS` consecutive failures to get a URL. Both are environment variables and are validated before the node is changed:

- `SNAPSHOT_URL_REFRESH_SECS`: default 480, an integer from 60 to 599.
- `SNAPSHOT_MAX_STALLS`: default 10, an integer from 1 to 9999. Increase it on a slow or unstable link.

```bash
SNAPSHOT_MAX_STALLS=20 make restore-external-snapshot
```

If the download stops, THORNode stays stopped and its data directory is already cleared. The script keeps the recover pod and the partial file. Run `make restore-external-snapshot` again and select the same snapshot type and height to resume. The script lists downloads of other snapshots left on the volume by earlier runs, and removes them only if you confirm. A file with the same name that belongs to another snapshot (for example the other type at the same height) is also removed only if you confirm. With `TC_NO_CONFIRM` set, these questions are answered no: nothing is removed, and a mismatched file stops the run.

### Managing Disk Utilization

Since Thornode disk utilization will increase over time, at some point the volume will reach capacity. Just as the current practice to reset Binance and Ethereum daemons, the above recover can simply be run on an existing node to avoid manual increases in the PVC size. Active nodes should churn out before this recover, and then churn back in after - alternatively the PVC size can be manually increased until a convenient time to perform the recover and reset utilization.

### Midgard on StateSync Fullnode

Since the history is truncated in these approaches, it's possible that the Midgard blockstore does not contain the blocks near the tip that have already been pruned from the snapshot. If Thornode reaches sync and Midgard is stuck unable to complete sync, perform the following to update the blockstore manifest with latest:

```bash
make update-trust-state
make install
make restart # select midgard
```

## 2. Recover Network Native StateSync Snapshot

Liquify runs statesync peers which are configured as the defaults in Thornode [here](https://gitlab.com/thorchain/thornode/-/blob/f456ba67587031bb7e3b668ff271e0cf51a856bf/config/default.yaml#L980) and both RPC servers used for verification [here](https://gitlab.com/thorchain/thornode/-/blob/f456ba67587031bb7e3b668ff271e0cf51a856bf/config/default.yaml#L1034). These defaults are used when auto statesync is enabled, and we hope that over time other parties in the community will run public RPC nodes and StateSync peers to extend these defaults. These defaults are provide for mainnet only, and must be overwritten via the environment variables `THOR_AUTO_STATE_SYNC_PEERS` and `THOR_TENDERMINT_STATE_SYNC_RPC_SERVERS` respectively if used on a different network.

It's important to note that in order to recover via network statesync, at the time of writing this will require significant memory (at the time of writing `80Gi`), so your cluster must be configured with nodes of sufficient size. Assuming that prerequisite is in place, you can enable auto statesync by setting the following overrides in `thornode-stack/mainnet.yaml`:

```yaml
thornode:
  statesync:
    auto: true
  resources:
    requests:
      memory: 80Gi
```

- See [Managing Disk Utilization](#managing-disk-utilization) section above.

- See [Midgard on StateSync Fullnode](#midgard-on-statesync-fullnode) section above if this is a fullnode.

### Hosting a StateSync Peer

If you would like to run a statesync peer to aid in the decentralization of the network, you can set the following in `thornode-stack/mainnet.yaml`:

```yaml
thornode:
  statesync:
    snapshotInterval: <block-interval>
```

It is important to note that you may need to monitor the memory utilization of your node and periodically increase it to successfully create a snapshot - at the time of writing this process requires 32G. Additionally snapshots may take hours to fully create, and during this time your node will periodically fall behind, as such this should not be enabled on nodes that are depended on by other services - they should be viewed as a contribution to the network decentralization.

Once you're running a statesync peer creating valid snapshots, submit a pull request to extend the default list linked above to include your node.
