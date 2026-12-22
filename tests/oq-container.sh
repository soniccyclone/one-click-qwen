#!/bin/sh
# Stands in for bin/oq in tests/rehearsal.sh, running the built image instead:
#   OQ_IMAGE=oq:dev sh tests/rehearsal.sh tests/oq-container.sh
# Uses the host network so the container can reach the fakes on 127.0.0.1.
exec podman run --rm --init --network host --userns=keep-id --user "$(id -u):$(id -g)" -v "$OQ_DATA:/data:z" \
  -e RUNPOD_API_KEY -e OQ_RUNPOD_URL -e OQ_ENGINE_PORT -e OQ_SSH_USER "${OQ_IMAGE:-oq:dev}" "$@"
