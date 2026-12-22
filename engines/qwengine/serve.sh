#!/bin/bash
# Start qwengine on localhost with an API key. Expects install.sh to have run.
set -euo pipefail
OQ_HOME=${OQ_HOME:-/workspace/oq}
export HOME=$OQ_HOME/home
cd "$OQ_HOME/qwengine"
export HOST=127.0.0.1 PORT=$OQ_PORT QWENGINE_CTX=$OQ_CONTEXT
export QWENGINE_PREFILL_CHUNK=${QWENGINE_PREFILL_CHUNK:-4096}
exec bash scripts/qwengine serve --kv "${QWENGINE_KV:-k8v8}" --api-key "$OQ_API_KEY"
