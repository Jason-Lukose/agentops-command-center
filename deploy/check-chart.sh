#!/usr/bin/env bash
# Checks the chart without a cluster: it lints, bad settings are refused by name
# (K-08), and no template can hold a real secret (K-10). Monitoring and
# autoscaling are off by default, and their alert rules are tested with promtool
# in a container, so this needs Docker. Takes a few seconds.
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

extra='kind: (PodMonitor|PrometheusRule|ScaledObject)|-web-metrics|grafana_dashboard|containerPort: 9464'
render() { helm template agentops chart -n agentops -f values-demo.yaml "$@"; }
if render | grep -qE "$extra"; then fail "monitoring or autoscaling objects are on by default"; fi
render --show-only templates/worker.yaml | grep -q '^  replicas: 2$' || fail "expected worker replicas by default"
echo "ok: monitoring and autoscaling are off by default"

on=(--set monitoring.enabled=true,autoscaling.enabled=true,monitoring.labels.release=monitoring)
helm lint chart --strict --quiet -f values-demo.yaml "${on[@]}" || fail "lint with monitoring and autoscaling"
out=$(render "${on[@]}")
for want in 'kind: PodMonitor' 'kind: PrometheusRule' 'kind: ScaledObject' 'name: agentops-web-metrics' 'grafana_dashboard: "1"'; do
  grep -q "$want" <<<"$out" || fail "not rendered with both on: $want"
done
[ "$(grep -c 'release: monitoring$' <<<"$out")" = 4 ] || fail "monitoring.labels are not on all four monitoring objects"
render "${on[@]}" --show-only templates/worker.yaml | grep -q 'replicas:' && fail "the worker Deployment still sets replicas with autoscaling on"
grep -A3 'backendRefs:' <<<"$out" | grep -q 'metrics\|9464' && fail "the gateway routes to the metrics Service"
render "${on[@]}" --show-only templates/monitoring.yaml | sed -n '/\.json: |/,/^---/p' | sed '1d; /^---/d; s/^    //' |
  jq -e '.panels | length >= 7' >/dev/null || fail "the dashboard is not valid JSON"
[ "$(render "${on[@]}" --set monitoring.runbookUrl=https://wiki.example.com/r | grep -c 'https://wiki.example.com/r')" -ge 17 ] || fail "monitoring.runbookUrl is not used in alerts and dashboard"
render "${on[@]}" --set monitoring.runbookUrl=https://wiki.example.com/r | grep -q 'RUNBOOK.md' && fail "a runbook link ignores monitoring.runbookUrl"
echo "ok: with both on they render, the labels are applied, and the gateway still serves only the app"

count=0
while read -r name setting; do
  if out=$(render "${on[@]}" --set "$setting" 2>&1); then fail "accepted --set $setting"; fi
  grep -q "$name" <<<"$out" || fail "$setting was refused, but the error does not name $name: $out"
  count=$((count + 1))
done <<'EOF'
/monitoring/enabled monitoring.enabled=yes
interval monitoring.interval=1s
/monitoring/labels monitoring.labels.tier=1
/monitoring/runbookUrl monitoring.runbookUrl=runbook
/autoscaling/minReplicas autoscaling.minReplicas=0
/autoscaling/maxReplicas autoscaling.maxReplicas=1
/autoscaling/targetJobsPerWorker autoscaling.targetJobsPerWorker=0
/autoscaling/scaleDownStabilizationSeconds autoscaling.scaleDownStabilizationSeconds=9999
EOF
echo "ok: $count bad monitoring and autoscaling settings refused"

# The alert rules, tested with Prometheus's own tool on made-up series.
promtool_image=quay.io/prometheus/prometheus@sha256:733d21052814f68f8d65a336342f7f6e946a9c0575cf5a61da8a5f81dec9dba7
rules=$(mktemp -d); trap 'rm -rf "$rules"' EXIT
render "${on[@]}" --show-only templates/prometheusrule.yaml | sed -n '/^spec:/,$p' | sed 1d | sed 's/^  //' >"$rules/rules.yaml"
cp test/alerts.test.yaml "$rules/"
chmod 755 "$rules"; chmod 644 "$rules"/*
promtool() { docker run --rm --network none -v "$rules:/rules:ro" -w /rules --entrypoint promtool "$promtool_image" "$@"; }
out=$(promtool check rules rules.yaml 2>&1) || fail "promtool check rules: $out"
grep -q '7 rules found' <<<"$out" || fail "expected 7 alert rules: $out"
out=$(promtool test rules alerts.test.yaml 2>&1) || fail "alert rule tests: $out"
echo "ok: 7 alert rules are valid, and pass the tests in test/alerts.test.yaml"
