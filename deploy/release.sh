#!/usr/bin/env bash
# Publishes a release: images for two architectures, the chart with their digests
# filled in, SBOMs, and signatures. .github/workflows/release.yml runs these steps
# one job at a time.
#
#   release.sh check-version | build ARCH | manifest | sbom | chart | push-chart | sign |
#              verify | clean
#   release.sh rehearse       every step above against a throwaway local registry,
#                             with a temporary key. KEEP=1 leaves the registry up
#   release.sh install-test   install the rehearsed chart into a temporary cluster
#
# Settings: VERSION and REGISTRY (required), OUT (default dist/release).
# Signing uses GitHub's identity (keyless). A local registry needs COSIGN_KEY and
# COSIGN_PUB instead, and nothing is written to the public transparency log.
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "FAIL: $*" >&2; exit 1; }
OUT=${OUT:-dist/release}
COSIGN=${COSIGN:-cosign}
SOURCE_URL=${SOURCE_URL:-https://github.com/Jason-Lukose/agentops-command-center}
BUILDER=agentops-release
# Pinned: BuildKit 0.35.2 runs the build, Trivy 0.77.0 writes the SBOMs.
BUILDKIT=moby/buildkit:v0.35.2@sha256:806a47f64ca083ba5729962932a9a5221cce2caf09948e20e671161835091f0c
TRIVY=aquasec/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36
targets=(web worker migrate)

check_version() {
  [[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || fail "not a version: $VERSION"
  local field found
  for field in version appVersion; do
    found=$(awk -v f="$field:" '$1 == f { gsub(/"/, "", $2); print $2 }' deploy/chart/Chart.yaml)
    [ "$found" = "$VERSION" ] || fail "tag says $VERSION, but $field in deploy/chart/Chart.yaml is $found"
  done
  echo "ok: the tag matches Chart.yaml ($VERSION)"
}
command=${1:?which step?}
REHEARSAL=agentops-m5-registry
REGISTRY_IMAGE=registry@sha256:b16f50434f3fc0f545c4b340b166b0d80f229c027859729bff1407396d006586

case $command in
  rehearse | install-test)
    VERSION=$(awk '$1 == "version:" { print $2 }' deploy/chart/Chart.yaml)
    REGISTRY=localhost:5001
    export VERSION REGISTRY OUT=${OUT:-$PWD/dist/release}
    ;;
esac
: "${VERSION:?set VERSION, for example 0.1.0}"
[ "$command" != check-version ] || { check_version; exit; }

: "${REGISTRY:?set REGISTRY, for example ghcr.io/jason-lukose}"
plain=() # extra Helm flags for a registry without TLS
case $REGISTRY in
  localhost:* | 127.0.0.1:*) local_registry=1; plain=(--plain-http) ;;
  *)
    local_registry=
    [ "${GITHUB_ACTIONS:-}" = true ] || fail "only the release workflow publishes to $REGISTRY"
    ;;
esac
chart_repo=$REGISTRY/charts/agentops
mkdir -p "$OUT/digests" "$OUT/sbom"
tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT

build() { # amd64 or arm64
  local arch=${1:?which architecture?} target network=()
  check_version
  if ! docker buildx inspect $BUILDER >/dev/null 2>&1; then
    [ -z "$local_registry" ] || network=(--driver-opt network=host)
    docker buildx create --name $BUILDER --driver docker-container \
      --driver-opt "image=$BUILDKIT" ${network[@]+"${network[@]}"} >/dev/null
  fi
  for target in "${targets[@]}"; do
    docker buildx build --builder $BUILDER --quiet --platform "linux/$arch" --target "$target" \
      --label "org.opencontainers.image.source=$SOURCE_URL" \
      --label "org.opencontainers.image.version=$VERSION" \
      --output "type=image,name=$REGISTRY/agentops-$target,push-by-digest=true,name-canonical=true,push=true" \
      --metadata-file "$tmp/meta.json" app >/dev/null
    jq -er '."containerimage.digest"' "$tmp/meta.json" >"$OUT/digests/$target-$arch"
    echo "ok: pushed agentops-$target for $arch"
  done
}

