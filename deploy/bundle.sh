#!/usr/bin/env bash
# Makes one archive holding everything an install needs without internet access:
# the chart, the gateway controller's chart, every image, checksums, and
# install.sh. One processor architecture per archive.
#
#   deploy/bundle.sh                        for this computer's architecture
#   PLATFORM=linux/amd64 deploy/bundle.sh
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "FAIL: $*" >&2; exit 1; }
case $(uname -m) in arm64 | aarch64) arch=arm64 ;; *) arch=amd64 ;; esac
PLATFORM=${PLATFORM:-linux/$arch}
arch=${PLATFORM#linux/}
OUT=${OUT:-$PWD/dist}
VERSION=$(awk '$1 == "version:" { print $2 }' deploy/chart/Chart.yaml)
name=agentops-offline-$VERSION-linux-$arch

# The gateway controller and the proxy it starts, both pinned. The proxy digest is
# the default written into Envoy Gateway 1.10.1 (api/v1alpha1/shared_types.go).
GATEWAY_VERSION=v1.10.1
GATEWAY_CHART_SHA256=dfbd40989c21e3a75434e45c5bbf0ecd4cdf5a05443861eaa4f1d80782cc3148
GATEWAY_IMAGE=docker.io/envoyproxy/gateway@sha256:2a44052a88f02ae07e693543b19f88a8b800e6487433b9ec63d3eefff05cf9fd
PROXY_IMAGE=docker.io/envoyproxy/envoy@sha256:09ca6f2140a61ad8df11779a4a30d52b48433d444466328494f9188c9c35eded

tmp=$(mktemp -d)
tags=()
clean_up() {
  [ ${#tags[@]} -eq 0 ] || docker rmi "${tags[@]}" >/dev/null 2>&1 || true
  rm -rf "${tmp:?}"
}
trap clean_up EXIT
dir=$tmp/$name
mkdir -p "$dir/images" "$dir/charts" "$OUT"
: >"$dir/images.txt"

add() { # name in the target registry, local tag
  docker save "$2" -o "$dir/images/$1.tar"
  echo "$1 $2" >>"$dir/images.txt"
  echo "ok: $1"
}

# One build at a time: Docker has little memory on a laptop.
for target in web worker migrate; do
  tag=agentops-bundle/$target:$VERSION
  docker build --quiet --platform "$PLATFORM" --provenance=false --target "$target" --tag "$tag" app >/dev/null
  tags+=("$tag")
  add "agentops-$target" "$tag"
done

pinned() { # repository name and digest from the chart's values
  awk -v db="$1" '
    $0 ~ "^  " db ":$" { inside = 1; next }
    inside && /^  [a-z]/ { exit }
    inside && $1 == "repository:" { repo = $2 }
    inside && $1 == "digest:" { digest = $2 }
    END { if (repo != "" && digest ~ /^sha256:/) print repo "@" digest }' deploy/chart/values.yaml
}

# A multi-architecture reference is resolved to the one manifest for PLATFORM, so
# the archive holds complete images that can be pushed anywhere.
mirror() { # name, repository@digest
  local repo=${2%@*} raw digest tag=agentops-bundle/$1:$VERSION
  raw=$(docker buildx imagetools inspect --raw "$2")
  digest=$(jq -r --arg a "$arch" \
    '.manifests[]? | select(.platform.os == "linux" and .platform.architecture == $a) | .digest' <<<"$raw" | head -1)
  [ -n "$digest" ] || fail "$2 has no image for $PLATFORM"
  docker pull --quiet --platform "$PLATFORM" "$repo@$digest" >/dev/null
  docker tag "$repo@$digest" "$tag"
  tags+=("$tag")
  add "$1" "$tag"
}
postgres=$(pinned postgresql)
redis=$(pinned redis)
[ -n "$postgres" ] && [ -n "$redis" ] || fail "database images are not pinned in values.yaml"
mirror postgres "$postgres"
mirror redis "$redis"
mirror envoy-gateway "$GATEWAY_IMAGE"
mirror envoy-proxy "$PROXY_IMAGE"

helm package deploy/chart --destination "$dir/charts" >/dev/null
helm pull oci://docker.io/envoyproxy/gateway-helm --version "$GATEWAY_VERSION" --destination "$dir/charts" >/dev/null 2>&1
echo "$GATEWAY_CHART_SHA256  $dir/charts/gateway-helm-$GATEWAY_VERSION.tgz" | shasum -a 256 -c - >/dev/null ||
  fail "the gateway chart is not the expected file"
echo "ok: both charts"

cp deploy/offline/install.sh deploy/offline/README.md "$dir/"
cp deploy/values-demo.yaml "$dir/"
# The same folders as in the repository, so that links and commands still work.
mkdir "$dir/docs" "$dir/deploy"
cp docs/INSTALL.md docs/OPERATIONS.md docs/RUNBOOK.md docs/VULNERABILITIES.md "$dir/docs/"
cp deploy/backup.sh deploy/restore.sh "$dir/deploy/"
git rev-parse HEAD >"$dir/COMMIT" 2>/dev/null || true
(cd "$dir" && find . -type f ! -name SHA256SUMS | sed 's|^\./||' | LC_ALL=C sort |
  while read -r file; do shasum -a 256 "$file"; done >SHA256SUMS)

tar -C "$tmp" -czf "$OUT/$name.tar.gz" "$name"
(cd "$OUT" && shasum -a 256 "$name.tar.gz" >"$name.tar.gz.sha256")
echo "ok: $OUT/$name.tar.gz ($(($(wc -c <"$OUT/$name.tar.gz") / 1000000)) MB)"
