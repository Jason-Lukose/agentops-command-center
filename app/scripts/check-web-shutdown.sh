#!/usr/bin/env bash
# Proves K-03 for the web process: a request in flight when the container is
# told to stop still gets its answer.
#
# The slow request is the real readiness check. "Redis" here accepts
# connections and never answers, so the check waits its full 2 seconds and then
# returns 200 "degraded". Expects agentops-web:local (scripts/check-images.sh).
set -euo pipefail
cd "$(dirname "$0")/.."

net=agentops-shutdown
fail() { echo "FAIL: $*" >&2; exit 1; }
cleanup() {
  docker rm -f $net-pg $net-silent $net-web >/dev/null 2>&1 || true
  docker network rm $net >/dev/null 2>&1 || true
  [ -z "${body:-}" ] || rm -f "$body"
}
trap cleanup EXIT
cleanup
body=$(mktemp)

docker network create $net >/dev/null
docker run -d --name $net-pg --network $net -e POSTGRES_PASSWORD=test postgres:16-alpine >/dev/null
docker run -d --name $net-silent --network $net --entrypoint node agentops-web:local \
  -e 'require("net").createServer(() => {}).listen(6379)' >/dev/null
docker run -d --name $net-web --network $net -p 127.0.0.1::3000 --read-only -e PROVIDER_MODE=mock \
  -e DATABASE_URL=postgresql://postgres:test@$net-pg/postgres -e REDIS_URL=redis://$net-silent:6379 \
  agentops-web:local >/dev/null
url=http://$(docker port $net-web 3000)

for _ in $(seq 60); do
  [ "$(curl -s -o /dev/null -w '%{http_code}' "$url/api/health/ready")" = 200 ] && break
  sleep 0.25
done

curl -s -o "$body" -w '%{http_code} %{time_total}\n' "$url/api/health/ready" >"$body.code" &
request=$!
sleep 0.7
start=$(date +%s)
docker stop --time 20 $net-web >/dev/null
stopped=$(($(date +%s) - start))
wait $request || fail "the request in flight was dropped"
read -r code seconds <"$body.code"; rm -f "$body.code"
exit_code=$(docker inspect $net-web --format '{{.State.ExitCode}}')

[ "$code" = 200 ] || fail "the request in flight got HTTP $code"
grep -q degraded "$body" || fail "unexpected body: $(cat "$body")"
[ "$exit_code" != 137 ] || fail "the container was killed instead of stopping by itself"
[ "$stopped" -lt 10 ] || fail "stopping took ${stopped}s"
! curl -s --max-time 2 "$url/api/health/live" >/dev/null || fail "still accepting requests"
echo "ok: request in flight finished with HTTP $code after ${seconds}s; container exited $exit_code in ${stopped}s"
