#!/usr/bin/env bash

# `make halt` predates `make scale-down` and only knew how to delete a
# Deployment, which does nothing for the pods cosmos-operator runs (thornode,
# bifrost, gaia-daemon). Keep the familiar name and use the scale-down logic,
# which stops every kind of workload in place; `make scale-up` brings it back.
exec ./scripts/scale-down.sh
