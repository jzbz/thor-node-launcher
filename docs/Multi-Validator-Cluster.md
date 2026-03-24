# Multi Validator Cluster

Some node operators may desire to run multiple validators within the same cluster, while sharing a single set of daemons among them to save resource cost. This can be performed via the following method. These instructions are relevant for mainnet at the time of writing, but please ensure that correct network and current set of daemons are used.

1. Install daemons into their own namespace

```bash
NAME=daemons TYPE=daemons NET=mainnet make install
```

2. On a separate branch, add the following to the values to `thornode-stack/mainnet.yaml`

```yaml
# point bifrost at shared daemons
bifrost:
  env:
    # BTC
    BIFROST_CHAINS_BTC_RPC_HOST: bitcoin-daemon.daemons.svc.cluster.local:8332

    # ETH
    BIFROST_CHAINS_ETH_RPC_HOST: http://ethereum-daemon.daemons.svc.cluster.local:8545

    # LTC
    BIFROST_CHAINS_LTC_RPC_HOST: litecoin-daemon.daemons.svc.cluster.local:9332

    # BCH
    BIFROST_CHAINS_BCH_RPC_HOST: bitcoin-cash-daemon.daemons.svc.cluster.local:8332

    # DOGE
    BIFROST_CHAINS_DOGE_RPC_HOST: dogecoin-daemon.daemons.svc.cluster.local:22555

    # AVAX
    BIFROST_CHAINS_AVAX_RPC_HOST: http://avalanche-daemon.daemons.svc.cluster.local:9650/ext/bc/C/rpc

    # GAIA
    BIFROST_CHAINS_GAIA_RPC_HOST: http://gaia-daemon.daemons.svc.cluster.local:26657
    BIFROST_CHAINS_GAIA_COSMOS_GRPC_HOST: gaia-daemon.daemons.svc.cluster.local:9090
    BIFROST_CHAINS_GAIA_COSMOS_GRPC_TLS: "false"

    # BSC
    BIFROST_CHAINS_BSC_RPC_HOST: http://binance-smart-daemon.daemons.svc.cluster.local:8545
    BIFROST_CHAINS_BSC_BLOCK_SCANNER_RPC_HOST: http://binance-smart-daemon.daemons.svc.cluster.local:8545

# disable all daemons in node namespace
binance-smart-daemon:
  enabled: false

bitcoin-daemon:
  enabled: false

litecoin-daemon:
  enabled: false

bitcoin-cash-daemon:
  enabled: false

ethereum-daemon:
  enabled: false

dogecoin-daemon:
  enabled: false

gaia-daemon:
  enabled: false

avalanche-daemon:
  enabled: false
```

3. Install each of the validator nodes in their own namespaces

```yaml
NAME=thornode-1 TYPE=validator NET=mainnet make install
NAME=thornode-2 TYPE=validator NET=mainnet make install
```

4. On each release, install both the daemons and the validators separately from the appropriate branch

```
# from master branch
NAME=daemons TYPE=daemons NET=mainnet make install

# from your branch after merging master
NAME=thornode-1 TYPE=validator NET=mainnet make update
NAME=thornode-2 TYPE=validator NET=mainnet make update
```
