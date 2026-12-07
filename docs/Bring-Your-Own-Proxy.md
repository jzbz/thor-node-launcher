# Bring-Your-Own-Proxy

Bare-metal operators often front the node with a small proxy host that owns the
static public IP — for example a cheap VPS reached over WireGuard — instead of
exposing the cluster directly or relying on a cloud `LoadBalancer`. The proxy
owns the public IP, forwards inbound traffic to the node over the private link,
and the chart advertises that IP on-chain via `global.externalIP`.

The in-cluster `gateway` normally does two jobs for the two HTTP ports:

- **API-surface restriction** — whitelisting the handful of endpoints a validator
  must expose (RPC `health`/`status`; bifrost `/ping`, `/p2pid`, `/status/*`) and
  404-ing everything else.
- **Rate-limiting by source IP** — which only works if it can see the _real_
  client IP. Behind a DNAT+SNAT proxy the gateway sees one collapsed source IP,
  so its per-IP limiter throttles all peers together. Rate-limiting therefore
  belongs at the proxy edge, which sees the real client IP.

This document specifies two supported ways to place those jobs:

|                            | Variation 1                                      | Variation 2                           |
| -------------------------- | ------------------------------------------------ | ------------------------------------- |
| **Gateway**                | enabled                                          | disabled                              |
| **Surface restriction**    | the in-cluster gateway                           | nginx at the proxy edge               |
| **Rate-limiting**          | nftables at the proxy edge (L4, real IP)         | nginx at the proxy edge (L7, real IP) |
| **P2P ports**              | nftables DNAT (to the gateway)                   | nftables DNAT (to NodePorts)          |
| **LoadBalancer provider?** | required (any implementation)                    | not needed (NodePort)                 |
| **Best when**              | you want surface restriction to stay at the node | you want one L7 boundary at the edge  |

THORChain requires four inbound ports. Only the two HTTP ports are ever
rate-limited or surface-restricted; **never throttle the consensus / TSS P2P
ports** (legitimate peers reconnect, and throttling risks missed blocks or failed
keygen/keysign):

| Purpose             | Public port | Rate-limit          |
| ------------------- | ----------- | ------------------- |
| thornode P2P        | 27146       | no — consensus      |
| thornode RPC (HTTP) | 27147       | yes                 |
| bifrost P2P (TSS)   | 5040        | no — keygen/keysign |
| bifrost API (HTTP)  | 6040        | yes                 |

