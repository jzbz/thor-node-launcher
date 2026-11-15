#!/usr/bin/env python3
"""Minimal synthetic BASE JSON-RPC upstream for erpc/test/failover-test.sh (no network access needed).
The head advances 5 blocks/s; 'finalized' is head-100. The mode file selects failures (HTTP 503): 'fail' fails every
request, 'failsend' fails only eth_sendRawTransaction, 'failblocks' fails only requests that carry a numbered full-block
or receipt read (a batch fails as a whole; head discovery and numbered header reads on their own still answer).
Blocks carry the stub's NAME in extraData, so a client can tell which upstream answered. GET /stats returns request
counts per method (numbered-block reads are counted separately as '<method>:num'). Usage: stub_rpc.py PORT MODE_FILE NAME
Optional (erpc/test/speed-settings-test.sh), all off by default:
  STUB_RICH=1        one transaction per block and a matching receipt with one log (the log data carries NAME)
  STUB_FORK_FILE=F   file with "R S": blocks >= R get hashes salted with S (a simulated reorg); shared by both stubs
  STUB_SCAN_FILE=F   GET /status/scanner answers bifrost's BASE block_scanner_height from this file
GET /blocks returns per-block counts '<method>:<number>:<full>' of reads by block number that were answered, and
GET /failed the same counts for those that got HTTP 503 (reads by block hash are not counted per block)."""
import hashlib
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT, MODE, NAME = int(sys.argv[1]), sys.argv[2], sys.argv[3]
T0, BASEH = time.time(), 30_000_000
counts, blocks, failed, lock = {}, {}, {}, threading.Lock()
RICH = os.environ.get('STUB_RICH') == '1'
FORK, SCAN = os.environ.get('STUB_FORK_FILE'), os.environ.get('STUB_SCAN_FILE')


def head():
    return BASEH + int((time.time() - T0) * 5)


_fork = {'mtime': None, 'v': (0, 0)}


def salt(n):
    """hash salt for block n from STUB_FORK_FILE ("R S"), re-read only when the file changes"""
    if FORK:
        try:
            mt = os.stat(FORK).st_mtime_ns
            if mt != _fork['mtime']:
                r, s = open(FORK).read().split()
                _fork['mtime'], _fork['v'] = mt, (int(r), int(s))
        except (OSError, ValueError):
            pass
    r, s = _fork['v']
    return s if s and n >= r else 0


def bhash(n):
    s = salt(n) if isinstance(n, int) else 0
    return '0x' + hashlib.sha256((str(n) if not s else f'{n}:{s}').encode()).hexdigest()


def txhash(n):
    return '0x' + hashlib.sha256(f'tx{n}'.encode()).hexdigest()


def tx(n):
    return {'hash': txhash(n), 'blockHash': bhash(n), 'blockNumber': hex(n), 'transactionIndex': '0x0', 'type': '0x0',
            'from': '0x' + '1' * 40, 'to': '0x' + '2' * 40, 'value': '0x1', 'input': '0x', 'nonce': hex(n), 'gas': '0x5208',
            'gasPrice': '0x1', 'chainId': '0x2105', 'v': '0x0', 'r': '0x1', 's': '0x1'}


def receipt(n):
    log = {'address': '0x' + '2' * 40, 'topics': [], 'data': '0x' + NAME.encode().hex(), 'blockHash': bhash(n),
           'blockNumber': hex(n), 'transactionHash': txhash(n), 'transactionIndex': '0x0', 'logIndex': '0x0', 'removed': False}
    return {'transactionHash': txhash(n), 'transactionIndex': '0x0', 'blockHash': bhash(n), 'blockNumber': hex(n),
            'from': '0x' + '1' * 40, 'to': '0x' + '2' * 40, 'status': '0x1', 'type': '0x0', 'gasUsed': '0x5208',
            'cumulativeGasUsed': '0x5208', 'effectiveGasPrice': '0x1', 'contractAddress': None, 'logs': [log],
            'logsBloom': '0x' + '0' * 512}