digest_of() { docker buildx imagetools inspect "$1" --format '{{.Manifest.Digest}}'; }

manifest() {
  local target file refs
  # A published version never changes. The chart is what customers install.
  if helm show chart "oci://$chart_repo" --version "$VERSION" ${plain[@]+"${plain[@]}"} >/dev/null 2>&1; then
    fail "$VERSION is already published. Choose a new version"
  fi
  : >"$OUT/images.env"
  for target in "${targets[@]}"; do
    refs=()
    for file in "$OUT/digests/$target"-*; do
      refs+=("$REGISTRY/agentops-$target@$(cat "$file")")
    done
    docker buildx imagetools create --tag "$REGISTRY/agentops-$target:$VERSION" "${refs[@]}" >/dev/null 2>&1
    echo "$target=$(digest_of "$REGISTRY/agentops-$target:$VERSION")" >>"$OUT/images.env"
  done
  echo "ok: joined into one image per name:"
  sed 's/^/  /' "$OUT/images.env"
}

image_digest() { awk -F= -v n="$1" '$1 == n { print $2 }' "$OUT/images.env"; }

chart() {
  local target digest line
  check_version
  cp -R deploy/chart "$tmp/agentops"
  for target in "${targets[@]}"; do
    digest=$(image_digest "$target")
    [[ $digest == sha256:* ]] || fail "no digest for $target. Run manifest first"
    line="  $target: { repository: \"$REGISTRY/agentops-$target\", tag: \"\", digest: \"$digest\" }"
    sed "s|^  $target: { repository: agentops-$target, tag: \"\", digest: \"\" }\$|$line|" \
      "$tmp/agentops/values.yaml" >"$tmp/values.yaml"
    grep -qxF "$line" "$tmp/values.yaml" || fail "could not fill in the $target image in values.yaml"
    cp "$tmp/values.yaml" "$tmp/agentops/values.yaml"
  done
  helm package "$tmp/agentops" --destination "$OUT" >/dev/null
  echo "ok: chart packaged with the image digests filled in"
}

# The step that makes a version public, so it comes after everything else that can
# fail. Running it again with the same file continues; another file is refused.
push_chart() {
  local pushed digest
  if pushed=$(helm pull "oci://$chart_repo" --version "$VERSION" ${plain[@]+"${plain[@]}"} --destination "$tmp" 2>&1); then
    cmp -s "$tmp/agentops-$VERSION.tgz" "$OUT/agentops-$VERSION.tgz" ||
      fail "$VERSION is already published with other content. Choose a new version"
    echo "ok: this chart was already pushed, continuing"
  else
    pushed=$(helm push "$OUT/agentops-$VERSION.tgz" "oci://$REGISTRY/charts" ${plain[@]+"${plain[@]}"} 2>&1)
  fi
  digest=$(awk '$1 == "Digest:" { print $2 }' <<<"$pushed")
  [[ $digest == sha256:* ]] || fail "helm gave no digest: $pushed"
  echo "$digest" >"$OUT/chart.digest"
  echo "ok: chart published as $chart_repo@$digest"
}

# Every image we publish, one line per architecture: name, arch, manifest digest.
platforms() {
  local file name arch
  for file in "$OUT"/digests/*-*; do
    name=${file##*/}
    arch=${name##*-}
    name=${name%-*}
    docker buildx imagetools inspect --raw "$REGISTRY/agentops-$name@$(cat "$file")" |
      jq -er --arg n "$name" --arg a "$arch" \
        '.manifests[] | select(.platform.os == "linux" and .platform.architecture == $a) | "\($n) \($a) \(.digest)"'
  done
}

