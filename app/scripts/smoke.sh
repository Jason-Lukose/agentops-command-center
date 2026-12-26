#!/usr/bin/env bash
# Starts the real images on empty volumes and drives one workflow from start,
# through approval, to success. Uses port 3000, or PORT if
# it is set. Set KEEP=1 to leave it running.
set -euo pipefail
cd "$(dirname "$0")/.."

dc() { docker compose -f docker-compose.yml -f scripts/smoke.compose.yml --profile app "$@"; }
export PORT=${PORT:-3000}
base=http://127.0.0.1:$PORT/api
fail() { echo "FAIL: $*" >&2; dc logs --tail 20 web worker >&2; exit 1; }
trap '[ -n "${KEEP:-}" ] || dc down -v >/dev/null 2>&1' EXIT

dc down -v >/dev/null 2>&1
start=$(date +%s)
dc up -d --build --wait --quiet-pull >/dev/null 2>&1 || fail "the stack did not become healthy"
echo "ok: web and worker are ready on an empty database ($(($(date +%s) - start))s, including image build)"

./scripts/drive-workflow.sh "$base" || fail "the workflow did not succeed"

shared=$(dc logs --no-log-prefix worker | grep -c '"requestId":"smoke-test"' || true)
[ "$shared" -gt 0 ] || fail "the web request ID never reached the worker logs"
echo "ok: $shared worker log lines carry the web request ID"
