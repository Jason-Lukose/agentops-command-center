#!/usr/bin/env bash
# Starts the real images on empty volumes and drives one workflow from start,
# through approval, to success. Needs port 3000. Set KEEP=1 to leave it running.
set -euo pipefail
cd "$(dirname "$0")/.."

dc() { docker compose -f docker-compose.yml -f scripts/smoke.compose.yml --profile app "$@"; }
base=http://127.0.0.1:3000/api
fail() { echo "FAIL: $*" >&2; dc logs --tail 20 web worker >&2; exit 1; }
json() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }
trap '[ -n "${KEEP:-}" ] || dc down -v >/dev/null 2>&1' EXIT

dc down -v >/dev/null 2>&1
start=$(date +%s)
dc up -d --build --wait --quiet-pull >/dev/null 2>&1 || fail "the stack did not become healthy"
echo "ok: web and worker are ready on an empty database ($(($(date +%s) - start))s, including image build)"

workflow=$(curl -sf $base/workflows | json 'next(w["id"] for w in d["workflows"] if "Triage" in w["name"])')
input='{"ticket":{"subject":"Refund","body":"I was charged twice","customerId":"cust_1042"}}'
run=$(curl -sf -H 'content-type: application/json' -H 'x-request-id: smoke-test' \
  -d "{\"workflowId\":\"$workflow\",\"input\":$input}" $base/runs | json 'd["run"]["id"]')

wait_for() {
  for _ in $(seq 120); do
    status=$(curl -sf "$base/runs/$run" | json 'd["run"]["status"]')
    [ "$status" = "$1" ] && { echo "ok: run is $1"; return; }
    [ "$status" != failed ] || break
    sleep 0.25
  done
  fail "run is $status, expected $1"
}
wait_for awaiting_approval
curl -sf -X POST -H 'content-type: application/json' -d '{}' "$base/runs/$run/approve" >/dev/null
wait_for succeeded

shared=$(dc logs --no-log-prefix worker | grep -c '"requestId":"smoke-test"' || true)
[ "$shared" -gt 0 ] || fail "the web request ID never reached the worker logs"
echo "ok: $shared worker log lines carry the web request ID"