sbom() {
  local name arch digest ref
  platforms >"$OUT/platforms.txt"
  while read -r name arch digest; do
    ref=$REGISTRY/agentops-$name@$digest
    docker pull --quiet --platform "linux/$arch" "$ref" >/dev/null
    docker save "$ref" -o "$tmp/image.tar"
    docker run --rm -v agentops-trivy-cache:/root/.cache -v "$tmp:/scan:ro" "$TRIVY" image --quiet \
      --disable-telemetry --skip-version-check --format spdx-json --input /scan/image.tar |
      jq --arg name "$ref" '.name = $name' >"$OUT/sbom/agentops-$name-$arch.spdx.json"
    docker rmi "$ref" >/dev/null 2>&1 || true
  done <"$OUT/platforms.txt"
  # The worker is one bundled file, so its libraries only show in the lock file.
  docker run --rm -v "$PWD/app/package.json:/src/package.json:ro" \
    -v "$PWD/app/package-lock.json:/src/package-lock.json:ro" "$TRIVY" fs --quiet \
    --disable-telemetry --skip-version-check --format spdx-json /src \
    >"$OUT/sbom/agentops-app-dependencies.spdx.json"
  local file
  for file in "$OUT"/sbom/*.json; do
    jq -e '.spdxVersion and (.packages | length > 5)' "$file" >/dev/null || fail "${file##*/} is empty"
    echo "ok: ${file##*/}: $(jq '.packages | length' "$file") packages"
  done
}

