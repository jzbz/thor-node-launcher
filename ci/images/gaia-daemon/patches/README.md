# gaia 28.0.0 wasm hotfix

Since Cosmos Hub height 32878318 (2026-09-08 17:11 UTC) the validator set runs an
unpublished `gaia v28.1.0` (`/abci_info` reports it; `node_info` shows commit
`a6efd269…` with an **unmodified** wasmd v0.60.8) that rejects wasm code upload and
instantiation. The public `v28.0.0` accepts them, so every node built from the public
source diverges at that height with `CONSENSUS FAILURE: wrong Block.Header.AppHash`.

No source or binary for v28.1.0 has been published. These patches reproduce the
observable behaviour of the network's binary, fingerprinted with `/check_tx` and
`/simulate` probes against public v28.1.0 nodes:

- `gaia-v28.0.0-disable-wasm-msgs.patch`: ante decorator placed right after
  `GovVoteDecorator` (skipped in simulate mode) rejecting `MsgStoreCode`,
  `MsgInstantiateContract`, `MsgInstantiateContract2`, `MsgStoreAndInstantiateContract`
  and `MsgStoreAndMigrateContract`, also when nested in `authz.MsgExec`, with
  codespace `gaia` code 2 (`ErrUnauthorized`): `Msg… is temporarily disabled: unauthorized`.
  Gas of a rejected tx is exactly `10 * len(tx_bytes) + 4471` (+1042 with a memo),
  matching the network.
- `wasmd-v0.60.8-disable-wasm-msgs.patch`: the same five messages rejected at the entry
  of wasmd's msg server (the network does it in a gaia-side wrapper; gas-equivalent),
  covering contract-initiated and governance-executed calls that bypass the ante.

Verified against mainnet: `gaiad rollback` + re-execution reproduced the network's
AppHash and full tx results (code, codespace, gas_used) at heights 32878318
(`MsgStoreCode`, gas 2,590,821) and 32889227 (contract-initiated instantiate,
gas 199,541); 28/28 rejections observed on chain between 32878318 and 32895250
matched; and a differential `/check_tx` probe set (23 tx shapes: every wasm message,
authz-nested, multi-msg, memo, gov vote ordering) returns identical
`(code, codespace, gas_used)` on this build and on public v28.1.0 nodes.

Drop these patches and go back to a plain `version` file as soon as the official
v28.1.0 source is published.
