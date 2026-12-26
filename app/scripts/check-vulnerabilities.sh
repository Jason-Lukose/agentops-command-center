#!/usr/bin/env bash
# Fails on any HIGH or CRITICAL finding that has no recorded decision (K-21).
#
#   check-vulnerabilities.sh            build and scan web, worker, and migrate,
#                                       and scan the database images the chart pins
#                                       and the gateway images the bundle ships
#   check-vulnerabilities.sh IMAGE...   scan only these images, from their registry
#
# Settings: TAG (tag for the images built here, default "scan"), PLATFORM (for
# images pulled from a registry, default this computer's), and IGNORE_FILE.
# Decisions: .trivyignore.yaml and docs/VULNERABILITIES.md.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)

# Trivy 0.77.0, by digest. Attackers moved and replaced Trivy tags in March 2026
# (CVE-2026-33634). docs/VULNERABILITIES.md says how this digest was verified.
TRIVY=aquasec/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36

# Decisions about other people's images apply to those only, so they can never
# hide the same finding in an image we build. An app decision goes in the second file.
their_ignore=${IGNORE_FILE:-$root/.trivyignore.yaml}
app_ignore=${IGNORE_FILE:-$root/.trivyignore.app.yaml}
TAG=${TAG:-scan}
case $(uname -m) in arm64 | aarch64) arch=arm64 ;; *) arch=amd64 ;; esac
PLATFORM=${PLATFORM:-linux/$arch}

fail() { echo "FAIL: $*" >&2; exit 1; }

# A decision needs a reason, an end date, and a line in the readable record.
for file in "$root/.trivyignore.yaml" "$root/.trivyignore.app.yaml"; do
  [ -f "$file" ] || continue
  bad=$(awk '
    function done_entry() { if (id != "" && !(said && until)) print id }
    $1 == "-" && $2 == "id:" { done_entry(); id = $3; said = until = 0 }
    $1 == "statement:" && NF > 1 { said = 1 }
    $1 == "expired_at:" && $2 ~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}$/ { until = 1 }
    END { done_entry() }' "$file")
  [ -z "$bad" ] || fail "no statement or expired_at in $file: $bad"
  for id in $(awk '$1 == "-" && $2 == "id:" { print $3 }' "$file"); do
    grep -qE "(^|[^0-9A-Za-z-])$id([^0-9]|$)" "$root/docs/VULNERABILITIES.md" ||
      fail "$id is ignored but not recorded in docs/VULNERABILITIES.md"
  done
done

work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
failed=()

# The scanner gets no Docker socket, which would give it control of this computer.
scan() { # name, ignore file, then the trivy target arguments
  local name=$1 ignore=$2
  shift 2
  local options=()
  if [ -f "$ignore" ]; then
    cp "$ignore" "$work/$name.trivyignore.yaml"
    options=(--ignorefile "/scan/$name.trivyignore.yaml" --show-suppressed)
  fi
  echo "== $name"
  local rc=0
  docker run --rm -v agentops-trivy-cache:/root/.cache -v "$work:/scan:ro" "$TRIVY" \
    image --quiet --no-progress --scanners vuln --severity HIGH,CRITICAL --exit-code 10 \
    --disable-telemetry --skip-version-check ${options[@]+"${options[@]}"} "$@" || rc=$?
  case $rc in
    0) echo "ok: $name has no undecided HIGH or CRITICAL finding" ;;
    10) failed+=("$name") ;;
    *) fail "Trivy could not scan $name (exit $rc)" ;;
  esac
}

if [ $# -gt 0 ]; then
  i=0
  for ref in "$@"; do
    i=$((i + 1))
    case $ref in postgres* | redis* | *envoyproxy/*) ignore=$their_ignore ;; *) ignore=$app_ignore ;; esac
    echo "$ref"
    scan "image-$i" "$ignore" --image-src remote --platform "$PLATFORM" "$ref"
  done
else
  for target in web worker migrate; do
    docker build --quiet --target "$target" --tag "agentops-$target:$TAG" "$root/app" >/dev/null
    docker save "agentops-$target:$TAG" -o "$work/$target.tar"
    scan "$target" "$app_ignore" --input "/scan/$target.tar"
    rm "${work:?}/${target:?}.tar"
  done
  # Exactly the images the chart installs, read from its values.
  for db in postgresql redis; do
    ref=$(awk -v db="$db" '
      $0 ~ "^  " db ":$" { inside = 1; next }
      inside && /^  [a-z]/ { exit }
      inside && $1 == "repository:" { repo = $2 }
      inside && $1 == "digest:" { digest = $2 }
      END { if (repo != "" && digest ~ /^sha256:/) print repo "@" digest }' "$root/deploy/chart/values.yaml")
    [ -n "$ref" ] || fail "no pinned $db image in deploy/chart/values.yaml"
    scan "$db" "$their_ignore" --image-src remote --platform "$PLATFORM" "$ref"
  done
  # The gateway images in the offline bundle, at the digests bundle.sh ships.
  for variable in GATEWAY_IMAGE PROXY_IMAGE; do
    ref=$(sed -n "s/^$variable=\(.*@sha256:[a-f0-9]*\)$/\1/p" "$root/deploy/bundle.sh")
    [ -n "$ref" ] || fail "no pinned $variable in deploy/bundle.sh"
    scan "$(tr '[:upper:]_' '[:lower:]-' <<<"$variable")" "$their_ignore" \
      --image-src remote --platform "$PLATFORM" "$ref"
  done
fi

[ ${#failed[@]} -eq 0 ] || fail "undecided HIGH or CRITICAL findings in: ${failed[*]}"
echo "ok: every HIGH or CRITICAL finding is fixed or has a recorded decision"
