#!/usr/bin/env bash
# Hermetic regression test for the erpc chart's speed settings against the pinned eRPC and busybox images:
# config.unfinalized (ttl 6s), prefetch.tipGap, config.failover.asPrimary and config.hdrFast, all enabled together.
# Two synthetic upstreams (erpc/test/stub_rpc.py with STUB_RICH=1: one tx + one receipt/log per block), the rendered
# prefetch.sh running in busybox against a stub /status/scanner, and a shared fork file to simulate a reorg.
#   1. hdr-fast: unfinalized header reads (eth_getBlockByNumber(N, false)) are answered by the failover
#   2. unfinalized cache: a body and its receipts are served from the cache within the TTL and fetched again after it;
#      headers above the finalized head are never cached
#   3. reorg inside the TTL: the numbered header is live (new hash at once); body and receipts switch after the TTL
#   4. asPrimary: reads reach both upstreams over time; broadcasts still reach the primary only (broadcast=false)
#   5. hdr-fast with the failover down: no client errors, the primary serves; failover re-admitted after recovery
#   6. prefetch: warms bodies+receipts up to the window (no headers above finality), refreshes after the TTL, warms
#      headers once blocks finalize and then leaves finalized blocks alone, follows a rewind, retries failed warms
# Needs helm, docker (host network) and python3 with PyYAML. Run from the repo root: erpc/test/speed-settings-test.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
W=$(mktemp -d)
P1=""
P2=""
cleanup() {
  docker stop -t 1 erpc-speed-test erpc-speed-prefetch >/dev/null 2>&1 || true
  for p in $P1 $P2; do kill "$p" 2>/dev/null || true; done
  python3 -c 'import shutil, sys; shutil.rmtree(sys.argv[1], ignore_errors=True)' "$W"
}
trap cleanup EXIT
PP=18921
FP=18922
EP=14921
MP=14922
TTL=6 # seconds; the unfinalized cache TTL and every wait derived from it
echo ok >"$W/primary.mode"
echo ok >"$W/fallback.mode"
echo "0 0" >"$W/fork"
echo 1 >"$W/scan"
export STUB_RICH=1 STUB_FORK_FILE="$W/fork" STUB_SCAN_FILE="$W/scan"
python3 erpc/test/stub_rpc.py "$PP" "$W/primary.mode" primary &
P1=$!
python3 erpc/test/stub_rpc.py "$FP" "$W/fallback.mode" fallback &
P2=$!
helm template t erpc --set config.primary.endpoint="http://127.0.0.1:$PP" --set config.failover.enabled=true \
  --set config.failover.secretName=x --set config.failover.secretKey=y --set config.failover.asPrimary=true \
  --set config.hdrFast.enabled=true --set config.unfinalized.enabled=true --set config.unfinalized.ttl="${TTL}s" \
  --set "prefetch.scannerStatusUrls[0]=http://127.0.0.1:$PP/status/scanner" --set prefetch.ahead=24 \
  --set prefetch.concurrency=4 --set prefetch.intervalSeconds=1 --set prefetch.tipGap=4 \
  --set service.httpPort="$EP" --set service.metricsPort="$MP" >"$W/render.yaml"
python3 - "$W" <<'PY'
import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1] + '/render.yaml')):
    if d and d.get('kind') == 'ConfigMap':
        open(sys.argv[1] + '/erpc.yaml', 'w').write(d['data']['erpc.yaml'])
        open(sys.argv[1] + '/prefetch.sh', 'w').write(d['data']['prefetch.sh'])
PY
IMG=$(python3 -c "import yaml; v = yaml.safe_load(open('erpc/values.yaml'))['image']; print(v['name'] + '@sha256:' + v['hash'])")
BB=$(python3 -c "import yaml; v = yaml.safe_load(open('erpc/values.yaml'))['prefetch']['image']; print(v['name'] + '@sha256:' + v['hash'])")
docker run -d --rm --name erpc-speed-test --network host -e BASE_FAILOVER_URL="http://127.0.0.1:$FP" \
  -v "$W/erpc.yaml:/erpc.yaml:ro" --entrypoint /erpc-server "$IMG" --config /erpc.yaml >/dev/null
for _ in $(seq 1 30); do
  curl -sf "http://127.0.0.1:$MP/metrics" >/dev/null && break
  sleep 1
done
docker run -d --rm --name erpc-speed-prefetch --network host -v "$W/prefetch.sh:/prefetch.sh:ro" "$BB" /bin/sh /prefetch.sh >/dev/null
python3 - "$W" "$EP" "$PP" "$FP" "$TTL" <<'PY'
import json
import os
import sys
import time
import urllib.request

W, EP, PP, FP, TTL = sys.argv[1], *map(int, sys.argv[2:])
U = f'http://127.0.0.1:{EP}/main/evm/8453'
fails = []


def post(m, p):
    req = urllib.request.Request(U, data=json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': m, 'params': p}).encode(),
                                 headers={'content-type': 'application/json'})
    return json.load(urllib.request.urlopen(req, timeout=30))


