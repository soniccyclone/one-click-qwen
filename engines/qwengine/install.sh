#!/bin/bash
# Build qwengine at the pinned commit and fetch its pinned abliterated model, reusing both when
# they are already in $OQ_HOME. Runs anywhere with an NVIDIA GPU (driver 580+) and apt.
# The model revision is pinned by qwengine's own runtime-manifest.json at that commit.
set -euo pipefail

OQ_HOME=${OQ_HOME:-/workspace/oq}
DIR=$OQ_HOME/qwengine
# The build is for one GPU generation, so a volume moved to another card rebuilds.
ARCH=${QWENGINE_CUDA_ARCH:-auto}
GPU=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1 | tr -c 'A-Za-z0-9\n' '_')
MARK=$DIR/.oq-installed-$QWENGINE_COMMIT-${GPU:-unknown}
export HOME=$OQ_HOME/home          # qwengine keeps its settings under ~/.config; keep them on the volume
mkdir -p "$HOME"

if [ -f "$MARK" ] && [ -x "$DIR/build-install/apps/qwengine-serve" ]; then
  echo "qwengine: build and model for $QWENGINE_COMMIT already present"
  exit 0
fi

export DEBIAN_FRONTEND=noninteractive
missing=""
for tool in git curl g++ python3; do command -v "$tool" >/dev/null || missing=1; done
if [ -n "$missing" ]; then
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends build-essential git curl ca-certificates python3 util-linux
fi

if [ ! -d "$DIR/.git" ]; then
  git clone --quiet https://github.com/satellitedown/qwengine "$DIR"
fi
git -C "$DIR" fetch --quiet origin
git -C "$DIR" checkout --quiet "$QWENGINE_COMMIT"

# auto lets qwengine pick the build for the card it finds (120a on an RTX 5090 or PRO 6000,
# 89 on an RTX 4090, 90a on an H100). The memory tier is 32g on any card with 30 GB or more,
# so a bigger card behaves like a 5090, and 24g below that. serve.sh sets the context and
# chunk size itself either way. No GPU performance profile is written: that is for a desktop
# driver, not a rented container.
VRAM_MIB=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -1 | tr -cd '0-9')
if [ "${VRAM_MIB:-99999}" -lt 30000 ]; then TIER=24g; else TIER=32g; fi
echo "qwengine: card ${GPU:-unknown}, ${VRAM_MIB:-?} MiB, memory tier $TIER"
cd "$DIR"
QWENGINE_CUDA_ARCH=$ARCH QWENGINE_VRAM_TIER=$TIER QWENGINE_GPU_PROFILE=0 \
  bash scripts/install.sh < /dev/null
touch "$MARK"
