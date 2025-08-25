#!/bin/bash

case $TRON_NODE_TYPE in
  mocknet-fullnode)
    HEAP_SIZE=6g
    if [[ -n $TRON_SEED_NODE ]]; then
      sed -i "s/localhost:18888/$TRON_SEED_NODE/" $HOME/$TRON_NODE_TYPE.conf
    fi
    ;;
  mocknet-supernode)
    HEAP_SIZE=6g
    EXTRA_ARGS="--witness"
    ;;
  testnet-nile)
    HEAP_SIZE=16g
    ;;
  mainnet)
    HEAP_SIZE=24g
    ;;
  *)
    echo "TRON_NODE_TYPE: '$TRON_NODE_TYPE' not supported"
    exit 1
    ;;
esac

exec /usr/bin/java -Xmx"$HEAP_SIZE" -XX:+HeapDumpOnOutOfMemoryError \
  -Dlogback.configurationFile=/scripts/logback.xml \
  -jar FullNode.jar -c $TRON_NODE_TYPE.conf $EXTRA_ARGS