def block(n, full=False):
    txs = [] if not RICH else [tx(n) if full else txhash(n)]
    return {'number': hex(n), 'hash': bhash(n), 'parentHash': bhash(n - 1), 'timestamp': hex(1_700_000_000 + n // 5),
            'transactions': txs, 'gasUsed': '0x0', 'gasLimit': '0x1c9c380', 'miner': '0x' + '0' * 40,
            'stateRoot': bhash(-n), 'receiptsRoot': bhash(-n - 1), 'transactionsRoot': bhash(-n - 2),
            'logsBloom': '0x' + '0' * 512, 'baseFeePerGas': '0x1', 'extraData': '0x' + NAME.encode().hex(), 'size': '0x200',
            'sha3Uncles': bhash(0), 'difficulty': '0x0', 'nonce': '0x0000000000000000', 'mixHash': bhash(1), 'uncles': []}


NUMBERED = ('eth_getBlockByNumber', 'eth_getHeaderByNumber', 'eth_getBlockReceipts')


def resolve(tag):
    h = head()
    if isinstance(tag, str) and tag.startswith('0x'):
        n = int(tag, 16)
        return n if n <= h else None
    return {'finalized': h - 100, 'safe': h - 10}.get(tag, h)


def answer(m, p):
    if m == 'eth_chainId':
        return '0x2105'
    if m == 'net_version':
        return '8453'
    if m == 'eth_blockNumber':
        return hex(head())
    if m == 'eth_syncing':
        return False
    if m in ('eth_getBlockByNumber', 'eth_getHeaderByNumber'):
        n = resolve(p[0] if p else 'latest')
        return None if n is None else block(n, len(p) > 1 and p[1] is True)
    if m == 'eth_getBlockReceipts':
        n = resolve(p[0] if p else 'latest')
        return None if n is None else ([receipt(n)] if RICH else [])
    if m == 'eth_sendRawTransaction':
        return bhash(p[0] if p else '')
    return '0x0'


def numbered(r):
    """(method, number, full) for a read of a block by number, else None (tags, block hashes, other methods)"""
    m, p = r.get('method'), r.get('params') or []
    if m not in NUMBERED or not p or not isinstance(p[0], str) or not p[0].startswith('0x') or len(p[0]) > 18:
        return None
    try:
        return m, int(p[0], 16), len(p) > 1 and p[1] is True
    except ValueError:
        return None


class H(BaseHTTPRequestHandler):
    def do_GET(self):
        with lock:
            b = json.dumps({'/blocks': blocks, '/failed': failed}.get(self.path, counts)).encode()
        if self.path == '/status/scanner' and SCAN:
            try:
                self.server.scan = int(open(SCAN).read().strip())
            except (OSError, ValueError):
                pass  # file being rewritten: answer the last height
            sh = getattr(self.server, 'scan', 0)
            b = json.dumps({'BASE': {'chain': 'BASE', 'block_scanner_height': sh, 'healthy': True}}).encode()
        self.send_response(200)
        self.send_header('content-type', 'application/json')
        self.end_headers()
        self.wfile.write(b)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get('content-length', 0))) or b'{}')
        reqs = body if isinstance(body, list) else [body]
        mode = open(MODE).read().strip() if os.path.exists(MODE) else 'ok'
        nums = [numbered(r) for r in reqs]
        down = (mode == 'fail' or (mode == 'failsend' and any(r.get('method') == 'eth_sendRawTransaction' for r in reqs))
                or (mode == 'failblocks' and any(n and (n[2] or n[0] == 'eth_getBlockReceipts') for n in nums)))
        with lock:
            for r, n in zip(reqs, nums):
                k = str(r.get('method')) + (':num' if n else '')
                counts[k] = counts.get(k, 0) + 1
                if n:
                    bk, d = '%s:%d:%s' % n, failed if down else blocks
                    d[bk] = d.get(bk, 0) + 1
        if down:
            self.send_response(503)
            self.end_headers()
            self.wfile.write(b'down')
            return
        out = [{'jsonrpc': '2.0', 'id': r.get('id'), 'result': answer(r.get('method'), r.get('params') or [])} for r in reqs]
        b = json.dumps(out if isinstance(body, list) else out[0]).encode()
        self.send_response(200)
        self.send_header('content-type', 'application/json')
        self.end_headers()
        self.wfile.write(b)

    def log_message(self, *a):
        pass


ThreadingHTTPServer(('127.0.0.1', PORT), H).serve_forever()
