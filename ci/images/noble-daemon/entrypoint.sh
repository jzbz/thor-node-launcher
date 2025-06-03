#!/bin/sh

# initialize config
if [ ! -f "/root/.noble/config/app.toml" ]; then
  cp /etc/noble/app.toml /root/.noble/config/app.toml
fi

exec /nobled start --log_format json --rpc.laddr tcp://0.0.0.0:26657 --x-crisis-skip-assert-invariants "$@"
