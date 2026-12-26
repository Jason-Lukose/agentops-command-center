#!/usr/bin/env bash
# Proves docs/RUNBOOK.md on the kind-up.sh cluster with monitoring installed
# (monitoring-up.sh): injects each fault, waits for its alert, applies the
# documented fix, and confirms recovery and that the alert clears. The original
# release is restored even when this is interrupted.
#
#   ./check-runbook.sh                        every fault
#   ./check-runbook.sh stuck-queue redis-full:down    some, as name[:variant]
#
# PROMETHEUS=namespace/service:port   where Prometheus is
# ALERT_TIMEOUT, CLEAR_TIMEOUT        seconds, default 600 and 900
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=faults/lib.sh
source faults/lib.sh

prometheus=${PROMETHEUS:-monitoring/monitoring-prometheus:9090}
prom() { # API path
  local ns=${prometheus%%/*} service=${prometheus#*/}
  kubectl --context kind-agentops get --raw "/api/v1/namespaces/$ns/services/$service/proxy/api/v1/$1"
}
# "true" or "false". Anything else, such as no answer, is neither.
firing() {
  prom alerts | jq --arg name "$1" '[.data.alerts[] | select(.labels.alertname == $name and .state == "firing")] | length > 0'
}
alert_of() {
  case $1 in
    pods-not-starting) echo AgentOpsPodsNotStarting ;;
    stuck-queue) echo AgentOpsQueueStuck ;;
    database-down) echo AgentOpsDatabaseDown ;;
    redis-full) [ "${2:-}" = down ] && echo AgentOpsRedisDown || echo AgentOpsRedisFull ;;
    llm-failing) echo AgentOpsLlmFailing ;;
    failed-migration) echo AgentOpsMigrationFailed ;;
    *) return 1 ;;
  esac
}

current=
restore() {
  [ -z "$current" ] || { echo "restoring after $current"; "faults/$current.sh" restore && current=; }
}
clean_up() {
  local rc=$?
  set +e
  trap '' INT TERM # A second Ctrl-C must not leave the fault in place.
  restore || { echo "FAIL: could not restore. Run: deploy/faults/$current.sh restore" >&2; rc=1; }
  exit $rc
}
trap clean_up EXIT
trap 'exit 130' INT TERM

wait_alert() { # name, true|false, timeout, traffic?
  local end=$((SECONDS + $3))
  while [ "$(firing "$1" 2>/dev/null)" != "$2" ]; do
    [ "$SECONDS" -lt "$end" ] || return 1
    [ -z "${4:-}" ] || traffic_once
    sleep 5
  done
}

if [ $# -eq 0 ]; then
  set -- pods-not-starting stuck-queue database-down redis-full redis-full:down llm-failing failed-migration
fi

# Fail before touching anything if a name is wrong or an alert has no rule.
[ ! -e "$state" ] || fail "a fault is already injected ($state). Restore it first"
rules=$(prom rules | jq -r '.data.groups[].rules[] | select(.type == "alerting").name') ||
  fail "cannot reach Prometheus at $prometheus. Run monitoring-up.sh, or set PROMETHEUS"
for item in "$@"; do
  variant=
  case $item in *:*) variant=${item#*:} ;; esac
  alert=$(alert_of "${item%%:*}" "$variant") || fail "unknown fault: $item"
  grep -qx "$alert" <<<"$rules" || fail "Prometheus has no rule called $alert"
done

results=()
for item in "$@"; do
  name=${item%%:*} variant=
  case $item in *:*) variant=${item#*:} ;; esac
  alert=$(alert_of "$name" "$variant")
  echo "--- $item"
  wait_alert "$alert" false "${CLEAR_TIMEOUT:-900}" || fail "$alert is already firing"

  current=$name
  began=$SECONDS
  VARIANT=$variant "faults/$name.sh" inject
  echo "ok: fault injected"
  wait_alert "$alert" true "${ALERT_TIMEOUT:-600}" traffic || fail "$alert did not fire"
  fired=$((SECONDS - began))
  echo "ok: $alert fired ${fired}s after the injection began"

  fixing=$SECONDS
  "faults/$name.sh" fix
  "faults/$name.sh" recovered
  current=
  recovered=$((SECONDS - fixing))
  echo "ok: recovered ${recovered}s after the fix began"
  wait_alert "$alert" false "${CLEAR_TIMEOUT:-900}" || fail "$alert did not clear"
  cleared=$((SECONDS - fixing))
  echo "ok: $alert cleared ${cleared}s after the fix began"
  results+=("$item $alert ${fired}s ${recovered}s ${cleared}s")
done

echo
printf '%s\n' "fault alert fired-after recovered-after cleared-after" "${results[@]}" | column -t
