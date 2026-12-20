# decred-daemon image

Builds a single-container `dcrd` full node with `--txindex` and mandatory HTTPS TLS (`rpc.cert`) for THORChain's Bifrost Decred client.

## Build

```bash
cd ci/images/decred-daemon
docker build -t decred-daemon:$(cat version) .
```
