#!/usr/bin/env python3
"""Check GitHub releases for chain daemon updates and alert on new versions."""

from common import (
    DISCORD_WEBHOOK_CHAIN_UPDATES,
    discord,
    http_get,
    log,
    read_state,
    write_state,
)

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

DAEMONS = {
    "binance-smart": "bnb-chain/bsc",
    "bitcoin": "bitcoin/bitcoin",
    "bitcoin-cash": "bitcoin-cash-node/bitcoin-cash-node",
    "dogecoin": "dogecoin/dogecoin",
    "ethereum": "ethereum/go-ethereum",
    "gaia": "cosmos/gaia",
    "litecoin": "litecoin-project/litecoin",
    "avalanche": "ava-labs/avalanchego",
    "prysm": "prysmaticlabs/prysm",
    "base": "base/node",
    "xrp": "XRPLF/rippled",
    "cardano": "IntersectMBO/cardano-node",
    "tron": "tronprotocol/java-tron",
    "ton": "ton-blockchain/ton",
    "noble": "noble-assets/noble",
    "zcash": "ZcashFoundation/zebra",
    "monero": "monero-project/monero",
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


def main():
    state = read_state("chain-updates", {})

    for name, repo in DAEMONS.items():
        log.info(f"checking {name}...")

        try:
            releases = http_get(f"https://api.github.com/repos/{repo}/releases")
        except Exception as e:
            log.error(f"failed to fetch releases for {name}: {e}")
            continue

        if not releases:
            continue

        latest = releases[0].get("tag_name")
        if not latest:
            continue

        previous = state.get(name)
        if previous and latest != previous:
            discord(
                f"{name.title()} Update: current={previous} latest={latest} {releases[0]['html_url']}",
                DISCORD_WEBHOOK_CHAIN_UPDATES,
            )

        state[name] = latest

    write_state("chain-updates", state)
    log.info("done")


if __name__ == "__main__":
    main()