key_flags() { # sign or verify
  if [ -n "$local_registry" ]; then
    : "${COSIGN_KEY:?a local registry needs COSIGN_KEY}" "${COSIGN_PUB:?and COSIGN_PUB}"
    if [ "$1" = sign ]; then
      flags=(--key "$COSIGN_KEY" --use-signing-config=false --tlog-upload=false)
    else
      flags=(--key "$COSIGN_PUB" --insecure-ignore-tlog=true)
    fi
  elif [ "$1" = sign ]; then
    flags=()
  else
    : "${IDENTITY:?set IDENTITY to the workflow that signed}"
    flags=(--certificate-identity "$IDENTITY"
      --certificate-oidc-issuer https://token.actions.githubusercontent.com)
  fi
}

sign() {
  local target name arch digest
  key_flags sign
  for target in "${targets[@]}"; do
    "$COSIGN" sign --yes ${flags[@]+"${flags[@]}"} --recursive "$REGISTRY/agentops-$target@$(image_digest "$target")"
  done
  "$COSIGN" sign --yes ${flags[@]+"${flags[@]}"} "$chart_repo@$(cat "$OUT/chart.digest")"
  while read -r name arch digest; do
    "$COSIGN" attest --yes ${flags[@]+"${flags[@]}"} --type spdxjson \
      --predicate "$OUT/sbom/agentops-$name-$arch.spdx.json" "$REGISTRY/agentops-$name@$digest"
    [ "$name" != worker ] || "$COSIGN" attest --yes ${flags[@]+"${flags[@]}"} --type spdxjson \
      --predicate "$OUT/sbom/agentops-app-dependencies.spdx.json" "$REGISTRY/agentops-$name@$digest"
  done <"$OUT/platforms.txt"
  echo "ok: images and chart signed, SBOMs attached"
}

verify() {
  local target name arch digest
  key_flags verify
  for target in "${targets[@]}"; do
    "$COSIGN" verify "${flags[@]}" "$REGISTRY/agentops-$target@$(image_digest "$target")" >/dev/null
    echo "ok: signature of agentops-$target"
  done
  "$COSIGN" verify "${flags[@]}" "$chart_repo@$(cat "$OUT/chart.digest")" >/dev/null
  echo "ok: signature of the chart"
  while read -r name arch digest; do
    "$COSIGN" verify-attestation "${flags[@]}" --type spdxjson "$REGISTRY/agentops-$name@$digest" >/dev/null
    echo "ok: SBOM attestation of agentops-$name ($arch)"
  done <"$OUT/platforms.txt"
}

rehearse() {
  local key_dir published
  "$COSIGN" version >/dev/null 2>&1 || fail "cosign is needed. Set COSIGN to its path"
  case $OUT in */dist/release) rm -rf "${OUT:?}" ;; esac
  mkdir -p "$OUT/digests" "$OUT/sbom"
  docker rm -f $REHEARSAL >/dev/null 2>&1 || true
  docker run -d --name $REHEARSAL -p 127.0.0.1:5001:5000 "$REGISTRY_IMAGE" >/dev/null
  key_dir=$tmp/keys
  mkdir "$key_dir"
  (cd "$key_dir" && COSIGN_PASSWORD= "$COSIGN" generate-key-pair >/dev/null 2>&1)
  export COSIGN_PASSWORD= COSIGN_KEY=$key_dir/cosign.key COSIGN_PUB=$key_dir/cosign.pub
  cp "$COSIGN_PUB" "$OUT/rehearsal.pub" # The private key is removed with $tmp.

  # Each step runs on its own, the way the workflow's jobs do.
  local step
  for step in "build amd64" "build arm64" manifest sbom chart push-chart push-chart sign verify; do
    echo "== $step"
    # shellcheck disable=SC2086
    deploy/release.sh $step || fail "step failed: $step"
  done

  echo "== the published chart"
  helm pull "oci://$chart_repo" --version "$VERSION" --plain-http --destination "$tmp" >/dev/null 2>&1
  published=$(helm template agentops "$tmp/agentops-$VERSION.tgz" -f deploy/values-demo.yaml |
    awk '$1 == "image:" { print $2 }' | sort -u)
  echo "$published" | sed 's/^/  /'
  ! grep -qv '@sha256:' <<<"$published" || fail "an image is not pinned by digest"
  echo "ok: every image in the published chart is pinned by digest"
  if deploy/release.sh manifest >"$tmp/again" 2>&1; then fail "a published version was published again"; fi
  grep -q 'already published' "$tmp/again" || fail "unexpected: $(cat "$tmp/again")"
  echo "ok: publishing $VERSION a second time is refused"
  mkdir "$tmp/other"
  cp "$OUT/agentops-$VERSION.tgz" "$tmp/other/"
  echo changed >>"$tmp/other/agentops-$VERSION.tgz"
  mkdir -p "$tmp/other/digests" "$tmp/other/sbom"
  if OUT=$tmp/other deploy/release.sh push-chart >"$tmp/again" 2>&1; then fail "a different chart replaced a published one"; fi
  grep -q 'other content' "$tmp/again" || fail "unexpected: $(cat "$tmp/again")"
  echo "ok: a different chart with the same version is refused"

  echo "== a changed image"
  local ref=$REGISTRY/agentops-web:$VERSION
  "$COSIGN" verify --key "$COSIGN_PUB" --insecure-ignore-tlog=true "$ref" >/dev/null 2>&1 ||
    fail "the untouched image does not verify"
  # Someone replaces the image behind the tag with a slightly different one.
  printf 'FROM %s\nLABEL changed=yes\n' "$REGISTRY/agentops-web@$(image_digest web)" |
    docker buildx build --builder $BUILDER --quiet --platform linux/amd64 --provenance=false \
      --output "type=image,name=$ref,push=true" - >/dev/null
  if "$COSIGN" verify --key "$COSIGN_PUB" --insecure-ignore-tlog=true "$ref" >"$tmp/verify" 2>&1; then
    fail "a changed image passed verification"
  fi
  echo "ok: verification of the changed image fails:"
  grep -m1 -i 'error' "$tmp/verify" | sed 's/^/  /'
  "$COSIGN" verify --key "$COSIGN_PUB" --insecure-ignore-tlog=true \
    "$REGISTRY/agentops-web@$(image_digest web)" >/dev/null 2>&1 || fail "the signed digest stopped verifying"
  echo "ok: the signed digest, which the chart uses, still verifies"

  deploy/release.sh clean
  [ -n "${KEEP:-}" ] || docker rm -f -v $REHEARSAL >/dev/null
}