Both variations advertise the proxy IP on-chain the same way. Set it once in your
local values file, `thornode-stack/<net>.local.yaml` (see
[Local values](../README.md#local-values)); the values shown in the rest of this
guide go in the same file:

```yaml
global:
  # The proxy's public IP. Written to the <name>-external-ip ConfigMap and
  # advertised as this node's P2P address (see `make set-ip-address`). Also
  # short-circuits ip-init's external-ip.sh so it never polls a LoadBalancer.
  # Required when the advertised Service (the gateway's, if global.gateway.enabled)
  # is NodePort: external-ip.sh does no NodePort detection and writes an empty IP
  # without it (or fails, if the ConfigMap already holds a non-empty IP).
  externalIP: 203.0.113.10
```

```bash
make set-ip-address    # reads global.externalIP (the thornode-external-ip ConfigMap); or IP_ADDRESS=<ip> to override
```

---

## Variation 1 — Gateway enabled, rate-limit at the edge

Keep the in-cluster gateway for surface restriction, turn **off** the gateway's
own per-IP rate-limiter (it can't see real client IPs behind the proxy's SNAT),
and rate-limit at the proxy with nftables on the real source IP. The proxy DNATs
all four ports to the gateway's `type: LoadBalancer` Service, so the cluster needs
a LoadBalancer implementation, with the Service's IP reachable from the proxy over
the private link.

```text
                          inbound (world)
                          │  27146 / 27147 / 5040 / 6040
                          ▼
        ┌────────────────────────────────────────────┐
        │  Proxy host (static public IP)             │
        │    DNAT all 4 ports → gateway LB IP        │
        │    HTTP 27147/6040: L4 per-source-IP RL    │
        │    P2P 27146/5040: forwarded, no RL        │
        └─────────────────────┬──────────────────────┘
                              │ private link (WireGuard)
                              ▼
        ┌────────────────────────────────────────────┐
        │  Node / k8s cluster (gateway ON, LB svc)   │
        │    gateway: surface whitelist (L7), no RL  │
        └────────────────────────────────────────────┘
```

### 1.1 Chart configuration

```yaml
gateway:
  enabled: true # chart default; shown for context
  # The only settings Variation 1 actually changes are the two rate-limiter knobs
  # below: behind the proxy's SNAT the gateway sees one collapsed source IP, so its
  # per-IP limiter would throttle all peers together — disable it and rate-limit at
  # the proxy edge (§1.2) on the real client IP instead. The surface stays restricted
  # (rpc.apiLimited / bifrost.apiLimited default to true).
  rpc:
    rateLimited: false
  bifrost:
    rateLimited: false
  service:
    type: LoadBalancer # chart default; served by the cluster's LB provider
```

The gateway Service's assigned LoadBalancer IP is `$GW` in the wiring below; it
must be reachable from the proxy over the private link.

> Do **not** use the coarse `rpc.limited: false` / `bifrost.limited: false` here —
> they _also_ open the full API surface. The fine `rpc.rateLimited` /
> `bifrost.rateLimited` knobs disable only the limiter and leave the surface
> restricted. (See Notes.)

### 1.2 Proxy wiring — nftables

DNAT all four public ports to the gateway LB IP. Rate-limit the two HTTP ports on
the real client IP (this runs in `forward`, before postrouting SNAT, so `ip
saddr` is the real client IP — the placement that avoids source-IP collapse). (An
`iptables` equivalent uses `-j DNAT`, a `FORWARD` accept, and
`-m hashlimit --hashlimit-mode srcip` for the edge limit — with the same
placement rule: match in `FORWARD` before SNAT so the source IP is real.)

```nft
define WAN = eth0            # proxy's public interface
define TUN = wg0             # private link to the node
define GW  = 10.0.0.3        # the gateway Service's LoadBalancer IP (substitute yours)

table inet filter {
  chain forward {
    type filter hook forward priority 0; policy drop;

    # Consensus + TSS P2P — forwarded to the gateway, never rate-limited.
    iifname $WAN oifname $TUN ip daddr $GW tcp dport { 27146, 5040 } accept

    # HTTP (RPC + bifrost API) — established first, then a per-source-IP NEW-
    # connection cap on the REAL client IP (pre-SNAT).
    iifname $WAN oifname $TUN ip daddr $GW tcp dport { 27147, 6040 } ct state established,related accept
    iifname $WAN oifname $TUN ip daddr $GW tcp dport { 27147, 6040 } ct state new \
        meter edge_http { ip saddr limit rate 10/second burst 20 packets } accept

    iifname $TUN oifname $WAN ct state established,related accept
  }
}

table ip nat {
  chain prerouting {
    type nat hook prerouting priority -100;
    iifname $WAN tcp dport 27146 dnat to $GW:27146   # thornode P2P
    iifname $WAN tcp dport 27147 dnat to $GW:27147   # thornode RPC
    iifname $WAN tcp dport 5040  dnat to $GW:5040    # bifrost P2P
    iifname $WAN tcp dport 6040  dnat to $GW:6040    # bifrost API
  }
  chain postrouting {
    type nat hook postrouting priority 100;
    oifname $TUN masquerade
  }
}
```

### 1.3 Node host firewall

Accept the gateway's ports on the private-link interface so the DNAT'd traffic
reaches the gateway Service:

```nft
iifname "wg0" tcp dport { 27146, 27147, 5040, 6040 } accept
```

---

## Variation 2 — Gateway disabled, nginx at the edge

The proxy runs an nginx that terminates the two HTTP ports, restricts the surface
and rate-limits on the real client IP, and proxies to the node's NodePorts. The
two P2P ports are forwarded by nftables DNAT. The in-cluster gateway is disabled,
so there is no in-cluster LoadBalancer to provision.

```text
                          inbound (world)
                          │  27146 / 27147 / 5040 / 6040
                          ▼
        ┌────────────────────────────────────────────┐
        │  Proxy host (static public IP)             │
        │    HTTP 27147/6040 → local nginx           │
        │       - surface whitelist (L7)             │
        │       - rate-limit on real client IP (L7)  │
        │       - proxy_pass → node NodePorts        │
        │    P2P 27146/5040 → nftables DNAT (no RL)  │
        └─────────────────────┬──────────────────────┘
                              │ private link (WireGuard)
                              ▼
        ┌────────────────────────────────────────────┐
        │  Node / k8s cluster (gateway OFF)          │
        │    Services: type: NodePort                │
        └────────────────────────────────────────────┘
```

### 2.1 Chart configuration

```yaml
# Do not deploy the in-cluster gateway; the proxy fronts inbound instead.
gateway:
  enabled: false
# Also point ip-init at thornode's and bifrost's own Services rather than the
# absent gateway Service (merge into the global: block above).
global:
  gateway:
    enabled: false

thornode:
  service:
    type: NodePort
    nodePort: # fixed, so the proxy can target known ports
      p2p: 31146
      rpc: 31147
  bifrost:
    service:
      type: NodePort
      nodePort:
        http: 30640 # bifrost API (6040)
        p2p: 30540 # bifrost TSS P2P (5040)
```

Unset NodePorts keep Kubernetes' auto-assignment; pin them so the proxy can
target known ports.

### 2.2 Proxy wiring — nftables

DNAT **only the two P2P ports** to the NodePorts (never rate-limited). The two
HTTP ports are accepted to the local nginx (§2.3), which owns them. Substitute your
WAN interface, the private-link interface, and the node's private-link IP. (An
`iptables` equivalent needs only `-j DNAT` and a `FORWARD` accept here — the HTTP
rate limit lives in nginx in this variation, so no `hashlimit` rule is needed.)

```nft
define WAN  = eth0           # proxy's public interface
define TUN  = wg0            # private link to the node
define NODE = 10.0.0.2       # node's IP on the private link

table inet filter {
  chain input {
    type filter hook input priority 0; policy drop;
    iif "lo" accept
    ct state established,related accept
    ct state invalid drop
    # HTTP ports terminate at the local nginx edge proxy (§2.3).
    tcp dport { 27147, 6040 } ct state new accept
    # ... your SSH / WireGuard / ICMP rules ...
  }
  chain forward {
    type filter hook forward priority 0; policy drop;
    # Consensus + TSS P2P — forwarded, never rate-limited.
    iifname $WAN oifname $TUN ip daddr $NODE tcp dport { 31146, 30540 } accept
    iifname $TUN oifname $WAN ct state established,related accept
  }
}

table ip nat {
  chain prerouting {
    type nat hook prerouting priority -100;
    # P2P only — the HTTP ports are handled by nginx on this host, not DNAT'd.
    iifname $WAN tcp dport 27146 dnat to $NODE:31146   # thornode P2P
    iifname $WAN tcp dport 5040  dnat to $NODE:30540   # bifrost TSS P2P
  }
  chain postrouting {
    type nat hook postrouting priority 100;
    oifname $TUN masquerade
  }
}
```

### 2.3 Proxy wiring — edge nginx

This config is a line-by-line derivation of the in-cluster gateway's `nginx.conf`
(`gateway/templates/configmap.yaml`), resolved for a validator profile
(`validator=true, rpc.limited=true, bifrost.limited=true, midgard/api/grpc off`),
with in-cluster upstreams repointed to the node's NodePorts.

> **Snapshot: 2026-07-17.** Derived from the gateway `nginx.conf` at that date.
> See "Keeping the edge config in sync" in Notes.

Substitute `10.0.0.2` (node private-link IP) and the NodePorts to match §2.1/§2.2.

```nginx
user  www-data;
worker_processes  auto;

error_log  /var/log/nginx/error.log warn;
pid        /run/nginx.pid;

events {
  worker_connections  1024;
}

http {
  include       /etc/nginx/mime.types;
  default_type  application/octet-stream;
  log_format  main  'remote_ip=$remote_addr remote_user=$remote_user time="$time_local" request="$request" '
                    'status=$status bytes=$body_bytes_sent referer=$http_referer '
                    'user_agent="$http_user_agent" forwarded_ip=$http_x_forwarded_for '
                    'request_time=$request_time';

  access_log  /var/log/nginx/access.log  main;

  sendfile        on;
  keepalive_timeout  65;

  server_tokens off;

  proxy_cache_path  /var/cache/nginx/thornode levels=1:2 keys_zone=thornode:10m;
  proxy_cache_path  /var/cache/nginx/bifrost levels=1:2 keys_zone=bifrost:10m;

  limit_conn_zone $server_name zone=rpc_conn:10m;
  limit_req_zone $binary_remote_addr zone=rpc_req:10m rate=1r/s;

  limit_req_zone $binary_remote_addr zone=bifrost_api:10m rate=1r/s;
  server {
    listen 6040;
    location / {
      proxy_set_header Host $http_host;
      proxy_http_version 1.1;
      limit_req zone=bifrost_api;
      proxy_ignore_client_abort on;

      proxy_cache bifrost;
      proxy_cache_lock on;
      proxy_cache_lock_timeout 1m;
      proxy_cache_lock_age 1m;
      proxy_cache_valid 200 1m;

      location = /ping {
        proxy_pass http://10.0.0.2:30640;
      }
      location = /p2pid {
        proxy_pass http://10.0.0.2:30640;
      }
      location ~ ^/status/(p2p|scanner|signing|provider|keyverify)$ {
        proxy_cache_valid any 1m;
        add_header X-Cache-Status $upstream_cache_status always;
        proxy_pass http://10.0.0.2:30640;
      }
    }
  }

  server {
    listen 27147;

    location /genesis {
      proxy_set_header Host $http_host;
      proxy_ignore_headers X-Accel-Expires Expires Cache-Control;
      proxy_http_version 1.1;
      proxy_pass http://10.0.0.2:31147;
      add_header X-Cache-Status $upstream_cache_status always;
      proxy_cache thornode;
      proxy_cache_lock on;
      proxy_cache_valid any 300s;
    }

    limit_conn rpc_conn 1;
    limit_rate 1m;
    limit_req zone=rpc_req;

    location ~* ^/(health|status) {
      proxy_hide_header Access-Control-Allow-Origin;
      proxy_hide_header Access-Control-Allow-Methods;
      proxy_hide_header Access-Control-Allow-Headers;
      proxy_hide_header Access-Control-Allow-Credentials;
      add_header Access-Control-Allow-Origin '*' always;
      add_header Access-Control-Allow-Credentials true always;
      add_header Access-Control-Allow-Methods 'GET,OPTIONS,POST' always;
      add_header Access-Control-Allow-Headers 'Accept,Authorization,Cache-Control,Content-Type,DNT,If-Modified-Since,Keep-Alive,Origin,User-Agent,X-Requested-With,X-Token-Auth,X-Mx-ReqToken,X-Requested-With' always;

      if ($request_method = 'OPTIONS') {
        add_header Access-Control-Allow-Origin '*' always;
        add_header Access-Control-Allow-Credentials true always;
        add_header Access-Control-Allow-Methods 'GET,OPTIONS,POST' always;
        add_header Access-Control-Allow-Headers 'Accept,Authorization,Cache-Control,Content-Type,DNT,If-Modified-Since,Keep-Alive,Origin,User-Agent,X-Requested-With,X-Token-Auth,X-Mx-ReqToken,X-Requested-With' always;
        add_header 'Access-Control-Max-Age' 1728000 always;
        add_header 'Content-Type' 'text/plain; charset=utf-8' always;
        add_header 'Content-Length' 0 always;
        return 204;
      }

      add_header Cache-Control "no-cache, must-revalidate, max-age=0" always;
      proxy_set_header Host $http_host;
      proxy_http_version 1.1;
      proxy_pass http://10.0.0.2:31147;
    }
  }
}
```

Because nginx terminates the HTTP ports at the WAN edge — ahead of the wg0 SNAT —
`$binary_remote_addr` is the real client IP, so `limit_req` works correctly. The
node-side source-IP collapse becomes irrelevant, since nothing rate-limits at the
node.

### 2.4 Node host firewall

If the node host runs a default-drop firewall, accept the NodePorts on the
private-link interface (kube-proxy forwards them to the pods):

```nft
iifname "wg0" tcp dport { 31146, 31147, 30540, 30640 } accept
```

---

## Notes

- **Granular limit controls.** Each server has a coarse switch and two fine
  overrides that inherit it:

  - `rpc.limited` (coarse) → defaults `rpc.rateLimited` (limiter) and
    `rpc.apiLimited` (health/status-only vs full RPC).
  - `bifrost.limited` (coarse) → defaults `bifrost.rateLimited` (limiter) and
    `bifrost.apiLimited` (whitelist vs full bifrost API).
  - Both coarse switches gate both axes, so `limited: false` fully opens that
    server. Set a fine knob to override one axis alone. Variation 1 relies on
    this: `rpc.rateLimited: false` disables the limiter while `rpc.apiLimited`
    stays restricted.

- **Rate-limiting placement.** The proxy edge is the only correct place to
  source-IP rate-limit, because it sees real client IPs. In-cluster (behind
  DNAT+SNAT) the gateway sees one collapsed source IP and its per-IP `limit_req`
  throttles all peers together. Variation 1 does it in nftables (L4 per-source
  NEW-connection rate — coarser than nginx's `limit_req`, but good flood/DoS
  protection); Variation 2 does it in nginx (L7, per-request).

- **Keeping the edge config in sync (Variation 2).** The edge nginx config is a
  snapshot of the gateway `nginx.conf`. When you bump node-launcher, diff the
  whitelisted locations and reconcile:

  ```bash
  git diff <old-pin> <new-pin> -- gateway/templates/configmap.yaml
  ```

  The whitelist changes rarely. Variation 1 has no such drift — the gateway _is_
  the surface definition and `helm upgrade` keeps it current.

- **Layer.** nftables rules operate at L4 (TCP). Surface restriction requires L7
  (path awareness) — that is why Variation 2 needs nginx and Variation 1 keeps
  the gateway.

- **NodePort range (Variation 2).** NodePorts must fall in the cluster's service
  node-port range (default `30000–32767`); the examples above do.
