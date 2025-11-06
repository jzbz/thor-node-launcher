#!/usr/bin/env bash

source ./scripts/core.sh

get_node_net
get_node_name

bifrost_exec curl http://127.0.0.1:6040/status/scanner
