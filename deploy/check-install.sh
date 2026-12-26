#!/usr/bin/env bash
# Checks the install that kind-up.sh made: a workflow over HTTPS, the password,
# pod settings, network policies, and data surviving a database restart.
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=test/ready.sh
source test/ready.sh
k() { kubectl --context kind-agentops -n agentops "$@"; }
fail() { echo "FAIL: $*" >&2; k get pods >&2; exit 1; }
site=https://agentops.localhost:8443
auth=(-K .local/curl.conf)
run_file=$(mktemp); trap 'rm -f "$run_file"; k delete pod probe-app probe-other --ignore-not-found --wait=false >/dev/null' EXIT

# Envoy can need a moment to load a new route.
for _ in $(seq 60); do curl -sf "${auth[@]}" $site/api/health/ready >/dev/null && break; sleep 0.5; done
web_ready k || fail "a web pod cannot reach a database"

RUN_ID_FILE=$run_file ../app/scripts/drive-workflow.sh $site/api "${auth[@]}" || fail "workflow over HTTPS"
echo "ok: a workflow succeeds over HTTPS (K-06, K-12)"

code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
[ "$(code --cacert .local/tls.crt $site/api/runs)" = 401 ] || fail "no password should be 401"
[ "$(code --cacert .local/tls.crt -u "demo:$RANDOM" $site/api/runs)" = 401 ] || fail "wrong password should be 401"
redirect=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' http://agentops.localhost:8080/runs)
[[ "$redirect" == "301 https://agentops.localhost"* ]] || fail "plain HTTP answered: $redirect"
echo "ok: missing or wrong password gets 401, and plain HTTP redirects to HTTPS"

# K-09, on the pods that are really running.
bad=$(k get pods -l app.kubernetes.io/name=agentops -o json | jq -r '
  .items[] | select(.status.phase == "Running") | .metadata.name as $pod | .spec as $spec | .spec.containers[]
  | select((.resources.requests.cpu and .resources.requests.memory and .resources.limits.memory
      and .livenessProbe and .readinessProbe and .startupProbe
      and .securityContext.readOnlyRootFilesystem and (.securityContext.allowPrivilegeEscalation == false)
      and .securityContext.capabilities.drop == ["ALL"]
      and $spec.securityContext.runAsNonRoot and ($spec.automountServiceAccountToken == false)) | not) | $pod')
[ -z "$bad" ] || fail "missing settings on: $bad"
[ "$(k get pdb -o json | jq '[.items[] | select(.status.disruptionsAllowed == 1)] | length')" = 2 ] || fail "disruption budgets"
[ "$(k get namespace agentops -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" = restricted ] || fail "namespace is not restricted"
echo "ok: requests, memory limits, probes, budgets, and security contexts on every pod (K-09)"

for secret in postgres-password redis-password; do
  if helm --kube-context kind-agentops -n agentops get all agentops | grep -qF "$(cat .local/$secret)"; then
    fail "$secret is stored in the Helm release"
  fi
done
echo "ok: no password in the Helm release (K-10)"

# The same test from an app pod must succeed, or a blocked result proves nothing.
probe() { # name, component label
  k run "$1" --image=postgres@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93 --restart=Never \
    --labels="app.kubernetes.io/name=agentops,app.kubernetes.io/instance=agentops,app.kubernetes.io/component=$2" \
    --overrides='{"spec":{"automountServiceAccountToken":false,"securityContext":{"runAsNonRoot":true,"runAsUser":70,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"'"$1"'","image":"postgres@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93","securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}},"command":["sh","-c","for t in agentops-postgresql:5432 agentops-redis:6379; do r=blocked; for i in 1 2 3 4 5; do nc -z -w 1 ${t%:*} ${t#*:} && r=open && break; sleep 0.5; done; echo $t $r; done"]}]}}' >/dev/null
}
probe probe-app worker; probe probe-other something-else
k wait --for=jsonpath='{.status.phase}'=Succeeded pod/probe-app pod/probe-other --timeout=60s >/dev/null || fail "network probes did not finish"
[ "$(k logs probe-app | grep -c open)" = 2 ] || fail "an app pod cannot reach the databases: $(k logs probe-app)"
[ "$(k logs probe-other | grep -c blocked)" = 2 ] || fail "another pod can reach a database: $(k logs probe-other)"
echo "ok: only app pods reach PostgreSQL and Redis (K-13)"

redis() { k exec agentops-redis-0 -- redis-cli "$@"; }
[ "$(redis config get maxmemory-policy | tail -1)" = noeviction ] || fail "Redis eviction policy"
jobs_before=$(redis get bull:runs:id)
[ "$jobs_before" -gt 0 ] || fail "no jobs recorded in Redis"
k delete pod agentops-postgresql-0 agentops-redis-0 >/dev/null
k rollout status statefulset/agentops-postgresql --timeout=90s >/dev/null
k rollout status statefulset/agentops-redis --timeout=90s >/dev/null
[ "$(redis get bull:runs:id)" = "$jobs_before" ] || fail "Redis lost its data"
for _ in $(seq 60); do curl -sf "${auth[@]}" $site/api/health/ready | grep -q '"status":"ok"' && break; sleep 0.5; done
web_ready k || fail "a web pod did not reconnect after the restart"
curl -sf "${auth[@]}" "$site/api/runs/$(cat "$run_file")" | grep -q '"status":"succeeded"' || fail "PostgreSQL lost the run"
../app/scripts/drive-workflow.sh $site/api "${auth[@]}" >/dev/null || fail "workflow after the restart"
echo "ok: both databases kept their data after their pods were deleted, and a new run works (K-11)"
