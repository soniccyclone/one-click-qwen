#!/bin/bash
# Runs as the main process of the rented pod. RunPod-specific; the engine scripts are not.
#
# It starts sshd for the tunnel, installs and starts the chosen engine, then watches three
# things. When any of them trips it exits, and because the pod was created with
# restarts.policy=NEVER and terminateOnExit=true, exiting terminates the pod:
#   1. the model server died
#   2. the session window is over            (OQ_DEADLINE, unix seconds)
#   3. nobody has been connected for a while (OQ_IDLE_MINUTES)
# So a pod cannot outlive its session even if the machine that started it disappears.
set -uo pipefail

ROOT=/workspace/oq
LOG=$ROOT/logs/bootstrap.log

if ! mountpoint -q /workspace; then
  echo "bootstrap: no volume mounted at /workspace; refusing to download models to a throwaway disk" >&2
  exit 1
fi
mkdir -p "$ROOT/logs" /opt/oq
exec > >(tee -a "$LOG") 2>&1
say() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*"; }
say "bootstrap: engine=$OQ_ENGINE context=$OQ_CONTEXT port=$OQ_PORT"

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
# A failure holds the pod briefly so the log can be read (and, with a longer hold, the pod
# inspected) before it deletes itself.
fail_and_hold() {
  say "bootstrap: FAILED: $*"
  gpu_report
  say "bootstrap: holding the pod for ${OQ_FAIL_HOLD:-120}s before it ends"
  sleep "${OQ_FAIL_HOLD:-120}"
  exit 1
}
gpu_report

# --- the engine ---------------------------------------------------------------------------
say "bootstrap: installing $OQ_ENGINE (reuses what is already on the volume)"
if ! bash /opt/oq/install.sh; then
  fail_and_hold "install failed"
fi
say "bootstrap: starting the model server"
bash /opt/oq/serve.sh &
server=$!

# --- watch --------------------------------------------------------------------------------
last_client=$(date +%s)
while sleep 20; do
  now=$(date +%s)
  if ! kill -0 "$server" 2>/dev/null; then
    wait "$server"; code=$?
    fail_and_hold "the model server exited with code $code"
  fi
  if [ "$now" -ge "$OQ_DEADLINE" ]; then
    say "bootstrap: the session window is over; ending the pod"
    break
  fi
  if [ "$(ss -Htn state established '( sport = :22 )' 2>/dev/null | wc -l)" -gt 0 ]; then
    last_client=$now
  elif [ $(( now - last_client )) -ge $(( OQ_IDLE_MINUTES * 60 )) ]; then
    say "bootstrap: no client connected for $OQ_IDLE_MINUTES minutes; ending the pod"
    break
  fi
done
kill "$server" 2>/dev/null
wait "$server" 2>/dev/null
exit 0
