#!/usr/bin/env python3
"""Check for stuck outbound transactions and alert on those older than 12 hours."""

from common import (
    DISCORD_WEBHOOK_THORSEC,
    THORNODE_API,
    THORNODE_RPC,
    asset_usd_prices,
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

EXPLORER_URL = "https://runescan.io/tx"
MIN_ALERT_BLOCK_AGE = 7200  # ~12 hours
MAX_ALERT_BLOCK_AGE = 43200  # ~3 days

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


def get_height():
    status = http_get(f"{THORNODE_RPC}/status", timeout=10)
    return int(status["result"]["sync_info"]["latest_block_height"])


def main():
    log.info("checking for stuck outbounds...")

    seen = set(read_state("stuck-outbounds-seen", []))
    height = retry(get_height)
    prices = asset_usd_prices()

    outbounds = http_get(f"{THORNODE_API}/thorchain/queue/outbound")

    # collect current outbound hashes to prune stale seen entries
    current_hashes = {o["in_hash"] for o in outbounds or []}

    lines = []
    stuck_count = 0

    for outbound in outbounds or []:
        in_hash = outbound["in_hash"]
        if in_hash in seen:
            continue

        # zero hashes are placeholders and will return 400 from the API
        if not in_hash or all(c == "0" for c in in_hash):
            continue

        details = http_get(f"{THORNODE_API}/thorchain/tx/details/{in_hash}")

        if not details or "finalised_height" not in details:
            continue

        age = height - details["finalised_height"]
        if MIN_ALERT_BLOCK_AGE < age < MAX_ALERT_BLOCK_AGE:
            stuck_count += 1
            amount = int(outbound["coin"]["amount"]) / 1e8
            asset = outbound["coin"]["asset"]
            usd = amount * prices.get(asset, 0)
            lines.append(
                f"> - [Runescan Tx `{in_hash[:4]}...{in_hash[-4:]}`]"
                f"(<{EXPLORER_URL}/{in_hash}>) - `{amount} {asset}` (${usd:,.2f})"
            )
            seen.add(in_hash)

    log.info(f"{stuck_count} stuck outbounds found")

    if lines:
        lines = [
            "### Stuck Outbounds (12h)",
            f"> **Count:** {stuck_count}",
        ] + lines
        discord("\n".join(lines), DISCORD_WEBHOOK_THORSEC)

    # prune seen hashes no longer in the outbound queue
    seen &= current_hashes
    write_state("stuck-outbounds-seen", sorted(seen))


if __name__ == "__main__":
    main()
