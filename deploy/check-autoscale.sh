#!/usr/bin/env bash
# Puts a backlog on the queue and checks that KEDA adds workers, removes them
# again while runs are still arriving, and that no run is lost. Needs
# monitoring-up.sh.
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=test/lib.sh
source test/lib.sh

require_healthy
setting() { k get scaledobject agentops-worker -o jsonpath="{.spec.$1}"; }
min=$(setting minReplicaCount)
max=$(setting maxReplicaCount)
[ "$max" -gt "$min" ] || fail "maxReplicas must be above minReplicas"
replicas() { k get deployment agentops-worker -o jsonpath='{.spec.replicas}'; }
ready() { k get deployment agentops-worker -o json | jq '.status.readyReplicas // 0'; }
# Pods on their way out still finish a step, so wait until they are gone too.
pods() { k get pods -l app.kubernetes.io/component=worker -o name | grep -c .; }
wait_until() { # seconds, what, command
  local end=$((SECONDS + $1)) what=$2
  shift 2
  until "$@"; do
    [ $SECONDS -lt $end ] || fail "timed out waiting for $what (replicas $(replicas), ready $(ready))"
    sleep 1
  done
}
at_min() { [ "$(replicas)" = "$min" ] && [ "$(pods)" = "$min" ]; }
above_min() { [ "$(ready)" -gt "$min" ]; }
at_max() { [ "$(ready)" = "$max" ]; }
wait_until 180 "$min workers before the start" at_min
echo "ok: the queue is quiet and there are $min workers (min $min, max $max)"

# A trickle that runs the whole time, so runs are active while workers leave.
node load.mjs --rate 1 --max-active 4 --status-file "$tmp/trickle" >"$tmp/trickle.json" 2>"$tmp/trickle.log" &
trickle_pid=$!
report() { jq -r "$1" "$2"; }

began=$SECONDS
node load.mjs --rate 10 --max-active 50 --status-file "$tmp/status" >"$tmp/load.json" &
load_pid=$!
wait_until 90 "more than $min ready workers" above_min
echo "ok: $(($(ready))) workers ready $((SECONDS - began))s after the load began"
wait_until 90 "$max ready workers" at_max
echo "ok: $max workers ready after $((SECONDS - began))s, with $(load_value .unfinished) runs unfinished"

stopped=$SECONDS
stop_load || fail "a run was lost or failed, or a health check failed, while workers were added"
echo "ok: backlog done $((SECONDS - stopped))s after the load stopped: $(report .accepted "$tmp/load.json") runs, $(report .succeeded "$tmp/load.json") succeeded, $(report '.lost | length' "$tmp/load.json") lost"

before=$(jq .accepted "$tmp/trickle")
[ "$(replicas)" -gt "$min" ] || fail "the workers were already removed, so scaling down was not watched"
wait_until 240 "the workers to return to $min" at_min
echo "ok: back to $min workers $((SECONDS - stopped))s after the load stopped"
during=$(($(jq .accepted "$tmp/trickle") - before))
[ "$during" -gt 0 ] || fail "no run arrived while workers were removed"

rc=0
kill -TERM "$trickle_pid"
wait "$trickle_pid" || rc=$?
cat "$tmp/trickle.log" >&2
[ $rc = 0 ] || fail "a run was lost or failed, or a health check failed, while workers were removed"
echo "ok: $during runs arrived while workers were removed, and all $(report .accepted "$tmp/trickle.json") of the steady runs reached a final state, $(report '.lost | length' "$tmp/trickle.json") lost"
echo "ok: $(report .health.total "$tmp/trickle.json") health checks, $(report .health.failed "$tmp/trickle.json") failed"
