# gaia 28.0.0 wasm hotfix

Since Cosmos Hub height 32878318 (2026-09-08 17:11 UTC) the validator set runs an
unpublished `gaia v28.1.0` (see `/abci_info` on any public RPC) that rejects
`MsgStoreCode` and `MsgInstantiateContract`. The public `v28.0.0` accepts them, so
every node built from the public source forks at that height with
`CONSENSUS FAILURE: wrong Block.Header.AppHash`.

No source or binary for v28.1.0 has been published. These patches reproduce the
observable behaviour of the network's binary:

- `gaia-v28.0.0-disable-store-code.patch`: ante decorator right after
  `ConsumeGasForTxSizeDecorator` rejecting `MsgStoreCode` (also nested in
  `authz.MsgExec`) with `gaia` codespace, code 2 (`ErrUnauthorized`):
  `MsgStoreCode is temporarily disabled: unauthorized`.
- `wasmd-v0.60.8-disable-instantiate.patch`: wasmd msg server rejecting
  `MsgInstantiateContract` / `MsgInstantiateContract2` with the same error class:
  `MsgInstantiateContract is temporarily disabled: unauthorized`. This covers
  top-level, authz-nested and contract-initiated instantiation.

Verified against mainnet by `gaiad rollback` + re-execution: the AppHash and the
full tx results (code, codespace, gas_used) match the network at heights 32878318
(StoreCode tx `21FC588B…`, gas 2,590,821) and 32889227 (contract-initiated
instantiate in tx `0962AF71…`, gas 199,541).

Drop these patches and go back to a plain `version` file as soon as the official
v28.1.0 source is published.
