#!/usr/bin/env bash
# Proves K-23: the offline bundle installs into a cluster with no internet access
# and runs a workflow with the mock provider.
#
#   deploy/check-offline.sh [bundle.tar.gz]   builds the bundle if none is given
#
# Creates its own cluster, "agentops-offline", and its own registry, and removes
# only those. It never touches your kubectl context. KEEP=1 leaves them running.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=test/ready.sh
source deploy/test/ready.sh

cluster=agentops-offline
node=$cluster-control-plane
registry=agentops-offline-registry
push=localhost:5002/agentops      # the registry from this computer
pull=registry.offline:5000/agentops # and from the cluster
site=https://agentops.localhost:9443
fail() { echo "FAIL: $*" >&2; exit 1; }

# The cluster needs about 1.5 GB. Refuse to squeeze a running one.
total=$(docker info --format '{{.MemTotal}}')
used=$(docker stats --no-stream --format '{{.MemUsage}}' | awk '{
  v = $1 + 0
  if ($1 ~ /GiB/) v *= 1073741824; else if ($1 ~ /MiB/) v *= 1048576; else if ($1 ~ /KiB/) v *= 1024
  sum += v } END { printf "%.0f", sum }')
free_mb=$(((total - used) / 1048576))
[ "$free_mb" -ge 2560 ] || fail "only $free_mb MB of Docker memory is free. 2560 MB are needed"
echo "ok: $free_mb MB of Docker memory is free"
! kind get clusters 2>/dev/null | grep -x $cluster >/dev/null || fail "a cluster called $cluster already exists"

tmp=$(mktemp -d)
config=$tmp/kubeconfig
made_cluster= made_registry=
clean_up() {
  local rc=$? image
  set +e
  if [ -z "${KEEP:-}" ]; then
    [ -z "$made_cluster" ] || kind delete cluster --name agentops-offline --kubeconfig "${tmp:?}/kubeconfig" >/dev/null 2>&1
    [ -z "$made_registry" ] || docker rm -f -v agentops-offline-registry >/dev/null 2>&1
    for image in $(docker images --format '{{.Repository}}:{{.Tag}}' | grep -E "^($push|agentops-bundle)/"); do
      docker rmi "$image" >/dev/null 2>&1
    done
    rm -rf "${tmp:?}"
  else
    echo "kept: cluster $cluster, registry $registry, kubeconfig $config"
  fi
  exit $rc
}
trap clean_up EXIT
trap 'exit 130' INT TERM

