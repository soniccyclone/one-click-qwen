#!/bin/bash
# Start Strata through its own container entrypoint, which reads these settings from the
# environment (FAMILY, MODEL, KV, DRAFTING, VISION and PARALLEL come from profile.sexp).
set -euo pipefail
export CONTEXT=$OQ_CONTEXT PORT=$OQ_PORT API_KEY=$OQ_API_KEY
exec /opt/strata/entrypoint.sh run
