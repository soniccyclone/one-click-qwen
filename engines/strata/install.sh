#!/bin/bash
# Strata's image already contains the engine; its entrypoint downloads and prepares the model
# into /data on first start. All this does is put /data on the persistent disk.
set -euo pipefail
OQ_HOME=${OQ_HOME:-/workspace/oq}
mkdir -p "$OQ_HOME/strata"
if [ "$(readlink -f /data 2>/dev/null)" != "$OQ_HOME/strata" ]; then
  if mountpoint -q /data 2>/dev/null; then
    echo "strata: /data is already a mount; leaving it alone"
  else
    rm -rf /data
    ln -s "$OQ_HOME/strata" /data
  fi
fi
[ -x /opt/strata/entrypoint.sh ] || { echo "strata: this is not Strata's image (/opt/strata/entrypoint.sh missing)" >&2; exit 1; }
