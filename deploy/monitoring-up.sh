#!/usr/bin/env bash
# Installs Prometheus, Grafana, and KEDA into the kind-up.sh cluster and turns
# on monitoring and worker autoscaling in the release. Safe to run again.
# All three are free and open source, and need no account.
#
# Turning autoscaling on or off on a running release needs one extra step, which
# this script does (see hand_over_replicas). Without it the upgrade removes
# spec.replicas, and Kubernetes then runs 1 worker until KEDA reacts. To do it
# by hand, before "helm upgrade --set autoscaling.enabled=true":
#
#   kubectl get deployment agentops-worker -o jsonpath='{.spec.replicas}'
#   printf '{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"agentops-worker"},"spec":{"replicas":N}}' |
#     kubectl apply --server-side --field-manager=agentops-handover -f -
#
# To turn it off again, upgrade with worker.replicas and --force-conflicts.
set -euo pipefail
cd "$(dirname "$0")"
k() { kubectl --context kind-agentops "$@"; }
h() { helm --kube-context kind-agentops "$@"; }
step() { echo "[$(($(date +%s) - began))s] $*"; }
began=$(date +%s)
prometheus_stack=96.10.0
keda=2.21.2

k -n agentops get deployment agentops-worker >/dev/null || { echo "Run deploy/kind-up.sh first" >&2; exit 1; }

# Not "helm --wait": it gives up when a Deployment makes no progress for 10
# minutes, and one stalled image download can take longer.
ready() { # namespace, objects
  local namespace=$1; shift
  k -n "$namespace" wait --for=condition=Available "$@" --timeout=25m >/dev/null
}

step "installing kube-prometheus-stack $prometheus_stack"
k create namespace monitoring --dry-run=client -o yaml | k apply -f - >/dev/null
# Generated once, kept in the ignored .local directory, never printed.
if ! k -n monitoring get secret grafana-admin >/dev/null 2>&1; then
  (umask 077; mkdir -p .local; openssl rand -hex 16 | tr -d '\n' >.local/grafana-password)
  k -n monitoring create secret generic grafana-admin \
    --from-literal=user=admin --from-file=password=.local/grafana-password >/dev/null
fi
h upgrade --install monitoring kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts \
  --version $prometheus_stack -n monitoring -f monitoring/kube-prometheus-stack.yaml --timeout 25m >/dev/null

step "installing KEDA $keda"
h upgrade --install keda keda --repo https://kedacore.github.io/charts --version $keda \
  -n keda --create-namespace -f monitoring/keda.yaml --timeout 25m >/dev/null

step "waiting for both to be ready"
ready monitoring deployment --all
ready monitoring prometheus --all
ready keda deployment --all

# Makes a second owner of spec.replicas with the value it already has, so that
# the field stays when the chart stops setting it.
hand_over_replicas() {
  local replicas
  replicas=$(k -n agentops get deployment agentops-worker -o jsonpath='{.spec.replicas}')
  printf '{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"agentops-worker"},"spec":{"replicas":%s}}' "$replicas" |
    k -n agentops apply --server-side --field-manager=agentops-handover -f - >/dev/null
}
if ! k -n agentops get scaledobject agentops-worker >/dev/null 2>&1; then
  step "keeping the current worker count while autoscaling takes over"
  hand_over_replicas
fi

step "turning on monitoring and autoscaling in the release"
h upgrade agentops chart -n agentops --reset-then-reuse-values -f kind/values-monitoring.yaml \
  --wait --timeout 10m >/dev/null
k -n agentops wait --for=condition=Ready scaledobject/agentops-worker --timeout=90s >/dev/null

step "done"
cat <<'TEXT'
Grafana:    kubectl --context kind-agentops -n monitoring port-forward svc/monitoring-grafana 3001:80
            http://localhost:3001  user admin, password in deploy/.local/grafana-password
Prometheus: kubectl --context kind-agentops -n monitoring port-forward svc/monitoring-prometheus 9090:9090
TEXT
