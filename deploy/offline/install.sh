#!/usr/bin/env bash
# Installs AgentOps from this bundle into a cluster with no internet access.
# Loads the images, pushes them to your own registry, and installs the chart with
# each image pinned to the digest your registry reports. See README.md.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)

usage() {
  cat >&2 <<'USAGE'
install.sh --registry HOST[:PORT][/PATH] [options]
  --registry R       where this computer pushes the images
  --pull-registry R  the same registry as the cluster sees it, if different
  --gateway          also install the gateway controller and the class "eg"
  --values FILE      install AgentOps with these settings (repeatable)
  --namespace NAME   default: agentops
  --kubeconfig FILE  default: your current one
USAGE
  exit 2
}
fail() { echo "FAIL: $*" >&2; exit 1; }

registry= pull= gateway= namespace=agentops values=() kube=()
while [ $# -gt 0 ]; do
  case $1 in
    --registry) registry=${2:?}; shift 2 ;;
    --pull-registry) pull=${2:?}; shift 2 ;;
    --gateway) gateway=1; shift ;;
    --values) values+=(--values "${2:?}"); shift 2 ;;
    --namespace) namespace=${2:?}; shift 2 ;;
    --kubeconfig) kube=(--kubeconfig "${2:?}"); shift 2 ;;
    *) usage ;;
  esac
done
[ -n "$registry" ] || usage
pull=${pull:-$registry}
for tool in docker helm kubectl; do command -v $tool >/dev/null || fail "$tool is not installed"; done

if command -v sha256sum >/dev/null; then check=(sha256sum); else check=(shasum -a 256); fi
(cd "$here" && "${check[@]}" -c SHA256SUMS >/dev/null) || fail "a file in the bundle is damaged or changed"
echo "ok: every file matches its checksum"

version=
digests=()
while read -r name local_tag; do
  version=${local_tag##*:}
  docker load --quiet --input "$here/images/$name.tar" >/dev/null
  docker tag "$local_tag" "$registry/$name:$version"
  out=$(docker push "$registry/$name:$version") || fail "could not push $name"
  digest=$(sed -n 's/.*digest: \(sha256:[a-f0-9]\{64\}\).*/\1/p' <<<"$out" | tail -1)
  [ -n "$digest" ] || fail "no digest after pushing $name"
  digests+=("$name=$digest")
  echo "ok: pushed $name"
done <"$here/images.txt"
digest_of() {
  local entry
  for entry in "${digests[@]}"; do
    [ "${entry%%=*}" != "$1" ] || { echo "${entry#*=}"; return; }
  done
  fail "the bundle has no image $1"
}

# Written where you run this from, so an upgrade or a later helm command can reuse it.
image_values=$PWD/agentops-images.yaml
{
  echo "images:"
  for pair in web:agentops-web worker:agentops-worker migrate:agentops-migrate postgresql:postgres redis:redis; do
    echo "  ${pair%:*}: { repository: \"$pull/${pair#*:}\", digest: \"$(digest_of "${pair#*:}")\" }"
  done
} >"$image_values"
echo "ok: image settings written to $image_values"

if [ -n "$gateway" ]; then
  helm ${kube[@]+"${kube[@]}"} upgrade --install eg "$here"/charts/gateway-helm-*.tgz \
    --namespace envoy-gateway-system --create-namespace --wait --timeout 10m \
    --set "global.images.envoyGateway.image=$pull/envoy-gateway@$(digest_of envoy-gateway)" >/dev/null
  # The controller would otherwise start its proxy from the internet.
  kubectl ${kube[@]+"${kube[@]}"} apply -f - >/dev/null <<YAML
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata: { name: offline, namespace: envoy-gateway-system }
spec:
  provider:
    type: Kubernetes
    kubernetes:
      envoyDeployment:
        container:
          image: $pull/envoy-proxy@$(digest_of envoy-proxy)
---
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata: { name: eg }
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
  parametersRef: { group: gateway.envoyproxy.io, kind: EnvoyProxy, name: offline, namespace: envoy-gateway-system }
YAML
  echo "ok: gateway controller installed"
fi

if [ ${#values[@]} -gt 0 ]; then
  helm ${kube[@]+"${kube[@]}"} upgrade --install agentops "$here/charts/agentops-$version.tgz" \
    --namespace "$namespace" "${values[@]}" --values "$image_values" --wait --timeout 15m >/dev/null
  echo "ok: AgentOps $version installed in namespace $namespace"
fi
