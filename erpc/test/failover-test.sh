#!/usr/bin/env bash
# Hermetic failover regression test for the erpc chart against the pinned eRPC image.
# Two synthetic upstreams (erpc/test/stub_rpc.py): a primary we take down and a healthy fallback.
#   1. healthy: every answer comes from the primary, and the idle failover gets no block reads (no standby probing)
#   2. a sustained primary outage (3 min, several 1-minute metrics windows): requests fail over to the fallback,
#      with no error bursts when old health samples expire
#   3. eth_sendRawTransaction never reaches two upstreams: while the primary is still selected but fails the broadcast,
#      exactly one attempt (the primary); during the outage none reaches the failover (default failover.broadcast=false)
#   4. primary back: probing re-admits it and the client-visible answers come from the primary again
# Which upstream answered is read from the stub's NAME in each block's extraData, not from request counters
# (probes also reach the stubs).
# Needs helm, docker (host network) and python3 with PyYAML. Run from the repo root: erpc/test/failover-test.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
W=$(mktemp -d)
P1=""
P2=""
cleanup() {
  docker stop -t 1 erpc-failover-test >/dev/null 2>&1 || true
  for p in $P1 $P2; do kill "$p" 2>/dev/null || true; done
  python3 -c 'import shutil, sys; shutil.rmtree(sys.argv[1], ignore_errors=True)' "$W"
}
trap cleanup EXIT
PP=18911
FP=18912
EP=14911
MP=14912
echo ok >"$W/primary.mode"
echo ok >"$W/fallback.mode"
python3 erpc/test/stub_rpc.py "$PP" "$W/primary.mode" primary &
P1=$!
python3 erpc/test/stub_rpc.py "$FP" "$W/fallback.mode" fallback &
P2=$!
helm template t erpc --set config.primary.endpoint="http://127.0.0.1:$PP" --set config.failover.enabled=true \
  --set config.failover.secretName=x --set config.failover.secretKey=y \
  --set service.httpPort="$EP" --set service.metricsPort="$MP" |
  python3 -c "import sys, yaml; [print(d['data']['erpc.yaml']) for d in yaml.safe_load_all(sys.stdin) if d and d.get('kind') == 'ConfigMap']" >"$W/erpc.yaml"
IMG=$(python3 -c "import yaml; v = yaml.safe_load(open('erpc/values.yaml'))['image']; print(v['name'] + '@sha256:' + v['hash'])")
docker run -d --rm --name erpc-failover-test --network host -e BASE_FAILOVER_URL="http://127.0.0.1:$FP" \
  -v "$W/erpc.yaml:/erpc.yaml:ro" --entrypoint /erpc-server "$IMG" --config /erpc.yaml >/dev/null
for _ in $(seq 1 30); do
  curl -sf "http://127.0.0.1:$MP/metrics" >/dev/null && break
  sleep 1
done
python3 - "$W" "$EP" "$PP" "$FP" <<'PY'
import json
import sys
import time
import urllib.request

W, EP, PP, FP = sys.argv[1], *map(int, sys.argv[2:])
U = f'http://127.0.0.1:{EP}/main/evm/8453'


def post(m, p):
    req = urllib.request.Request(U, data=json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': m, 'params': p}).encode(),
                                 headers={'content-type': 'application/json'})
    return json.load(urllib.request.urlopen(req, timeout=30))


def ok(m, p):
    try:
        return 'error' not in post(m, p)
    except Exception:
        return False


def stats(port):
    return json.load(urllib.request.urlopen(f'http://127.0.0.1:{port}/stats', timeout=5))


def mode(name, v):
    open(f'{W}/{name}.mode', 'w').write(v)


def run(secs, bucket=15):
    """Returns per-bucket (primary answers, fallback answers, errors) for unfinalized block reads."""
    out, t0 = [], time.time()
    while time.time() - t0 < secs:
        b0, src = time.time(), {'primary': 0, 'fallback': 0, 'error': 0}
        while time.time() - b0 < bucket:
            try:
                h = int(post('eth_blockNumber', [])['result'], 16) - 20  # unfinalized: never cached
                res = post('eth_getBlockByNumber', [hex(h), True]).get('result') or {}
                who = bytes.fromhex(res.get('extraData', '0x')[2:]).decode() or 'error'
            except Exception:
                who = 'error'
            src[who if who in src else 'error'] += 1
            time.sleep(0.1)
        out.append((src['primary'], src['fallback'], src['error']))
    return out


fails = []
f_idle0 = stats(FP).get('eth_getBlockByNumber:num', 0)
a = run(30)
f_idle = stats(FP).get('eth_getBlockByNumber:num', 0) - f_idle0
print('healthy    (primary, fallback, errors) per 15 s:', a, '| block reads reaching the idle failover:', f_idle)
if any(f or e for _, f, e in a):
    fails.append('healthy phase not served entirely by the primary')
if f_idle:
    fails.append(f'idle failover received {f_idle} block reads (standby probing)')
# broadcast while both upstreams are still eligible: the primary fails only the broadcast
mode('primary', 'failsend')
b_p0, b_f0 = stats(PP).get('eth_sendRawTransaction', 0), stats(FP).get('eth_sendRawTransaction', 0)
ok('eth_sendRawTransaction', ['0x02f8'])
b_p = stats(PP).get('eth_sendRawTransaction', 0) - b_p0
b_f = stats(FP).get('eth_sendRawTransaction', 0) - b_f0
print('sendRawTx before exclusion: primary attempts', b_p, 'fallback attempts', b_f)
if b_p + b_f != 1:
    fails.append(f'broadcast before exclusion reached {b_p + b_f} upstream attempts (want exactly 1)')
mode('primary', 'fail')
o = run(180)
print('outage     (primary, fallback, errors) per 15 s:', o)
if any(e for _, _, e in o):  # whole outage: per-request failover before exclusion, no bursts after metric expiry
    fails.append(f'client errors during the outage: {o}')
if any(p for p, _, _ in o[3:]):  # after 45 s the primary is excluded: everything from the fallback
    fails.append(f'outage not served by the fallback after 45 s: {o[3:]}')
p_send0, f_send0 = stats(PP).get('eth_sendRawTransaction', 0), stats(FP).get('eth_sendRawTransaction', 0)
ok('eth_sendRawTransaction', ['0x02f8'])
p_send = stats(PP).get('eth_sendRawTransaction', 0) - p_send0
f_send = stats(FP).get('eth_sendRawTransaction', 0) - f_send0
print('sendRawTx during outage: primary attempts', p_send, 'fallback attempts', f_send)
if f_send or p_send > 1:  # default failover.broadcast=false: the failover never takes a broadcast
    fails.append(f'broadcast during outage: primary {p_send}, failover {f_send} attempts (want failover 0, primary <= 1)')
mode('primary', 'ok')
r = run(150)
print('recovered  (primary, fallback, errors) per 15 s:', r)
if any(e for _, _, e in r):
    fails.append('errors after recovery')
if any(f for _, f, _ in r[-4:]):  # last 60 s: the primary must be serving again
    fails.append(f'primary not serving again after recovery: {r[-4:]}')
print('RESULT', 'PASS' if not fails else 'FAIL: ' + '; '.join(fails))
sys.exit(1 if fails else 0)
PY
