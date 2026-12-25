#!/bin/bash
# Start qwengine on localhost with an API key. Expects install.sh to have run.
set -euo pipefail
OQ_HOME=${OQ_HOME:-/workspace/oq}
export HOME=$OQ_HOME/home
cd "$OQ_HOME/qwengine"
export HOST=127.0.0.1 PORT=$OQ_PORT QWENGINE_CTX=$OQ_CONTEXT
export QWENGINE_PREFILL_CHUNK=${QWENGINE_PREFILL_CHUNK:-4096}
# On a 24 GB card (RTX 4090, 3090) the full 256K window only fits with 512-token prefill
# chunks, per qwengine's supported-GPU table. Reading a cold prompt is slower that way.
VRAM_MIB=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -1 | tr -cd '0-9')
if [ "${VRAM_MIB:-99999}" -lt 30000 ] && [ "$QWENGINE_CTX" -gt 131072 ]; then
  export QWENGINE_PREFILL_CHUNK=512
  echo "qwengine: ${VRAM_MIB} MiB card; using 512-token prefill chunks to fit $QWENGINE_CTX tokens of context"
fi
exec bash scripts/qwengine serve --kv "${QWENGINE_KV:-k8v8}" --api-key "$OQ_API_KEY"
