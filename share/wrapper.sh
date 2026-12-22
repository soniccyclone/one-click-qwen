#!/bin/sh
# oq: runs the one-click-qwen container for you. Print it again with: <image> wrapper
# Everything the tool remembers lives in the container volume "oq-data".
set -eu
IMAGE=${OQ_IMAGE:-ghcr.io/soniccyclone/one-click-qwen:latest}
PORT=${OQ_PORT:-8004}
if command -v podman >/dev/null 2>&1; then RT=podman; elif command -v docker >/dev/null 2>&1; then RT=docker
else echo "oq: needs podman or docker" >&2; exit 1; fi

tty=""; [ -t 0 ] && [ -t 1 ] && tty="-it"
set -- "$@"
extra=""
case "${1:-}" in
  up)
    # The tunnel listens inside the container; publish it on this machine only.
    extra="-p 127.0.0.1:$PORT:8004" ;;
  opencode)
    case " $* " in *" --write "*)
      mkdir -p "$HOME/.config/opencode"
      extra="-v $HOME/.config/opencode:/opencode:z -e OQ_OPENCODE_DIR=/opencode" ;;
    esac ;;
esac
# shellcheck disable=SC2086
exec $RT run --rm $tty --init -v oq-data:/data ${RUNPOD_API_KEY:+-e RUNPOD_API_KEY} $extra "$IMAGE" "$@"
