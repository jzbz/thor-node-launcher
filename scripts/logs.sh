#!/usr/bin/env bash

source ./scripts/core.sh

get_node_info_short
get_node_service

case $SERVICE in
  midgard | midgard-timescaledb)
    kubectl logs -f -n "$NAME" sts/"$SERVICE"
    ;;
  thornode | bifrost | gaia-daemon)
    kubectl logs -f -n "$NAME" "$SERVICE"-0
    ;;
  ethereum-daemon)
    menu ethereum-daemon ethereum-daemon ethereum-daemon-beacon
    kubectl logs -f -n "$NAME" deploy/ethereum-daemon -c "$MENU_SELECTED"
    ;;
  monero-daemon)
    menu monero-daemon monero-daemon monero-daemon-wallet
    kubectl logs -f -n "$NAME" deploy/monero-daemon -c "$MENU_SELECTED"
    ;;
  *)
    kubectl logs -f -n "$NAME" deploy/"$SERVICE"
    ;;
esac
exit 0
