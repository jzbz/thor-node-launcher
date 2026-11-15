# eRPC caching proxy for the BASE scanner

Optional, off by default. Runs [eRPC](https://github.com/erpc/erpc) (an open-source EVM JSON-RPC proxy) next to bifrost, so bifrost's BASE scanner reads blocks from a local cache instead of paying a full upstream round trip for every call.

## Why

Bifrost scans BASE strictly one block at a time, with about six sequential JSON-RPC round trips per block: `eth_getBlockByNumber(N, true)`, `eth_getBlockReceipts(N)`, a tip read and a canonical header check for N. Depending on the bifrost version and upstream, the header calls go out as `eth_getHeaderByNumber` (a compact form recent bifrost tries first) or as `eth_getBlockByNumber(N, false)` (what go-ethereum's `HeaderByNumber` sends); the prefetch warms both forms. Scan pace is therefore roughly `1 / (6 x RTT)`, whatever the upstream's rate limits are.

BASE produces about 5.05 blocks per second (0.2 s blocks). A remote RPC at 65-180 ms RTT caps bifrost at about 1-2.5 blocks per second, so the scanner falls behind and the lag keeps growing.

With eRPC in front of the upstream:

- finalized blocks, receipts and headers are cached, so repeated and sequential reads are served locally;
- a prefetch sidecar warms the blocks bifrost is about to read, several in parallel, so its sequential reads hit the cache.

Measured results:

- Mainnet validator with a ~180 ms upstream: 0.80 to about 3.6 blocks per second.
- Local replay of bifrost's call sequence: about 8 blocks per second below the finalized head, with 0 consistency failures.

## What it does not do

eRPC slows the growth of the lag; it does **not** by itself keep bifrost up with BASE. 3.6 blocks per second is still below BASE's 5.05. Keeping up needs a low-RTT upstream and/or a higher `prefetch.concurrency`.

Only data at or below the finalized head is cached, and BASE's finalized head is about 10-20 minutes behind the tip. The gain is therefore during catch-up. Near the tip only the 1 s tip read is saved, and pace again depends on the upstream's RTT.

## Read this before enabling the bifrost override

With `thornode.bifrost.erpc.enabled: true`, **all** of bifrost's BASE traffic goes through the eRPC pod: scanning and signing (nonce, gas price, gas estimates, `eth_sendRawTransaction`). eRPC runs as a single pod with a `Recreate` strategy, so it is a single point of failure for BASE observation and signing, including during its own restarts and upgrades.

- Configure a failover upstream (below) and monitor the pod.
- Broadcasts never reach two upstreams: within one attempt eRPC 0.3.0 sweeps every selected upstream (so `maxAttempts: 1` alone is not enough), therefore the failover upstream ignores `eth_sendRawTransaction` by default and broadcasts need the primary. Set `config.failover.broadcast: true` to let the failover take broadcasts when the primary fails them; a duplicate is harmless for bifrost, which treats `already known` and `nonce too low` as a sent transaction.
- Readiness and liveness probes use `/metrics`, which only proves the process is up, not that an upstream is healthy. Alert on `erpc_upstream_request_errors_total` (port 4001).

## How it works

- **Cache**: finalized data only (reorg-immune, `ttl: 0`, empties ignored) for block, receipt, header and transaction lookups, plus a 1 s window for `eth_blockNumber` and `latest` block/header reads. Nothing between the finalized head and the tip is cached, so bifrost's canonical check always sees the upstream's live answer.
- **Empty results stay empty**: `markEmptyAsErrorMethods: []`. Bifrost needs a real `null` for blocks that do not exist yet.
- **No retry storms**: upstream `retry.maxAttempts: 1`, no hedging, `skipSyncingCheck: true`. The network retries once only when a failover upstream is enabled, and never for `eth_sendRawTransaction`.
- **Failover**: the selection policy orders the upstreams (primary first, failover second) instead of filtering them, so a request that fails on the primary is retried once on the failover (network `maxAttempts` 2, never for `eth_sendRawTransaction`), and the idle failover gets no standby probe traffic. An upstream with more than `config.health.minSamples` requests and an error rate above `maxErrorRate` (or throttle rate above `maxThrottleRate`) is excluded, since eRPC 0.3.0 does no health check by itself. `probeExcluded` mirrors a sample of requests (10%, `probeMaxConcurrent` in flight, aiming for `probeMinSamples` per minute when there is enough eligible traffic) to an excluded upstream, which keeps its health samples fresh so it is not re-selected while still down, and re-admits it once the probes succeed. Tested with `erpc/test/failover-test.sh`: no client errors through a 3-minute primary outage, and traffic back on the primary ~30-45 s after it recovers.
- **Probes and `ignoreMethods`**: in eRPC 0.3.0 a mirrored probe is sent to the excluded upstream before the upstream's `ignoreMethods` filter applies. Bifrost only sends read and broadcast methods, so keep eRPC reachable from bifrost only (enable `networkPolicy`) rather than relying on `ignoreMethods`.
- **Prefetch sidecar** (busybox): reads bifrost's BASE `block_scanner_height` from `:6040/status/scanner` and warms scan+1..scan+64 (only up to the finalized head), 6 blocks in flight, 3 calls each (block with transactions, receipts, header). If bifrost's scan height goes down (rewind or new floor), the window restarts from the new height.
- **eRPC 0.3.0 specifics**:
  - The negated tag pattern `!tier:fallback` does not match in 0.3.0, so the primary upstream is tagged `tier:primary` and ordered first with `sortBy`, after the health exclusion above.
  - `eth_getHeaderByNumber` has no built-in block reference in 0.3.0 (never cached). `files/erpc-0.3.0-methods.yaml` is the full built-in method table (from `erpc-server dump`) with `eth_getHeaderByNumber` added. `methods.definitions` replaces the built-in table, so the file must stay complete. Regenerate it when bumping the eRPC image.

## Enable

The two flags are independent: `erpc.enabled` deploys eRPC, `thornode.bifrost.erpc.enabled` points bifrost at it. Enable them in that order.

1. Deploy eRPC. In the values file you deploy with (for example `thornode-stack/mainnet.yaml`):

   ```yaml
   erpc:
     enabled: true
   ```

   The default upstream is the stock local daemon, `http://base-daemon:8545` (requires `base-daemon.enabled: true`). To use another upstream, see below. Run `make install`: the diff should only add the `erpc` ConfigMap, Service and Deployment. Check that it serves (see Verify).

2. Point bifrost at it:

   ```yaml
   thornode:
     bifrost:
       erpc:
         enabled: true
   ```

   Run `make install` again: the only change is one bifrost env var, `BIFROST_CHAINS_BASE_RPC_HOST: "http://erpc:4000/main/evm/8453"`.

`thornode.bifrost.erpc.baseRpcHost` must match the eRPC Service, port and chain id (`http://<service>:<httpPort>/main/evm/<chainId>`) if you override `erpc.fullnameOverride`, `erpc.service.httpPort` or `erpc.config.chainId`.

### Precedence

When `thornode.bifrost.erpc.enabled` is true, the chart sets `BIFROST_CHAINS_BASE_RPC_HOST` to `thornode.bifrost.erpc.baseRpcHost` and skips any `BIFROST_CHAINS_BASE_RPC_HOST` in `thornode.bifrost.env` or `thornode.bifrost.secretEnv`. The override wins, and your previous value comes back as soon as you turn it off. Other `BIFROST_CHAINS_BASE_*` variables are passed through unchanged.

## Point at your own upstream

Plain URL (no secret in it):

```yaml
erpc:
  enabled: true
  config:
    primary:
      endpoint: https://<your-base-rpc>
```

URL that carries an API key: keep it in a Kubernetes secret. The chart passes it to eRPC as env `BASE_PRIMARY_URL`, so it never appears in git or in the ConfigMap. If you already keep your BASE URL in the `bifrost` secret for `thornode.bifrost.secretEnv`, reuse it:

```yaml
erpc:
  enabled: true
  config:
    primary:
      secretName: bifrost
      secretKey: BIFROST_CHAINS_BASE_RPC_HOST
```

Optional failover upstream, used only when the primary fails (network attempts become 2 automatically, writes excepted):

```yaml
erpc:
  config:
    failover:
      enabled: true
      secretName: <secret-name>
      secretKey: <key-holding-the-fallback-url>
```

Upstream authentication: eRPC does not forward the headers bifrost sends. If your BASE upstream needs auth, put a URL that carries the credentials in a secret and use `primary.secretName` / `primary.secretKey`. Then remove `BIFROST_CHAINS_BASE_AUTHORIZATION_BEARER`, `BIFROST_CHAINS_BASE_USERNAME` and `BIFROST_CHAINS_BASE_PASSWORD` from bifrost's `env` / `secretEnv`, since bifrost would otherwise send them to eRPC. Upstreams that accept a bearer header only are not supported by this chart.

Pick the upstream with the lowest RTT you can get: it still bounds the pace above the finalized head and how quickly the prefetch can warm blocks.

## Other settings

- `prefetch.scannerStatusUrls`: one entry per bifrost served by this eRPC (`http://bifrost.<namespace>.svc.cluster.local:6040/status/scanner` for another namespace). `prefetch.ahead` (64) and `prefetch.concurrency` (6) size the look-ahead window.
- Memory: 4 Gi limit, `config.cache.maxTotalSize: 1GB` (a few hundred blocks per served bifrost are enough) and `goMemLimit: 3GiB` (env `GOMEMLIMIT`). Set `nodeSelector` / `affinity` / `tolerations` to keep it off memory-tight nodes.
- `networkPolicy.enabled` (default `false`). The selectors only cover bifrost in the same namespace and public :443 egress:
  - bifrosts in other namespaces: list them in `networkPolicy.allowedNamespaces` (ingress to eRPC and prefetch egress to their :6040);
  - in-cluster, private-range or non-443 upstreams, including the default `base-daemon:8545`: add rules to `networkPolicy.extraEgress` (example in `values.yaml`).
- Metrics: Prometheus format on port 4001 (`/metrics`).
- Speed settings, all off by default: see [Speed settings](#speed-settings).

## Speed settings

All off by default; with them off the chart renders exactly as before. They matter once bifrost is near the finalized head, where the finalized-only cache no longer helps.

- `config.unfinalized.enabled` (`ttl`, `maxItems`, `maxTotalSize`): also caches blocks with transactions (`eth_getBlockByNumber(N, true)`) and `eth_getBlockReceipts` above the finalized head, for `ttl`. Headers are still never cached above the finalized head, so bifrost's canonical check reads the upstream live: a block that reorgs inside the TTL fails that check and bifrost retries it. With it on, the prefetch warms up to `prefetch.tipGap` blocks below the tip instead of stopping at the finalized head, and re-walks its whole window every pass because unfinalized entries expire: an unfinalized block bifrost has not reached yet is fetched again once per `ttl`, and a block that has finalized since it was warmed is warmed again into the permanent cache (with its header). Blocks already in the permanent cache are re-requested too, but those are in-memory cache hits; walking from the scan height every pass (rather than from a cursor) keeps the window correct even when eRPC's own view of the finalized head lags the one the prefetch reads, or moves back when the upstreams disagree.
  - Limits: the block body and its receipts are separate cache entries keyed by block number, and blocks eRPC cannot classify yet (finality `unknown`, e.g. ahead of its last polled head) are cached under the same TTL. After a reorg inside the TTL, bifrost can be served the orphaned body or receipts until the entries expire. Keep `ttl` short (seconds to tens of seconds); BASE reorgs above the finalized head are rare.
- `prefetch.tipGap` (4): how close to the tip the prefetch warms when `config.unfinalized.enabled` is on. Unused otherwise.
- `config.failover.asPrimary` (requires `config.failover.enabled`): tags the failover as a second primary. The upstream order is reshuffled at every selection-policy evaluation (eRPC's `evalInterval`), not per request, so the load alternates between both healthy upstreams over time. More throughput, and per-endpoint rate limits are shared. The health gate still excludes an upstream that fails or throttles. Broadcasts still follow `config.failover.broadcast`.
- `config.hdrFast.enabled` (requires `config.failover.enabled`): above the finalized head bifrost reads one header per block live (`eth_getBlockByNumber(N, false)`, or `eth_getHeaderByNumber`), so the RTT of those reads bounds the scan pace. hdr-fast sends them (and, because eRPC's selection policy cannot see params, unfinalized `eth_getBlockByNumber(N, true)` too) to the failover upstream first and the other upstream second. It switches the selection policy to `evalScope: network-method-finality`, so it is evaluated per method and finality: reads eRPC classifies as finalized keep the normal order (they are cache hits once warmed). Use it when the failover upstream has the lower RTT.

### Production profile

What we run on mainnet: one eRPC serving three bifrosts, a ~180 ms primary and a ~65-120 ms failover (API key in the `bifrost` secret):

```yaml
erpc:
  enabled: true
  config:
    failover:
      enabled: true
      secretName: bifrost
      secretKey: <key-holding-the-failover-url>
      asPrimary: true
      # optional: we also let the failover take broadcasts; the default (false) keeps them on the primary
      broadcast: true
    hdrFast:
      enabled: true
    unfinalized:
      enabled: true
      ttl: 30s
  prefetch:
    tipGap: 4
    concurrency: 12
    scannerStatusUrls:
      - http://bifrost:6040/status/scanner
      - http://bifrost.<other-namespace>.svc.cluster.local:6040/status/scanner
```

With this, each of the three scanners keeps pace with BASE (about 5 blocks per second) instead of losing ground, and holds near BASE's finalized head (about 19 minutes behind the tip); before these settings each fell further behind every hour. Above the finalized head each block still needs about two live header reads, so the failover's RTT sets the ceiling there. The failover's request volume roughly doubles with `asPrimary`, so check its rate limit (HTTP 429s are retried on the other upstream, but count against `maxThrottleRate`).

## Verify

```bash
# erpc pod is 2/2 Ready (erpc + prefetch)
kubectl -n <name> get pods -l app.kubernetes.io/name=erpc

# eRPC answers and reaches the upstream
kubectl -n <name> exec deploy/erpc -c prefetch -- wget -qO- \
  --header 'content-type: application/json' \
  --post-data '{"jsonrpc":"2.0","id":1,"method":"eth_blockNumber","params":[]}' \
  http://127.0.0.1:4000/main/evm/8453

# bifrost uses it
kubectl -n <name> get cosmosfullnode thornode -o yaml | grep -A1 BIFROST_CHAINS_BASE_RPC_HOST

# BASE block_scanner_height climbs faster than before (sample twice, a minute apart)
kubectl -n <name> exec deploy/erpc -c prefetch -- wget -qO- http://bifrost:6040/status/scanner

# upstream errors: logs, and the erpc_upstream_request_errors_total counter
kubectl -n <name> logs deploy/erpc -c erpc --tail 100
kubectl -n <name> exec deploy/erpc -c prefetch -- wget -qO- http://127.0.0.1:4001/metrics | grep erpc_upstream_request_errors_total
```

## Rollback

Reverse order of enabling:

1. Set `thornode.bifrost.erpc.enabled: false` and run `make install`. Bifrost goes back to whatever `BIFROST_CHAINS_BASE_RPC_HOST` you set in `thornode.bifrost.env` or `thornode.bifrost.secretEnv`.
2. Set `erpc.enabled: false` and run `make install` to remove the eRPC objects.

## Tests

`erpc/test/failover-test.sh` (needs helm, docker and python3 with PyYAML) runs the pinned eRPC image between two synthetic upstreams. It reads which upstream answered from each block's `extraData` and checks that the primary serves everything while healthy (the idle failover gets no block reads), that a sustained 3-minute primary outage is served by the failover with no client errors at any point, that a broadcast the primary fails before it is excluded reaches exactly one upstream and none reaches the failover during the outage, and that the primary serves again after recovery.

`erpc/test/speed-settings-test.sh` (same requirements) runs the pinned eRPC and busybox images with `config.unfinalized` (6 s TTL), `config.hdrFast`, `config.failover.asPrimary` and the rendered prefetch script, against two synthetic upstreams that return one transaction, receipt and log per block. It checks that unfinalized header reads go to the failover first and fall back to the primary with no client errors while the failover is down (and return after it recovers); that unfinalized bodies and receipts are cached for the TTL and fetched again after it, while headers above the finalized head are never cached; that after a simulated reorg the numbered header is live at once and the body and receipts match it after the TTL; that reads reach both upstreams over time while broadcasts stay on the primary; and that the prefetch warms the window (no headers above finality), refreshes it after the TTL, warms headers once blocks finalize, follows a scanner rewind and retries failed warms.