# Installs the chart that rehearse published, pulling our images from the local
# registry by digest. No gateway: this tests the published references.
install_test() {
  local cluster=agentops-release node=agentops-release-control-plane forward= config=$tmp/kubeconfig
  docker inspect $REHEARSAL >/dev/null 2>&1 || fail "run 'KEEP=1 release.sh rehearse' first"
  ! kind get clusters 2>/dev/null | grep -x $cluster >/dev/null || fail "cluster $cluster already exists"
  trap '[ -z "${forward:-}" ] || kill "$forward" 2>/dev/null; kind delete cluster --name agentops-release --kubeconfig "${tmp:?}/kubeconfig" >/dev/null 2>&1; docker rm -f -v agentops-m5-registry >/dev/null 2>&1; rm -rf "${tmp:?}"' EXIT
  k() { kubectl --kubeconfig "$config" -n agentops "$@"; }

  # containerd is told to read certs.d, where the local registry is named.
  printf '%s\n' 'kind: Cluster' 'apiVersion: kind.x-k8s.io/v1alpha4' 'containerdConfigPatches:' \
    '  - |-' '    [plugins."io.containerd.cri.v1.images".registry]' '      config_path = "/etc/containerd/certs.d"' \
    >"$tmp/cluster.yaml"
  kind create cluster --name $cluster --config "$tmp/cluster.yaml" --kubeconfig "$config" --wait 90s --quiet \
    --image "$(awk '$1 == "image:" { print $2 }' deploy/kind/cluster.yaml)"
  docker network connect kind $REHEARSAL
  docker exec $node sh -c "grep -q certs.d /etc/containerd/config.toml" || fail "containerd ignores certs.d"
  docker exec $node mkdir -p /etc/containerd/certs.d/localhost:5001
  printf '[host."http://%s:5000"]\n' $REHEARSAL |
    docker exec -i $node cp /dev/stdin /etc/containerd/certs.d/localhost:5001/hosts.toml

  kubectl --kubeconfig "$config" create namespace agentops >/dev/null
  kubectl --kubeconfig "$config" label namespace agentops pod-security.kubernetes.io/enforce=restricted >/dev/null
  k create secret generic agentops-secrets \
    --from-literal=postgres-password="$(openssl rand -hex 24)" \
    --from-literal=redis-password="$(openssl rand -hex 24)" >/dev/null
  helm --kubeconfig "$config" install agentops "oci://$chart_repo" --version "$VERSION" --plain-http \
    -n agentops --set existingSecret=agentops-secrets,demoData=true,gateway.enabled=false \
    --wait --timeout 10m >/dev/null 2>&1 || { k get pods; k get events | tail; fail "install failed"; }

  k get pods -o json | jq -r '.items[].spec | (.initContainers // []) + .containers | .[].image' | sort -u | sed 's/^/  /'
  [ "$(k get pods -o json | jq '[.items[].spec.containers[].image | select(contains("@sha256:") | not)] | length')" = 0 ] ||
    fail "a pod runs an image without a digest"
  k port-forward service/agentops-web 3188:80 >/dev/null 2>&1 &
  forward=$!
  for _ in $(seq 60); do curl -sf http://127.0.0.1:3188/api/health/ready | grep -q '"status":"ok"' && break; sleep 0.5; done
  app/scripts/drive-workflow.sh http://127.0.0.1:3188/api || fail "workflow on the released chart"
  echo "ok: the published chart installs by digest and runs a workflow"
}

case $command in
  rehearse) rehearse ;;
  install-test) install_test ;;
  build) build "${2:-}" ;;
  manifest | chart | sbom | sign | verify) "$command" ;;
  push-chart) push_chart ;;
  clean) docker buildx rm $BUILDER >/dev/null 2>&1 || true ;;
  *) fail "unknown step: $command" ;;
esac