def res(m, p):
    r = post(m, p)
    if 'error' in r:
        raise RuntimeError(r['error'])
    return r['result']


def get(port, path):
    return json.load(urllib.request.urlopen(f'http://127.0.0.1:{port}{path}', timeout=5))


def snap(path='/blocks'):
    """per-block upstream read counts of both stubs: '/blocks' answered, '/failed' got HTTP 503"""
    out = {}
    for p in (PP, FP):
        for k, v in get(p, path).items():
            out[k] = out.get(k, 0) + v
    return out


def hits(n, method='eth_getBlockByNumber', full=True, s=None):
    """answered upstream reads of block n; pass a snap() to evaluate many blocks against one fetch"""
    return (snap() if s is None else s).get(f'{method}:{n}:{full}', 0)


def warmed(b, s):
    """(body, receipts) upstream reads of block b in snapshot s"""
    return hits(b, s=s), hits(b, 'eth_getBlockReceipts', False, s)


def head():
    return int(res('eth_blockNumber', []), 16)


def who_block(r):
    return bytes.fromhex((r or {}).get('extraData', '0x')[2:]).decode() or '?'


def who_receipts(r):
    return bytes.fromhex(r[0]['logs'][0]['data'][2:]).decode() if r else '?'


def write(name, v):
    """atomic replace: the stubs poll these files concurrently"""
    open(f'{W}/{name}.tmp', 'w').write(str(v))
    os.replace(f'{W}/{name}.tmp', f'{W}/{name}')


def check(cond, msg):
    print(('ok   ' if cond else 'FAIL ') + msg, flush=True)
    if not cond:
        fails.append(msg)


def wait_until(cond, secs=20):
    """poll cond() until true or secs pass (prefetch passes are asynchronous)"""
    t0 = time.time()
    while not cond() and time.time() - t0 < secs:
        time.sleep(0.5)
    return cond()


def hdr_reads(secs):
    """unfinalized header reads for secs: (primary, fallback, errors)"""
    src, t0 = {'primary': 0, 'fallback': 0, 'error': 0}, time.time()
    while time.time() - t0 < secs:
        try:
            src[who_block(res('eth_getBlockByNumber', [hex(head() - 20), False]))] += 1
        except Exception:
            src['error'] += 1
        time.sleep(0.1)
    return src['primary'], src['fallback'], src['error']


# warm-up: eRPC creates per-(method, finality) policy slots lazily and the first evaluations use the default order
write('scan', head() - 20000)  # park the prefetch window far below the test blocks
hdr_reads(75)

# 1. hdr-fast routing
p, f, e = hdr_reads(20)
print('hdr-fast healthy (primary, fallback, errors):', (p, f, e))
check(e == 0 and f >= 0.9 * (p + f), 'unfinalized header reads answered by the failover (hdr-fast)')

# 2. unfinalized cache + TTL
n = head() - 30
for _ in range(5):
    res('eth_getBlockByNumber', [hex(n), True])
    res('eth_getBlockReceipts', [hex(n)])
b1, r1 = hits(n), hits(n, 'eth_getBlockReceipts', False)
check(b1 == 1 and r1 == 1, f'unfinalized body/receipts fetched once within the TTL (upstream reads {b1}/{r1})')
h0 = hits(n, full=False)
for _ in range(3):
    res('eth_getBlockByNumber', [hex(n), False])
check(hits(n, full=False) - h0 == 3, 'unfinalized headers are never cached (3 reads -> 3 upstream reads)')
time.sleep(TTL + 2)
res('eth_getBlockByNumber', [hex(n), True])
res('eth_getBlockReceipts', [hex(n)])
check(hits(n) == b1 + 1 and hits(n, 'eth_getBlockReceipts', False) == r1 + 1, 'body/receipts fetched again after the TTL')

# 3. reorg inside the TTL
n = head() - 30
old = res('eth_getBlockByNumber', [hex(n), True])['hash']
res('eth_getBlockReceipts', [hex(n)])
write('fork', f'{n - 5} 1')
hdr = res('eth_getBlockByNumber', [hex(n), False])['hash']
body = res('eth_getBlockByNumber', [hex(n), True])['hash']
check(hdr != old, 'after a reorg the numbered header is live (new hash at once)')
print('     body hash right after the reorg is', 'cached (old)' if body == old else 'new', '(documented: up to the TTL)')
time.sleep(TTL + 2)
body = res('eth_getBlockByNumber', [hex(n), True])['hash']
rcp = res('eth_getBlockReceipts', [hex(n)])[0]['blockHash']
check(body == hdr and rcp == hdr, 'after the TTL the body and receipts match the new header')

# 4. asPrimary + broadcast
# the order is reshuffled once per policy evaluation (~15 s), so sample until both upstreams have answered (<= 240 s)
src, t0 = {'primary': 0, 'fallback': 0}, time.time()
while time.time() - t0 < 240 and not (src['primary'] and src['fallback']):
    try:
        src[who_receipts(res('eth_getBlockReceipts', [hex(head() - 15)]))] += 1
    except Exception:
        pass
    time.sleep(0.2)
