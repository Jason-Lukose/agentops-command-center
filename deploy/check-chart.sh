#!/usr/bin/env bash
# Checks the chart without a cluster: it lints, bad settings are refused by name
# (K-08), and no template can hold a real secret (K-10). Takes a few seconds.
set -euo pipefail
cd "$(dirname "$0")"
fail() { echo "FAIL: $*" >&2; exit 1; }

for values in values-demo.yaml values-external.yaml; do
  helm lint chart --strict --quiet -f "$values" || fail "lint with $values"
  echo "ok: lint with $values"
done

# Each line: the setting the error must name, then the bad value.
count=0
while read -r name setting; do
  if out=$(helm template t chart -f values-demo.yaml --set "$setting" 2>&1); then
    fail "accepted --set $setting"
  fi
  grep -q "$name" <<<"$out" || fail "$setting was refused, but the error does not name $name: $out"
  count=$((count + 1))
done <<'EOF'
/existingSecret existingSecret=
/provider/mode provider.mode=fake
/provider/baseUrl provider.mode=live
/limits/stepTimeoutSeconds limits.stepTimeoutSeconds=0
/limits/maxOutputTokens limits.maxOutputTokens=many
/web/replicas web.replicas=0
/web/resources/limits web.resources.limits.memory=null
/worker/resources/requests/memory worker.resources.requests.memory=lots
/images/web/tag images.web.tag=latest
/images/web/digest images.web.digest=sha256:abc
/gateway/hostname gateway.hostname=https://example.com
/gateway/tlsSecret gateway.tlsSecret=
/gateway/basicAuth/existingSecret gateway.basicAuth.existingSecret=
/redis/maxMemoryMb redis.maxMemoryMb=1
replicaCount replicaCount=3
postgresPassword postgresPassword=x
EOF
echo "ok: $count bad settings refused, each named in the error"

if helm template t chart -f values-demo.yaml | grep -n '^kind: Secret$'; then
  fail "the chart creates a Secret"
fi
helm template t chart -f values-external.yaml | grep -qE 'kind: StatefulSet|postgres-password|redis-password' &&
  fail "external databases still render bundled ones"
echo "ok: no Secret objects, and external mode has no bundled databases"
