#!/usr/bin/env python3
"""Check THORChain invariants and alert on newly broken ones."""

import json
import urllib.request

from common import (
    DISCORD_WEBHOOK_THORSEC,
    THORNODE_API,
    discord,
    http_get,
    log,
    read_state,
    retry,
    write_state,
)

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

SILENCED = {"asgard", "pools", "affiliate_collector"}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def get_invariants():
    """Fetch invariant names and block height from THORNode."""

    def _get():
        req = urllib.request.Request(
            f"{THORNODE_API}/thorchain/invariants",
            headers={"User-Agent": "tc-node-launcher"},
        )
        with urllib.request.urlopen(req, timeout=30) as res:
            height = res.headers.get("grpc-metadata-x-cosmos-block-height")
            return json.loads(res.read())["invariants"], height

    return retry(_get)


def get_invariant(name, height=None):
    """Fetch a single invariant result."""
    url = f"{THORNODE_API}/thorchain/invariant/{name}"
    if height:
        url += f"?height={height}"
    return http_get(url)


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


def main():
    log.info("checking invariants...")

    tripped = set(read_state("invariants-tripped", []))

    invariants, height = get_invariants()
    broken = set()

    for name in set(invariants) - SILENCED:
        inv = get_invariant(name, height)
        if inv["broken"] and name not in tripped:
            broken.add(name)
            tripped.add(name)
        else:
            tripped.discard(name)

    log.info(f"{len(broken)} new broken invariants")

    if broken:
        lines = ["### Broken Invariants"]
        lines.extend(
            f"> https://gateway.liquify.com/chain/thorchain_api/thorchain/invariant/{i}?height={height}"
            for i in broken
        )
        discord("\n".join(lines), DISCORD_WEBHOOK_THORSEC)

    write_state("invariants-tripped", sorted(tripped))
    log.info("done")


if __name__ == "__main__":
    main()