print(f'asPrimary receipts by upstream after {time.time() - t0:.0f} s:', src)
check(src['primary'] > 0 and src['fallback'] > 0, 'asPrimary: reads reach both upstreams over time')
s0p, s0f = get(PP, '/stats').get('eth_sendRawTransaction', 0), get(FP, '/stats').get('eth_sendRawTransaction', 0)
for _ in range(5):
    res('eth_sendRawTransaction', ['0x02f8'])
sp = get(PP, '/stats').get('eth_sendRawTransaction', 0) - s0p
sf = get(FP, '/stats').get('eth_sendRawTransaction', 0) - s0f
check(sp == 5 and sf == 0, f'broadcasts stay on the primary with asPrimary (primary {sp}, failover {sf}; want 5/0)')

# 5. hdr-fast with the failover down, then recovery
write('fallback.mode', 'fail')
p, f, e = hdr_reads(30)
p2, f2, e2 = hdr_reads(60)
print('failover down (primary, fallback, errors): first 30 s', (p, f, e), 'next 60 s', (p2, f2, e2))
check(e + e2 == 0, 'no client errors while the failover is down')
check(f2 == 0 and p2 > 0, 'primary serves header reads while the failover is down')
write('fallback.mode', 'ok')
hdr_reads(120)
p, f, e = hdr_reads(30)
print('failover recovered (primary, fallback, errors), last 30 s:', (p, f, e))
check(e == 0 and f >= 0.8 * (p + f), 'failover re-admitted for header reads after recovery')

# 6. prefetch
h = head()
s = h - 60
win = range(s + 1, s + 21)
s0 = snap()
hdr0 = {b: hits(b, full=False, s=s0) for b in win}  # earlier client header reads touched some of these blocks
write('scan', s)
check(wait_until(lambda: (sn := snap()) and all(min(warmed(b, sn)) >= 1 for b in win)),
      'prefetch warms bodies and receipts of the unfinalized window')
fin = head() - 100
sn = snap()
check(all(hits(b, full=False, s=sn) == hdr0[b] for b in win if b > fin), 'prefetch never warms headers above the finalized head')
before = [hits(b, s=sn) for b in win]
for b in win:
    res('eth_getBlockByNumber', [hex(b), True])
sn = snap()
check([hits(b, s=sn) for b in win] == before, 'warmed blocks are served from the cache')
time.sleep(TTL + 3)
sn = snap()
check(sum(hits(b, s=sn) for b in win) > sum(before), 'prefetch refreshes the window after the TTL')
time.sleep(25)  # the window is now below the finalized head (head - 100)
sn = snap()
check(all(hits(b, full=False, s=sn) > hdr0[b] for b in win), 'headers are warmed once the blocks are finalized')
c0 = sum(hits(b, s=sn) for b in win)
time.sleep(6)
# ~6 prefetch passes x 20 blocks would reach the upstream ~120 times if they were not cached; a few refetches show up
# in some runs (0-7 observed), so allow a small number
sn = snap()
d = sum(hits(b, s=sn) for b in win) - c0
check(d <= 12, f'finalized blocks are served from the permanent cache ({d} upstream refetches in 6 s, want <= 12)')
s2 = s - 30
write('scan', s2)
check(wait_until(lambda: (sn := snap()) and all(hits(b, s=sn) >= 1 for b in range(s2 + 1, s2 + 21))),
      'prefetch follows a scanner rewind')
# full outage (head discovery fails too): the prefetch loop must survive it
write('primary.mode', 'fail')
write('fallback.mode', 'fail')
time.sleep(5)
write('primary.mode', 'ok')
write('fallback.mode', 'ok')
# both upstreams reject only body and receipt reads; head discovery keeps answering, so the prefetch keeps trying to
# warm the window and fails. The window sits near the tip so it is still unfinalized when the upstreams recover.
s3 = head() - 15
win3 = range(s3 + 1, s3 + 11)
f0 = snap('/failed')
f0 = {b: warmed(b, f0) for b in win3}
write('primary.mode', 'failblocks')
write('fallback.mode', 'failblocks')
write('scan', s3)
check(wait_until(lambda: (sn := snap('/failed')) and all(min(x - y for x, y in zip(warmed(b, sn), f0[b])) >= 1 for b in win3)),
      'prefetch warms of bodies and receipts fail while the upstreams reject them')
sn = snap()
a0 = {b: warmed(b, sn) for b in win3}  # nothing can be answered while both upstreams fail these reads
fin = head() - 100
write('primary.mode', 'ok')
write('fallback.mode', 'ok')
check(all(b > fin for b in win3), f'window still unfinalized when the upstreams recover (finalized head {fin}, window from {s3 + 1})')
check(wait_until(lambda: (sn := snap()) and all(min(x - y for x, y in zip(warmed(b, sn), a0[b])) >= 1 for b in win3), 120),
      'blocks whose warm failed are fetched successfully (bodies and receipts) once upstreams recover')
print('RESULT', 'PASS' if not fails else 'FAIL: ' + '; '.join(fails))
sys.exit(1 if fails else 0)
PY
