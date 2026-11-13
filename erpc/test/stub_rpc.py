#!/usr/bin/env python3
"""Minimal synthetic BASE JSON-RPC upstream for erpc/test/failover-test.sh (no network access needed).
The head advances 5 blocks/s; 'finalized' is head-100. While the mode file contains 'fail' every request gets HTTP 503; 'failsend' fails only eth_sendRawTransaction.
Blocks carry the stub's NAME in extraData, so a client can tell which upstream answered. GET /stats returns request
counts per method (numbered-block reads are counted separately as '<method>:num'). Usage: stub_rpc.py PORT MODE_FILE NAME"""
import hashlib
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT, MODE, NAME = int(sys.argv[1]), sys.argv[2], sys.argv[3]
T0, BASEH = time.time(), 30_000_000
counts, lock = {}, threading.Lock()


def head():
    return BASEH + int((time.time() - T0) * 5)


def bhash(n):
    return '0x' + hashlib.sha256(str(n).encode()).hexdigest()


def block(n):
    return {'number': hex(n), 'hash': bhash(n), 'parentHash': bhash(n - 1), 'timestamp': hex(1_700_000_000 + n // 5),
            'transactions': [], 'gasUsed': '0x0', 'gasLimit': '0x1c9c380', 'miner': '0x' + '0' * 40,
            'stateRoot': bhash(-n), 'receiptsRoot': bhash(-n - 1), 'transactionsRoot': bhash(-n - 2),
            'logsBloom': '0x' + '0' * 512, 'baseFeePerGas': '0x1', 'extraData': '0x' + NAME.encode().hex(), 'size': '0x200',
            'sha3Uncles': bhash(0), 'difficulty': '0x0', 'nonce': '0x0000000000000000', 'mixHash': bhash(1), 'uncles': []}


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
        return None if n is None else block(n)
    if m == 'eth_getBlockReceipts':
        n = resolve(p[0] if p else 'latest')
        return None if n is None else []
    if m == 'eth_sendRawTransaction':
        return bhash(p[0] if p else '')
    return '0x0'


class H(BaseHTTPRequestHandler):
    def do_GET(self):
        with lock:
            b = json.dumps(counts).encode()
        self.send_response(200)
        self.send_header('content-type', 'application/json')
        self.end_headers()
        self.wfile.write(b)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get('content-length', 0))) or b'{}')
        reqs = body if isinstance(body, list) else [body]
        with lock:
            for r in reqs:
                p = r.get('params') or []
                num = r.get('method', '').startswith('eth_getBlock') and p and isinstance(p[0], str) and p[0].startswith('0x')
                k = r.get('method') + (':num' if num else '')
                counts[k] = counts.get(k, 0) + 1
        mode = open(MODE).read().strip() if os.path.exists(MODE) else 'ok'
        if mode == 'fail' or (mode == 'failsend' and any(r.get('method') == 'eth_sendRawTransaction' for r in reqs)):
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
