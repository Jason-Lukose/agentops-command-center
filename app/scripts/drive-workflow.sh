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
run=$(api -H 'content-type: application/json' -H 'x-request-id: smoke-test' \
  -d "{\"workflowId\":\"$workflow\",\"input\":$input}" $base/runs | json 'd["run"]["id"]')

wait_for() {
  for _ in $(seq 120); do
    status=$(api "$base/runs/$run" | json 'd["run"]["status"]')
    [ "$status" = "$1" ] && { echo "ok: run is $1"; return; }
    [ "$status" != failed ] || break
    sleep 0.25
  done
  fail "run is $status, expected $1"
}
wait_for awaiting_approval
api -X POST -H 'content-type: application/json' -d '{}' "$base/runs/$run/approve" >/dev/null
wait_for succeeded
[ -z "${RUN_ID_FILE:-}" ] || echo "$run" > "$RUN_ID_FILE"
