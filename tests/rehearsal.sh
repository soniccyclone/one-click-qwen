#!/bin/sh
# A whole session without renting anything: a fake RunPod API, a local sshd standing in for
# the pod, and a fake model server behind it. Checks that `oq up --yes` gets to "Ready",
# that the tunnel carries a request, and that stopping it terminates the pod.
#
#   sh tests/rehearsal.sh [path-to-oq]      needs sshd, python3 and curl
set -eu
OQ=${1:-$(dirname "$0")/../bin/oq}
HERE=$(cd "$(dirname "$0")" && pwd)
W=$(mktemp -d)
API=18700; SSHD=18722; ENGINE=18704; LOCAL=18705
pids=""
cleanup() { for p in $pids; do kill "$p" 2>/dev/null || true; done; rm -rf "$W"; }
trap cleanup EXIT

export OQ_DATA="$W/data" RUNPOD_API_KEY=test-key OQ_RUNPOD_URL="http://127.0.0.1:$API/v2"
OQ_SSH_USER=$(id -un)
export OQ_ENGINE_PORT=$ENGINE OQ_SSH_USER
mkdir -p "$OQ_DATA"
printf '(:datacenter "EU-RO-1" :volume-id "vol_test" :local-port %s)\n' "$LOCAL" > "$OQ_DATA/config.sexp"

# The "pod": an sshd that accepts the tool's own key, and a model server on localhost.
"$OQ" opencode > /dev/null                       # makes the engine key
"$OQ" up > "$W/dry-run.txt"                      # makes the ssh key; creates nothing
ssh-keygen -q -t ed25519 -N "" -f "$W/hostkey"
cp "$OQ_DATA/secrets/id_ed25519.pub" "$W/authorized_keys"; chmod 600 "$W/authorized_keys"
/usr/sbin/sshd -D -e -p $SSHD -h "$W/hostkey" -f /dev/null \
  -o ListenAddress=127.0.0.1 -o PidFile="$W/sshd.pid" -o AuthorizedKeysFile="$W/authorized_keys" \
  -o StrictModes=no -o UsePAM=no -o PasswordAuthentication=no 2> "$W/sshd.log" &
pids="$pids $!"
KEY=$(cat "$OQ_DATA/secrets/engine.key")
sed "s/^KEY = .*/KEY = \"$KEY\"/" "$HERE/fake-engine.py" > "$W/engine.py"
python3 "$W/engine.py" $ENGINE & pids="$pids $!"
python3 "$HERE/fake-runpod.py" $API $SSHD "$W/hostkey.pub" "$W/api.log" & pids="$pids $!"
sleep 1

fail() { echo "REHEARSAL FAILED: $*"; echo "--- oq output"; cat "$W/up.txt" 2>/dev/null; exit 1; }

grep -q "Nothing has been created" "$W/dry-run.txt" || fail "dry run did not say so"
[ ! -s "$W/api.log" ] || fail "the dry run called the API"

"$OQ" up --yes > "$W/up.txt" 2>&1 &
up=$!
i=0; until grep -q "^Ready in" "$W/up.txt" 2>/dev/null; do
  i=$((i+1)); [ $i -lt 90 ] || fail "never became ready"
  kill -0 $up 2>/dev/null || fail "oq up exited early"
  sleep 1
done
curl -fsS -H "Authorization: Bearer $KEY" "http://127.0.0.1:$LOCAL/v1/models" | grep -q fake-qwen4 \
  || fail "the tunnel did not carry a request"
grep -q "127.0.0.1" "$OQ_DATA/known_hosts" || fail "host key was not pinned"
"$OQ" status > "$W/status.txt"; grep -q "current session" "$W/status.txt" || fail "status does not show the session"
"$OQ" smoke > "$W/smoke.txt" 2>&1 || { cat "$W/smoke.txt"; fail "smoke test through its own tunnel"; }

# A second session (its own data directory) must neither see this pod as its own nor end it.
mkdir -p "$W/other"
OQ_DATA="$W/other" "$OQ" down > "$W/other-down.txt" 2>&1 || true
grep -q "This session has no pod" "$W/other-down.txt" || { cat "$W/other-down.txt"; fail "a second session claimed the first one's pod"; }
grep -q '"method": "DELETE"' "$W/api.log" && fail "a second session terminated the first one's pod"
kill -0 $up 2>/dev/null || fail "the first session did not survive a second session's oq down"

kill -TERM $up
wait $up || true
grep -q "is gone" "$W/up.txt" || fail "stopping did not confirm the pod was terminated"
grep -q '"method": "DELETE"' "$W/api.log" || fail "no terminate request was sent"
[ ! -e "$OQ_DATA/state.sexp" ] || fail "state was not cleared"
"$OQ" status | grep -q "No pods" || fail "a pod is still listed"
echo "REHEARSAL PASSED"; echo "--- oq up output"; cat "$W/up.txt"
