# Shared by the fault scripts, check-runbook.sh and exercise.sh. Sourced from
# deploy/. Only ever touches the kind cluster made by kind-up.sh.
# shellcheck shell=bash
# shellcheck source=../test/ready.sh
source test/ready.sh
k() { kubectl --context kind-agentops -n agentops "$@"; }
h() { helm --kube-context kind-agentops -n agentops "$@"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
site=https://agentops.localhost:8443
state=.local/fault # One fault at a time. Ignored by Git with the rest of .local.
input='{"ticket":{"subject":"Refund","body":"I was charged twice","customerId":"cust_1042"}}'

# Over the socket inside the pod, so no password is needed or shown.
db() { k exec agentops-postgresql-0 -- psql -U agentops -d agentops -v ON_ERROR_STOP=1 -qtAc "$1"; }
redis() { k exec agentops-redis-0 -- redis-cli "$@"; }

api() { curl -sf --max-time 10 -K .local/curl.conf "$@"; }
remember() { printf '%s' "$2" >"$state/$1"; }
recall() { cat "$state/$1" 2>/dev/null || true; }
revision() { h history agentops -o json | jq 'last.revision'; }

start_run() { # prints the new run's ID
  local workflow
  workflow=$(api $site/api/workflows | jq -re 'first(.workflows[] | select(.name | contains("Triage"))).id') || return 1
  api -H 'content-type: application/json' -d "{\"workflowId\":\"$workflow\",\"input\":$input}" $site/api/runs |
    jq -re .run.id
}
run_field() { api "$site/api/runs/$1" 2>/dev/null | jq -r ".run.$2 // empty" 2>/dev/null || true; }
approve() { api -X POST -H 'content-type: application/json' -d '{}' "$site/api/runs/$1/approve" >/dev/null 2>&1; }

# Approves a run when it pauses and waits for its final state.
finish_run() { # id
  local status=
  for _ in $(seq 360); do
    status=$(run_field "$1" status)
    case $status in
      awaiting_approval) approve "$1" || true ;;
      succeeded | failed | canceled) echo "$status"; return 0 ;;
    esac
    sleep 0.5
  done
  echo "${status:-unreadable}"
  return 1
}

# Runs that must survive the fault. recovered() checks every one.
track_runs() { # how many
  local id
  for _ in $(seq "$1"); do
    id=$(start_run) || fail "could not start a run before the fault"
    echo "$id" >>"$state/runs"
  done
}

# FAILED_OK=1: the fault itself can fail a run, which the app does not retry.
tracked_runs_finish() {
  local id status error total=0 failed=0
  [ -f "$state/runs" ] || return 0
  while read -r id; do
    total=$((total + 1))
    status=$(finish_run "$id" </dev/null) || fail "run $id is stuck: $status"
    [ "$status" != succeeded ] || continue
    error=$(run_field "$id" errorMessage)
    case "${FAILED_OK:-}$status$error" in
      1failed* | "failedMock provider transient failure"*) failed=$((failed + 1)) ;;
      *) fail "run $id ended as $status: $error" ;;
    esac
  done <"$state/runs"
  echo "ok: all $total runs caught by the fault reached a final state ($failed failed)"
}

new_workflow_succeeds() {
  local id status
  for _ in 1 2; do # The mock provider fails about 0.2% of runs on purpose.
    id=$(start_run) || fail "cannot start a new run"
    status=$(finish_run "$id") || true
    if [ "$status" = succeeded ]; then echo "ok: a new workflow run succeeds"; return; fi
  done
  fail "a new run ended as $status: $(run_field "$id" errorMessage)"
}

site_ready() {
  for _ in $(seq 120); do
    api $site/api/health/ready 2>/dev/null | jq -e '.status == "ok"' >/dev/null 2>&1 && {
      web_ready k || fail "a web pod cannot reach a database"
      return
    }
    sleep 1
  done
  fail "the site is not ready"
}
workloads_ready() {
  local part
  for part in web worker; do
    k rollout status "deployment/agentops-$part" --timeout=300s >/dev/null || fail "$part is not rolled out"
  done
}

# A little steady work, so that alerts that need traffic have it. Keeps at most
# 10 runs unfinished and approves only the runs it started itself.
traffic_once() {
  local id status active=0
  for status in queued running; do
    active=$((active + $(api "$site/api/runs?status=$status&limit=100" 2>/dev/null | jq '.runs | length' 2>/dev/null || echo 100)))
  done
  for id in $(api "$site/api/runs?status=awaiting_approval&limit=100" 2>/dev/null | jq -r '.runs[].id' 2>/dev/null); do
    grep -qx "$id" "$state/traffic" 2>/dev/null && approve "$id" || true
  done
  [ "$active" -ge 10 ] || { id=$(start_run 2>/dev/null) && echo "$id" >>"$state/traffic"; } || true
}

# Back to the release that was running before the fault.
rollback_release() {
  local rev
  rev=$(recall revision)
  [ -n "$rev" ] || fail "no revision was recorded"
  [ "$(revision)" != "$rev" ] || return 0
  echo "\$ helm rollback agentops $rev -n agentops --wait"
  h rollback agentops "$rev" --wait --timeout 5m >/dev/null || fail "helm rollback to revision $rev"
}

# Each fault script defines inject, fix and recovered, then calls this.
# fix is the runbook's fix. It is safe to run twice, or after half an injection.
# restore is fix followed by forgetting the fault.
fault_main() { # action
  local name
  name=$(basename "$0" .sh)
  case ${1:-} in
    inject)
      [ ! -e "$state" ] || fail "a fault is already injected. Restore it first: $state"
      [ -f .local/curl.conf ] || fail "run kind-up.sh first"
      [ "$(h status agentops -o json | jq -r .info.status)" = deployed ] || fail "the release is not healthy to begin with"
      workloads_ready
      site_ready
      mkdir -p "$state"
      remember name "$name"
      remember variant "${VARIANT:-}"
      remember revision "$(revision)"
      inject
      ;;
    fix | restore)
      [ "$(recall name)" = "$name" ] || { echo "nothing to fix: $name is not injected"; return 0; }
      VARIANT=$(recall variant)
      fix
      [ "$1" = fix ] || rm -rf "$state"
      ;;
    recovered)
      [ "$(recall name)" = "$name" ] || fail "$name is not injected"
      VARIANT=$(recall variant)
      recovered
      rm -rf "$state"
      ;;
    *) echo "usage: $0 inject|fix|recovered|restore" >&2; exit 2 ;;
  esac
}
