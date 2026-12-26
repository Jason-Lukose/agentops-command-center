#!/usr/bin/env bash
# Creates a local cluster called "agentops" and installs AgentOps in it, over
# HTTPS and behind a password. Remove it with: kind delete cluster --name agentops
set -euo pipefail
cd "$(dirname "$0")"
k() { kubectl --context kind-agentops "$@"; }
h() { helm --kube-context kind-agentops "$@"; }
step() { echo "[$(($(date +%s) - began))s] $*"; }
began=$(date +%s)
local_dir=$PWD/.local # Generated passwords and certificate. Ignored by Git.

if kind get clusters 2>/dev/null | grep -qx agentops; then
  echo "A cluster called agentops already exists. Remove it first: kind delete cluster --name agentops" >&2
  exit 1
fi

step "building images and creating the cluster"
for target in web worker migrate; do
  docker build --quiet --target "$target" --tag "agentops-$target:local" ../app >/dev/null
done &
build=$!
kind create cluster --name agentops --config kind/cluster.yaml --wait 90s --quiet
wait "$build"

step "copying images in and installing the gateway controller"
kind load docker-image --name agentops agentops-{web,worker,migrate}:local --quiet &
load=$!
h install eg oci://docker.io/envoyproxy/gateway-helm --version v1.10.1 \
  --namespace envoy-gateway-system --create-namespace --wait --timeout 10m >/dev/null
wait "$load"
k apply -f kind/gateway-class.yaml >/dev/null

step "creating the namespace and its Secrets"
k create namespace agentops >/dev/null
# The strictest built-in level. Pods that ask for too much are refused.
k label namespace agentops pod-security.kubernetes.io/enforce=restricted >/dev/null

rm -rf "$local_dir"; mkdir -m 700 "$local_dir"
umask 077
openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=agentops.localhost \
  -addext subjectAltName=DNS:agentops.localhost \
  -keyout "$local_dir/tls.key" -out "$local_dir/tls.crt" 2>/dev/null
openssl rand -hex 24 | tr -d '\n' >"$local_dir/postgres-password"
openssl rand -hex 24 | tr -d '\n' >"$local_dir/redis-password"
login=$(openssl rand -hex 12)
echo "demo:{SHA}$(printf %s "$login" | openssl dgst -binary -sha1 | base64)" >"$local_dir/.htpasswd"
printf 'user = "demo:%s"\ncacert = "%s"\n' "$login" "$local_dir/tls.crt" >"$local_dir/curl.conf"

k -n agentops create secret generic agentops-secrets \
  --from-file="$local_dir/postgres-password" --from-file="$local_dir/redis-password" >/dev/null
k -n agentops create secret tls agentops-tls --cert="$local_dir/tls.crt" --key="$local_dir/tls.key" >/dev/null
k -n agentops create secret generic agentops-users --from-file="$local_dir/.htpasswd" >/dev/null

step "helm install"
h install agentops chart -n agentops -f values-demo.yaml -f kind/values-local.yaml --wait --timeout 15m >/dev/null
k -n agentops wait --for=condition=Programmed gateway/agentops --timeout=60s >/dev/null
step "installed: https://agentops.localhost:8443  (login is in deploy/.local/curl.conf)"
