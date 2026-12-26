#!/usr/bin/env bash
# Checks what monitoring-up.sh set up: Prometheus scrapes every web and worker
# pod, the alert rules are loaded and quiet, every dashboard query returns data,
# KEDA reads the queue, and none of it opens a new way in.
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=test/lib.sh
source test/lib.sh
m() { kubectl --context kind-agentops -n monitoring "$@"; }
kn() { kubectl --context kind-agentops -n keda "$@"; }
forward=
trap '[ -z "$forward" ] || kill "$forward" 2>/dev/null; kn delete pod probe-keda --ignore-not-found --wait=false >/dev/null 2>&1; rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM

# Through the API server, so no port has to be opened.
prometheus() { m get --raw "/api/v1/namespaces/monitoring/services/monitoring-prometheus:9090/proxy/api/v1/$1"; }
query() { prometheus "query?query=$(jq -rn --arg q "$1" '$q|@uri')"; }
until_true() { # seconds, command
  local end=$((SECONDS + $1))
  shift
  until "$@"; do
    [ $SECONDS -lt $end ] || return 1
    sleep 2
  done
}

require_healthy
workers() { k get deployment agentops-worker -o jsonpath='{.status.readyReplicas}'; }
all_up() {
  local job selector seen
  for job in web worker; do
    # In a variable: macOS bash 3.2 would brace-expand the {a,b} in a nested quote.
    selector="up{namespace=\"agentops\",job=\"agentops-$job\"}"
    seen=$(query "count($selector == 1)" | jq -r '.data.result[0].value[1] // 0')
    [ "$seen" = "$(k get deployment "agentops-$job" -o jsonpath='{.status.readyReplicas}')" ] || return 1
  done
}
until_true 90 all_up || fail "Prometheus does not scrape every web and worker pod"
echo "ok: Prometheus scrapes every web pod and all $(workers) worker pods"

rules() { prometheus 'rules?type=alert' | jq '[.data.groups[] | select(.name == "agentops.agentops") | .rules[]]'; }
rules_quiet() { rules | jq -e 'length == 7 and all(.[]; .health == "ok" and .state == "inactive")' >/dev/null; }
# Longer than any "for", so a rule that is pending on a healthy install gets to show.
until_true 90 rules_quiet || fail "alert rules: $(rules | jq -c '[.[] | {name, health, state, lastError}]')"
echo "ok: all 7 alert rules are loaded, evaluate without errors, and none is pending or firing"

../app/scripts/drive-workflow.sh $site/api -K .local/curl.conf >/dev/null || fail "workflow"
# The dashboard as the cluster has it, not the file in the chart.
k get configmap agentops-grafana-dashboard -o json | jq -r '.data[]' >"$tmp/dashboard.json"
jq -r '.panels[] | .title as $t | .targets[] | [$t, .expr] | @tsv' "$tmp/dashboard.json" >"$tmp/queries"
panels_have_data() {
  local title expr result
  : >"$tmp/empty"
  while IFS=$'\t' read -r title expr; do
    expr=${expr//\$__range/30m}
    result=$(query "$expr") || return 1
    jq -e '.data.result | length > 0 and all(.[]; .value[1] != "NaN")' <<<"$result" >/dev/null ||
      echo "$title: $expr" >>"$tmp/empty"
  done <"$tmp/queries"
  [ ! -s "$tmp/empty" ]
}
until_true 90 panels_have_data || fail "dashboard queries without data: $(cat "$tmp/empty")"
echo "ok: all $(grep -c . "$tmp/queries") queries of the $(jq '.panels | length' "$tmp/dashboard.json") dashboard panels return data after a workflow run"

# Grafana's image has no shell, so it is reached through a port-forward. The
# password goes to curl on stdin, never on a command line.
# kubectl itself, not the m function, so that $! is the process to stop.
kubectl --context kind-agentops -n monitoring port-forward svc/monitoring-grafana :80 >"$tmp/forward" 2>&1 &
forward=$!
until_true 30 grep -q 'Forwarding from' "$tmp/forward" || fail "no port-forward to Grafana: $(cat "$tmp/forward")"
port=$(sed -n 's/^Forwarding from 127.0.0.1:\([0-9]*\).*/\1/p' "$tmp/forward")
grafana() {
  m get secret grafana-admin -o json | jq -r '.data | "user = \"\(.user | @base64d):\(.password | @base64d)\""' |
    curl -sf --max-time 10 -K - "http://127.0.0.1:$port/api/$1"
}
uid=$(jq -r .uid "$tmp/dashboard.json")
until_true 60 grafana "dashboards/uid/$uid" >/dev/null || fail "Grafana did not load the dashboard"
grafana 'datasources/proxy/uid/prometheus/api/v1/query?query=agentops_dependency_up' |
  jq -e '.data.result | length > 0' >/dev/null || fail "Grafana cannot read Prometheus"
echo "ok: Grafana has loaded the dashboard and can read the metrics"

for path in /metrics /api/metrics; do
  code=$(curl -s -o "$tmp/body" -w '%{http_code}' -K .local/curl.conf "$site$path")
  { [ "$code" = 404 ] && ! grep -q agentops_ "$tmp/body"; } || fail "$path through the gateway answered $code"
done
[ "$(k get httproute agentops -o json | jq -c '[.spec.rules[].backendRefs[].port]')" = "[80]" ] || fail "the gateway routes to more than port 80"
echo "ok: metrics cannot be reached through the gateway"

k get scaledobject agentops-worker -o json |
  jq -e '[.status.conditions[] | {(.type): .status}] | add | .Ready == "True" and .Fallback != "True"' >/dev/null ||
  fail "KEDA is not reading the queue depth"
echo "ok: KEDA reads the queue depth from the web pods, and is not falling back"

# A pod where KEDA runs. It must reach the metrics, or "blocked" proves nothing.
image=postgres@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93
kn delete pod probe-keda --ignore-not-found >/dev/null
# shellcheck disable=SC2016
kn run probe-keda --image=$image --restart=Never --command -- sh -c \
  'for t in agentops-web-metrics:9464 agentops-redis:6379 agentops-postgresql:5432; do h=${t%:*}; r=blocked
   for i in 1 2 3; do nc -z -w 1 $h.agentops.svc ${t#*:} && r=open && break; sleep 0.5; done; echo $h $r; done' >/dev/null
kn wait --for=jsonpath='{.status.phase}'=Succeeded pod/probe-keda --timeout=60s >/dev/null || fail "network probe did not finish"
[ "$(kn logs probe-keda | tr '\n' ,)" = "agentops-web-metrics open,agentops-redis blocked,agentops-postgresql blocked," ] ||
  fail "network access from the keda namespace: $(kn logs probe-keda)"
echo "ok: from KEDA's namespace the metrics answer, and Redis and PostgreSQL stay closed (K-13)"
