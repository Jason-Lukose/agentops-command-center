#!/usr/bin/env bash
# Installs a second copy that uses databases outside the chart (K-07), with the
# gateway off. Uses the kind-up.sh cluster and removes what it made.
set -euo pipefail
cd "$(dirname "$0")"
k() { kubectl --context kind-agentops "$@"; }
fail() { echo "FAIL: $*" >&2; k -n agentops-ext get pods >&2; exit 1; }
forward=
trap '[ -z "$forward" ] || { kill "$forward"; wait "$forward"; } 2>/dev/null || true; k delete namespace agentops-ext customer-db --ignore-not-found --wait=false >/dev/null' EXIT

k create namespace customer-db >/dev/null
k create namespace agentops-ext >/dev/null
k label namespace agentops-ext pod-security.kubernetes.io/enforce=restricted >/dev/null
k -n customer-db apply -f kind/external-databases.yaml >/dev/null
k -n customer-db wait --for=condition=Ready pod --all --timeout=90s >/dev/null
k -n agentops-ext create secret generic agentops-secrets \
  --from-literal=database-url=postgresql://customer@postgres.customer-db:5432/customerdb \
  --from-literal=redis-url=redis://redis.customer-db:6379 >/dev/null
helm --kube-context kind-agentops install ext chart -n agentops-ext \
  -f values-external.yaml -f kind/values-local.yaml --set gateway.enabled=false --set demoData=true \
  --wait --timeout 5m >/dev/null || fail "helm install"

[ -z "$(k -n agentops-ext get statefulset,pvc -o name)" ] || fail "bundled databases were created"
k -n agentops-ext port-forward svc/ext-web 3100:80 >/dev/null 2>&1 &
forward=$!
for _ in $(seq 40); do curl -sf http://127.0.0.1:3100/api/health/ready | grep -q '"status":"ok"' && break; sleep 0.25; done
../app/scripts/drive-workflow.sh http://127.0.0.1:3100/api || fail "workflow"
echo "ok: a workflow succeeds with external PostgreSQL and Redis (K-07)"
