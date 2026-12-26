#!/usr/bin/env bash
# Drives the demo triage workflow from start, through approval, to success.
# Usage: drive-workflow.sh <api base URL> [extra curl arguments]
# Shared by smoke.sh (Compose) and deploy/check-install.sh (Kubernetes).
set -euo pipefail
base=$1; shift
curl_args=("$@")
api() { curl -sf --max-time 10 ${curl_args[@]+"${curl_args[@]}"} "$@"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
json() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }

workflow=$(api $base/workflows | json 'next(w["id"] for w in d["workflows"] if "Triage" in w["name"])')
input='{"ticket":{"subject":"Refund","body":"I was charged twice","customerId":"cust_1042"}}'
# The mock provider fails some calls on purpose, and about 1 run in 400 uses up
# its retries. Only that exact error earns one more run.
retried=
start() {
  run=$(api -H 'content-type: application/json' -H 'x-request-id: smoke-test' \
    -d "{\"workflowId\":\"$workflow\",\"input\":$input}" $base/runs | json 'd["run"]["id"]')
}
wait_for() { # returns 1 if the run has to be started again
  local status= error body
  for _ in $(seq 120); do
    body=$(api "$base/runs/$run")
    status=$(json 'd["run"]["status"]' <<<"$body")
    [ "$status" = "$1" ] && { echo "ok: run is $1"; return; }
    [ "$status" != failed ] || break
    sleep 0.25
  done
  error=$(json 'd["run"].get("errorMessage") or ""' <<<"$body")
  if [ "$status" = failed ] && [ -z "$retried" ] && [[ "$error" == "Mock provider transient failure"* ]]; then
    echo "the mock provider failed this run on purpose, so trying once more"
    retried=1
    return 1
  fi
  fail "run is $status, expected $1${error:+: $error}"
}
finish() {
  wait_for awaiting_approval || return 1
  api -X POST -H 'content-type: application/json' -d '{}' "$base/runs/$run/approve" >/dev/null || fail "approve"
  wait_for succeeded
}
start
finish || { start; finish; }
[ -z "${RUN_ID_FILE:-}" ] || echo "$run" > "$RUN_ID_FILE"
