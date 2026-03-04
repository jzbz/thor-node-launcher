import json
import logging
import os
import time
import urllib.error
import urllib.request

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

DATA_DIR = os.environ.get("DATA_DIR", "/data")
THORNODE_API = os.environ.get("THORNODE_API", "https://thornode.thorchain.liquify.com")
THORNODE_RPC = os.environ.get("THORNODE_RPC", "https://rpc.thorchain.liquify.com")
DISCORD_WEBHOOK_CHAIN_UPDATES = os.environ.get("DISCORD_WEBHOOK_CHAIN_UPDATES", "")
DISCORD_WEBHOOK_THORSEC = os.environ.get("DISCORD_WEBHOOK_THORSEC", "")

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def http_get(url, timeout=30, retries=5):
    """GET JSON from a URL with retry."""

    def _get():
        req = urllib.request.Request(url, headers={"User-Agent": "tc-node-launcher"})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as res:
                return json.loads(res.read())
        except Exception as e:
            raise RuntimeError(f"{e} {url}") from e

    return retry(_get, tries=retries)


def http_post_json(url, data, timeout=10):
    """POST JSON to a URL, return status code."""
    body = json.dumps(data).encode()
    req = urllib.request.Request(
        url,
        data=body,
        headers={
            "Content-Type": "application/json",
            "User-Agent": "tc-node-launcher",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as res:
            return res.status
    except urllib.error.HTTPError as e:
        body = e.read().decode(errors="replace")
        log.error(f"POST {url}: {e.code} {e.reason} body={body}")
        raise


def retry(fn, tries=5, delay=5, backoff=2):
    """Retry a callable with exponential backoff."""
    for i in range(tries):
        try:
            return fn()
        except Exception as e:
            if i == tries - 1:
                raise
            wait = delay * (backoff**i)
            log.warning(f"retry {i + 1}/{tries} failed: {e}, retrying in {wait}s...")
            time.sleep(wait)


def discord(message, webhook):
    """Post a message to a Discord webhook with truncation and retry."""
    # truncate to Discord's 2000 char limit at a clean line break
    if len(message) > 2000:
        message = message[:1984]
        last_newline = message.rfind("\n")
        if last_newline > 0:
            message = message[:last_newline]
        message += "\n... (truncated)"

    log.info(f"discord: {message}")

    if not webhook:
        raise RuntimeError("discord webhook not configured")

    def _send():
        status = http_post_json(webhook.strip(), {"content": message})
        if status != 204:
            raise Exception(f"discord returned {status}")

    retry(_send)


def read_state(name, default=None):
    """Read JSON state from DATA_DIR."""
    path = os.path.join(DATA_DIR, f"{name}.json")
    if os.path.exists(path):
        with open(path) as f:
            return json.load(f)
    return default


def write_state(name, data):
    """Write JSON state to DATA_DIR."""
    os.makedirs(DATA_DIR, exist_ok=True)
    path = os.path.join(DATA_DIR, f"{name}.json")
    with open(path, "w") as f:
        json.dump(data, f)


def asset_usd_prices():
    """Get asset USD prices from THORNode pools (asset_tor_price in 1e8)."""
    pools = http_get(f"{THORNODE_API}/thorchain/pools")
    return {pool["asset"]: int(pool["asset_tor_price"]) / 1e8 for pool in pools}
