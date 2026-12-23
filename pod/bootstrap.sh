#!/bin/bash
# Runs as the main process of the rented pod. RunPod-specific; the engine scripts are not.
#
# It starts sshd for the tunnel, installs and starts the chosen engine, then watches three
# things. When any of them trips it exits, and because the pod was created with
# restarts.policy=NEVER and terminateOnExit=true, exiting terminates the pod:
#   1. the model server died (after a short hold, or a long one with oq up --debug)
#   2. the session window is over            (OQ_DEADLINE, unix seconds)
#   3. nobody has been connected for a while (OQ_IDLE_MINUTES)
# So a pod cannot outlive its session even if the machine that started it disappears.
set -uo pipefail

ROOT=/workspace/oq
LOG=$ROOT/logs/bootstrap.log

# With a volume, insist that it is really mounted: a silent fallback to the pod's own disk
# would download the model again every time. OQ_STORAGE=disk asks for exactly that.
if [ "${OQ_STORAGE:-volume}" = volume ] && ! mountpoint -q /workspace; then
  echo "bootstrap: no volume mounted at /workspace; refusing to download models to a throwaway disk" >&2
  exit 1
fi
mkdir -p "$ROOT/logs" /opt/oq
exec > >(tee -a "$LOG") 2>&1
say() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*"; }
say "bootstrap: engine=$OQ_ENGINE context=$OQ_CONTEXT port=$OQ_PORT storage=${OQ_STORAGE:-volume}"

printf %s "$OQ_INSTALL_B64" | base64 -d > /opt/oq/install.sh
printf %s "$OQ_SERVE_B64"   | base64 -d > /opt/oq/serve.sh

# --- sshd, for the tunnel only ------------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive
need=""
command -v sshd >/dev/null || [ -x /usr/sbin/sshd ] || need="$need openssh-server"
command -v ss   >/dev/null || need="$need iproute2"
command -v curl >/dev/null || need="$need curl ca-certificates"
if [ -n "$need" ]; then
  say "bootstrap: installing$need"
  apt-get update -qq && apt-get install -y -qq --no-install-recommends $need || { say "bootstrap: apt failed"; exit 1; }
fi
mkdir -p /run/sshd /root/.ssh && chmod 700 /root/.ssh
# The key may only forward to the model server's port: no shell, no other forwarding.
printf 'restrict,port-forwarding,permitopen="127.0.0.1:%s",command="echo tunnel only" %s\n' \
  "$OQ_PORT" "$OQ_SSH_PUBKEY" > /root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys
ssh-keygen -A >/dev/null
/usr/sbin/sshd -o PasswordAuthentication=no -o PermitRootLogin=prohibit-password -o KbdInteractiveAuthentication=no \
  || { say "bootstrap: sshd failed to start"; exit 1; }
say "bootstrap: sshd is up"

# --- what we were given, for the log -------------------------------------------------------
gpu_report() {
  nvidia-smi --query-gpu=name,driver_version,memory.total,memory.used --format=csv,noheader 2>&1 | sed 's/^/gpu: /'
  nvidia-smi 2>&1 | grep -o 'CUDA Version: [0-9.]*' | sed 's/^/gpu: driver supports /'
  env | grep -E '^(NVIDIA_|CUDA_)' | sed 's/^/gpu: env /'
  echo "gpu: libcuda copies visible: $(ldconfig -p 2>/dev/null | grep -c 'libcuda\.so')"
}
# A failure does not end the pod at once: it holds for OQ_FAIL_HOLD seconds so the log can be
# read. `oq up --debug` sets that to the whole session, and `oq retry` asks for another go
# without giving the GPU back.
server=""; failed_at=""
failed() {
  say "bootstrap: FAILED: $*"
  gpu_report
  server=""; failed_at=$(date +%s)
  say "bootstrap: holding the pod for up to ${OQ_FAIL_HOLD:-120}s (oq retry tries again)"
}
run_engine() {
  failed_at=""
  say "bootstrap: installing $OQ_ENGINE (reuses what is already on the volume)"
  if ! bash /opt/oq/install.sh; then failed "install failed"; return; fi
  say "bootstrap: starting the model server"
  bash /opt/oq/serve.sh &
  server=$!
}
gpu_report

# --- the engine ---------------------------------------------------------------------------
run_engine

# --- watch --------------------------------------------------------------------------------
last_client=$(date +%s)
while sleep 5; do
  now=$(date +%s)
  if [ "$now" -ge "$OQ_DEADLINE" ]; then
    say "bootstrap: the session window is over; ending the pod"
    break
  fi
  if [ -e /opt/oq/retry ]; then
    rm -f /opt/oq/retry
    say "bootstrap: retry requested"
    if [ -n "$server" ]; then kill "$server" 2>/dev/null; wait "$server" 2>/dev/null; fi
    pkill -f qwengine-serve 2>/dev/null; pkill -f /opt/strata 2>/dev/null
    server=""
    run_engine
    last_client=$now
    continue
  fi
  if [ -n "$server" ] && ! kill -0 "$server" 2>/dev/null; then
    wait "$server"; code=$?
    failed "the model server exited with code $code"
    continue
  fi
  if [ -n "$failed_at" ]; then
    if [ $(( now - failed_at )) -ge "${OQ_FAIL_HOLD:-120}" ]; then
      say "bootstrap: the hold is over; ending the pod"
      exit 1
    fi
    continue
  fi
  if [ "$(ss -Htn state established '( sport = :22 )' 2>/dev/null | wc -l)" -gt 0 ]; then
    last_client=$now
  elif [ $(( now - last_client )) -ge $(( OQ_IDLE_MINUTES * 60 )) ]; then
    say "bootstrap: no client connected for $OQ_IDLE_MINUTES minutes; ending the pod"
    break
  fi
done
[ -n "$server" ] && kill "$server" 2>/dev/null
[ -n "$server" ] && wait "$server" 2>/dev/null
exit 0