bundle=${1:-}
if [ -z "$bundle" ]; then
  OUT=$tmp/dist deploy/bundle.sh
  bundle=$(ls "$tmp"/dist/*.tar.gz)
fi
(cd "$(dirname "$bundle")" && shasum -a 256 -c "$(basename "$bundle").sha256" >/dev/null) || fail "bad archive checksum"
mkdir "$tmp/unpacked"
tar -C "$tmp/unpacked" -xzf "$bundle"
dir=$(echo "$tmp"/unpacked/*)

echo "== creating the cluster and a registry beside it"
cat >"$tmp/cluster.yaml" <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
containerdConfigPatches: # Read certs.d, where the offline registry is named.
  - |-
    [plugins."io.containerd.cri.v1.images".registry]
      config_path = "/etc/containerd/certs.d"
nodes:
  - role: control-plane
    image: $(awk '$1 == "image:" { print $2 }' deploy/kind/cluster.yaml)
    extraPortMappings:
      - { containerPort: 30443, hostPort: 9443, listenAddress: 127.0.0.1 }
YAML
made_cluster=1
kind create cluster --name $cluster --config "$tmp/cluster.yaml" --kubeconfig "$config" --wait 120s --quiet
made_registry=1
docker run -d --name $registry --network kind -p 127.0.0.1:5002:5000 \
  registry@sha256:b16f50434f3fc0f545c4b340b166b0d80f229c027859729bff1407396d006586 >/dev/null
registry_ip=$(docker inspect $registry --format '{{.NetworkSettings.Networks.kind.IPAddress}}')
docker exec $node grep -q certs.d /etc/containerd/config.toml || fail "containerd ignores certs.d"
docker exec $node mkdir -p /etc/containerd/certs.d/registry.offline:5000
printf '[host."http://%s:5000"]\n' "$registry_ip" |
  docker exec -i $node cp /dev/stdin /etc/containerd/certs.d/registry.offline:5000/hosts.toml

k() { kubectl --kubeconfig "$config" "$@"; }
app() { k -n agentops "$@"; }

# The probes use an image the node already has, so nothing has to be pulled.
probe_image=$(docker exec $node crictl images -o json |
  jq -r '[.images[].repoTags[]? | select(test("local-path-helper"))][0] // empty')
[ -n "$probe_image" ] || fail "no probe image on the node"
# It has bash and no other tool, so waiting and timing out are done in bash.
k run probe --image="$probe_image" --image-pull-policy=Never --restart=Never \
  --command -- bash -c 'read -t 3600 <> <(:)' >/dev/null
k wait --for=condition=Ready pod/probe --timeout=60s >/dev/null || { k describe pod probe | tail -15; fail "the probe pod did not start"; }

# A TCP connection to an address from the node and from a pod, and a name lookup
# from the node. The probe pod's image cannot look names up; see below for pods.
node_net() { docker exec $node timeout 6 bash -c '</dev/tcp/1.1.1.1/443' >/dev/null 2>&1; }
node_dns() { docker exec $node timeout 6 getent hosts registry-1.docker.io >/dev/null 2>&1; }
# shellcheck disable=SC2016 # Expanded inside the pod.
connect='(exec 3<>"/dev/tcp/$1/443") & p=$!
  (read -t 5 <> <(:); kill $p) >/dev/null 2>&1 & watchdog=$!
  wait $p; result=$?; kill $watchdog 2>/dev/null; exit $result'
pod_net() { k exec probe -- bash -c "$connect" probe 1.1.1.1 >/dev/null 2>&1; }

echo "== before the block, to show that the probes can succeed"
for probe in node_net pod_net node_dns; do
  $probe || fail "$probe fails before the block, so a later failure would prove nothing"
  echo "ok: $probe succeeds"
done

echo "== cutting the cluster off"
subnet=$(docker network inspect kind | jq -r '.[0].IPAM.Config[] | select(.Subnet | contains(":") | not) | .Subnet')
gateway=$(docker network inspect kind | jq -r '.[0].IPAM.Config[] | select(.Subnet | contains(":") | not) | .Gateway')
# The mangle table runs before the filter table, so no rule that Kubernetes adds
# later can let traffic through. Only the cluster's own networks stay reachable:
# not the Docker gateway (its DNS and any proxy) and not Docker's resolver.
docker exec $node sh -euc "
  iptables -t mangle -N OFFLINE
  iptables -t mangle -A OFFLINE -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
  iptables -t mangle -A OFFLINE -d 127.0.0.11 -j DROP
  iptables -t mangle -A OFFLINE -d $gateway -j DROP
  for net in 127.0.0.0/8 $subnet 10.244.0.0/16 10.96.0.0/16; do
    iptables -t mangle -A OFFLINE -d \$net -j RETURN
  done
  iptables -t mangle -A OFFLINE -j DROP
  iptables -t mangle -I OUTPUT -j OFFLINE
  iptables -t mangle -I FORWARD -j OFFLINE
  # The same for everything pods send, before any address is rewritten. Without
  # this, their DNS queries are redirected to Docker's resolver inside the node
  # and never reach FORWARD.
  iptables -t mangle -I PREROUTING -s 10.244.0.0/16 -j OFFLINE
  ip6tables -t mangle -I OUTPUT ! -o lo -j DROP
  ip6tables -t mangle -I FORWARD -j DROP
"
for probe in node_net pod_net node_dns; do
  ! $probe || fail "$probe still succeeds: the cluster is not offline"
  echo "ok: $probe fails"
done
! docker exec $node timeout 20 crictl pull docker.io/library/alpine:3 >/dev/null 2>&1 || fail "the node can still pull images"
echo "ok: the node cannot pull an image from the internet"
k delete pod probe --wait=false >/dev/null

echo "== installing from the bundle"
k create namespace agentops >/dev/null
k label namespace agentops pod-security.kubernetes.io/enforce=restricted >/dev/null
umask 077
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=agentops.localhost \
  -addext subjectAltName=DNS:agentops.localhost -keyout "$tmp/tls.key" -out "$tmp/tls.crt" 2>/dev/null
login=$(openssl rand -hex 12)
echo "demo:{SHA}$(printf %s "$login" | openssl dgst -binary -sha1 | base64)" >"$tmp/.htpasswd"
printf 'user = "demo:%s"\ncacert = "%s"\nresolve = "agentops.localhost:9443:127.0.0.1"\n' \
  "$login" "$tmp/tls.crt" >"$tmp/curl.conf"
k -n agentops create secret generic agentops-secrets \
  --from-literal=postgres-password="$(openssl rand -hex 24)" \
  --from-literal=redis-password="$(openssl rand -hex 24)" >/dev/null
k -n agentops create secret tls agentops-tls --cert="$tmp/tls.crt" --key="$tmp/tls.key" >/dev/null
k -n agentops create secret generic agentops-users --from-file="$tmp/.htpasswd" >/dev/null

(cd "$tmp" && "$dir/install.sh" --registry $push --pull-registry $pull --kubeconfig "$config" --gateway)
# Only for this test cluster: kind has no load balancer, so use a fixed node port.
k -n envoy-gateway-system patch envoyproxy offline --type merge -p '{"spec":{"provider":{"kubernetes":
  {"envoyService":{"type":"NodePort","patch":{"type":"StrategicMerge","value":{"spec":{"ports":
  [{"port":443,"nodePort":30443}]}}}}}}}}' >/dev/null
(cd "$tmp" && "$dir/install.sh" --registry $push --pull-registry $pull --kubeconfig "$config" \
  --values "$dir/values-demo.yaml") || { k -n agentops get pods; k -n agentops get events | tail; fail "install failed"; }
k -n agentops wait --for=condition=Programmed gateway/agentops --timeout=120s >/dev/null

# A pod from a bundled image, which can look names up. An in-cluster name must
# resolve, or a failed outside lookup would prove nothing.
late=$(awk -F'"' '/postgresql:/ { print $2 "@" $4 }' "$tmp/agentops-images.yaml")
k run late --image="$late" --restart=Never --command -- sleep 600 >/dev/null
k wait --for=condition=Ready pod/late --timeout=60s >/dev/null || fail "the second probe pod did not start"
k exec late -- nslookup kubernetes.default.svc.cluster.local >/dev/null 2>&1 || fail "DNS does not work in the cluster at all"
! k exec late -- timeout 10 nslookup example.com >/dev/null 2>&1 || fail "a pod can resolve an internet name"
! k exec late -- nc -z -w 5 1.1.1.1 443 >/dev/null 2>&1 || fail "a pod can reach the internet"
echo "ok: a pod resolves cluster names, but no internet name, and cannot connect out"
k delete pod late --wait=false >/dev/null

echo "== running a workflow"
for _ in $(seq 120); do curl -sf -K "$tmp/curl.conf" $site/api/health/ready >/dev/null && break; sleep 0.5; done
web_ready app || fail "a web pod cannot reach a database"
app/scripts/drive-workflow.sh $site/api -K "$tmp/curl.conf" || fail "workflow in the offline cluster"

# Nothing may have come from anywhere but the registry beside the cluster.
running=$(k get pods -A -o json | jq -r '.items[]
  | select(.metadata.namespace == "agentops" or .metadata.namespace == "envoy-gateway-system")
  | (.spec.initContainers // []) + .spec.containers | .[].image' | sort -u)
echo "$running" | sed 's/^/  /'
! grep -v "^$pull/.*@sha256:" <<<"$running" || fail "a pod uses an image from somewhere else"
node_net && fail "the block is gone" || true
for file in docs/INSTALL.md docs/OPERATIONS.md docs/RUNBOOK.md deploy/backup.sh deploy/restore.sh; do
  [ -s "$(find "$tmp/unpacked" -path "*/$file")" ] || fail "the bundle has no $file"
done
echo "ok: the bundle installed and ran a workflow with no internet access (K-23)"
