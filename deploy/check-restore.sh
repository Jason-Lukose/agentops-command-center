#!/usr/bin/env bash
# Backs up the kind-up.sh install, restores it into a second cluster that starts
# empty, and checks that nothing was lost (K-19). Removes the second cluster.
set -euo pipefail
cd "$(dirname "$0")"
source_k() { kubectl --context kind-agentops -n agentops "$@"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
json() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }
now() { date +%s; }

port=${RESTORE_PORT:-3107}
tmp=$(mktemp -d)
config=$tmp/kubeconfig # The new cluster stays out of your own kubeconfig.
k() { kubectl --kubeconfig "$config" -n agentops "$@"; }
h() { helm --kubeconfig "$config" -n agentops "$@"; }
restore() { KUBECONFIG=$config ./restore.sh --context kind-agentops-restore "$@"; }

forward=; installing=; created=; source_workers=
# With autoscaling on (monitoring-up.sh), KEDA would undo the scale to zero.
source_autoscaling() { # pause or resume
  source_k get scaledobject.keda.sh agentops-worker >/dev/null 2>&1 || return 0
  if [ "$1" = pause ]; then
    source_k annotate scaledobject.keda.sh agentops-worker autoscaling.keda.sh/paused=true >/dev/null
    source_k wait --for=delete hpa/keda-hpa-agentops-worker --timeout=60s >/dev/null
  else
    source_k annotate scaledobject.keda.sh agentops-worker autoscaling.keda.sh/paused- >/dev/null
  fi
}
# Same method as restore.sh, so the source release is left as Helm expects it.
source_replicas() {
  local at
  source_k patch deployment agentops-worker --field-manager=agentops-check --type=merge -p "{\"spec\":{\"replicas\":$1}}" >/dev/null
  for _ in $(seq 20); do
    at=$(source_k get deployment agentops-worker --show-managed-fields -o jsonpath='{range .metadata.managedFields[*]}{.manager}{"\n"}{end}' |
      awk '$0 == "agentops-check" && !seen++ { print NR - 1 }')
    [ -n "$at" ] || return 0
    source_k patch deployment agentops-worker --type=json -p "[
      {\"op\":\"test\",\"path\":\"/metadata/managedFields/$at/manager\",\"value\":\"agentops-check\"},
      {\"op\":\"remove\",\"path\":\"/metadata/managedFields/$at\"}]" >/dev/null 2>&1 && return 0
    sleep 0.2
  done
  fail "could not let go of the worker count in the source"
}
cleanup() {
  status=$?
  set +e
  [ -z "$forward" ] || { kill "$forward"; wait "$forward"; } 2>/dev/null
  # Let the install finish first, or it could outlive the cluster's removal.
  [ -z "$installing" ] || wait "$installing"
  [ -z "$source_workers" ] || { source_replicas "$source_workers"; source_autoscaling resume; }
  if [ -n "$created" ]; then
    [ "$status" = 0 ] || { k get pods; k logs deployment/agentops-worker --tail=30; }
    kind delete cluster --name agentops-restore --kubeconfig "$config" --quiet
  fi
  rm -rf "$tmp"
  exit "$status"
}

clusters=$(kind get clusters 2>/dev/null)
grep -qx agentops <<<"$clusters" || fail "no cluster called agentops. Run deploy/kind-up.sh first"
! grep -qx agentops-restore <<<"$clusters" ||
  fail "a cluster called agentops-restore already exists. It was not made by this run, so remove it yourself"
! curl -s -o /dev/null "http://127.0.0.1:$port" || fail "port $port is in use. Set RESTORE_PORT"
trap cleanup EXIT

# The second cluster: one node, no open ports, no gateway, and new passwords, so
# the backup cannot depend on the old Secret. Built while the data is made.
new_cluster() {
  local began image secret
  began=$(now)
  image=$(sed -n 's/^ *image: //p' kind/cluster.yaml)
  printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes:\n  - { role: control-plane, image: "%s" }\n' "$image" |
    kind create cluster --name agentops-restore --config - --kubeconfig "$config" --wait 90s --quiet
  kind load docker-image --name agentops-restore agentops-{web,worker,migrate}:local --quiet
  kubectl --kubeconfig "$config" create namespace agentops >/dev/null
  kubectl --kubeconfig "$config" label namespace agentops pod-security.kubernetes.io/enforce=restricted >/dev/null
  umask 077
  for secret in postgres-password redis-password; do
    openssl rand -hex 24 | tr -d '\n' >"$tmp/$secret"
  done
  k create secret generic agentops-secrets \
    --from-file="$tmp/postgres-password" --from-file="$tmp/redis-password" >/dev/null
  # No workers yet, so the restored data can be compared before anything runs.
  h install agentops chart -f kind/values-local.yaml \
    --set existingSecret=agentops-secrets,gateway.enabled=false,web.replicas=1,worker.replicas=0 \
    --wait --timeout 10m >/dev/null
  echo $(($(now) - began)) >"$tmp/install-seconds"
}
created=1
new_cluster &
installing=$!

# Data worth losing: a finished run, one waiting for approval, one never executed.
site=https://agentops.localhost:8443
auth=(-K .local/curl.conf)
api() { curl -sf --max-time 10 "${auth[@]}" "$@"; }
for _ in $(seq 60); do api $site/api/health/ready >/dev/null && break; sleep 0.5; done
workflow=$(api $site/api/workflows | json 'next(w["id"] for w in d["workflows"] if "Triage" in w["name"])')
input='{"ticket":{"subject":"Refund","body":"I was charged twice","customerId":"cust_1042"}}'
start_run() { # base URL, curl function
  "$2" -H 'content-type: application/json' -d "{\"workflowId\":\"$workflow\",\"input\":$input}" "$1/runs" | json 'd["run"]["id"]'
}
wait_status() { # base URL, curl function, run, status
  local status=
  for _ in $(seq 360); do
    status=$("$2" "$1/runs/$3" | json 'd["run"]["status"]')
    [ "$status" != "$4" ] || return 0
    [ "$status" != failed ] || break
    sleep 0.5
  done
  fail "run $3 is $status, expected $4"
}
RUN_ID_FILE=$tmp/finished ../app/scripts/drive-workflow.sh $site/api "${auth[@]}" >/dev/null || fail "workflow in the source"
finished=$(cat "$tmp/finished")
paused=$(start_run $site/api api)
wait_status $site/api api "$paused" awaiting_approval

replicas=$(source_k get deployment agentops-worker -o jsonpath='{.spec.replicas}')
source_workers=$replicas
source_autoscaling pause
source_replicas 0
source_k wait --for=delete pod -l app.kubernetes.io/instance=agentops,app.kubernetes.io/component=worker --timeout=180s >/dev/null
queued=$(start_run $site/api api)
wait_status $site/api api "$queued" queued
echo "ok: made a finished run, a run waiting for approval, and a queued run"

# Row count and hash of every table, computed inside PostgreSQL.
fingerprint() { # kubectl function
  "$1" exec -i agentops-postgresql-0 -c postgresql -- psql -U agentops -d agentops -qAt -F ' ' -v ON_ERROR_STOP=1 <<'SQL'
SELECT format('SELECT %L, count(*), md5(coalesce(string_agg(t::text, %L ORDER BY t::text COLLATE "C"), %L)) FROM public.%I AS t',
              tablename, E'\n', '', tablename)
FROM pg_tables WHERE schemaname = 'public' ORDER BY tablename
\gexec
SQL
}
before=$(fingerprint source_k)
[ "$(wc -l <<<"$before" | tr -d ' ')" -ge 6 ] || fail "fingerprint is missing tables: $before"
./backup.sh --context kind-agentops "$tmp/backup.dump"
[ "$(fingerprint source_k)" = "$before" ] || fail "the source changed during the backup, so there is nothing exact to compare with"
[ "$(ls -l "$tmp/backup.dump" | cut -c1-10)" = -rw------- ] || fail "the backup is readable by others"
! ./backup.sh --context kind-agentops "$tmp/backup.dump" >/dev/null 2>&1 || fail "an existing backup was overwritten"
source_replicas "$source_workers"
source_autoscaling resume
source_workers=
echo "ok: backup is private and is not overwritten"

wait "$installing" || fail "could not build the second cluster"
installing=
[ "$(fingerprint k)" != "$before" ] || fail "the new database matches before any restore, so the comparison proves nothing"
restore_began=$(now)
restore "$tmp/backup.dump" || fail "restore"
restore_seconds=$(($(now) - restore_began))
after=$(fingerprint k)
[ "$after" = "$before" ] || fail "data differs. Source: $before  Restored: $after"
echo "ok: every table is identical in the new cluster"

# A count that differs from the one restore.sh put back. This fails with a field
# conflict if restore.sh still owned spec.replicas. It also starts the workers.
upgrade() { # web replicas, worker replicas
  h upgrade agentops chart -f kind/values-local.yaml \
    --set "existingSecret=agentops-secrets,gateway.enabled=false,web.replicas=$1,worker.replicas=$2" \
    --wait --timeout 5m >/dev/null || fail "helm upgrade after a restore"
}
upgrade 2 1
echo "ok: helm upgrade can still change the replica count"

k port-forward svc/agentops-web "$port:80" >/dev/null 2>&1 &
forward=$!
new_site=http://127.0.0.1:$port
new_api() { curl -sf --max-time 10 "$@"; }
for _ in $(seq 60); do new_api $new_site/api/health/ready | grep -q '"status":"ok"' && break; sleep 0.5; done

new_api "$new_site/api/runs/$finished" | grep -q '"status":"succeeded"' || fail "the finished run is not readable"
wait_status $new_site/api new_api "$paused" awaiting_approval
new_api -X POST -H 'content-type: application/json' -d '{}' "$new_site/api/runs/$paused/approve" >/dev/null || fail "approve"
wait_status $new_site/api new_api "$paused" succeeded
echo "ok: the finished run is readable, and the paused run was approved and succeeded"
# Nobody touches this run: the new Redis has no job for it.
wait_status $new_site/api new_api "$queued" awaiting_approval
new_api -X POST -H 'content-type: application/json' -d '{}' "$new_site/api/runs/$queued/approve" >/dev/null || fail "approve"
wait_status $new_site/api new_api "$queued" succeeded
echo "ok: the run that was queued at backup time was picked up by itself and finished"
RUN_ID_FILE=$tmp/extra ../app/scripts/drive-workflow.sh $new_site/api >/dev/null || fail "new workflow"
echo "ok: a new workflow run succeeds"

# Refusals. Nothing may change, not the data and not the deployments.
generations() { k get deployment agentops-web agentops-worker -o jsonpath='{.items[*].metadata.generation}'; }
data=$(fingerprint k); deployed=$(generations)
! restore "$tmp/backup.dump" >"$tmp/refused" 2>&1 || fail "a second restore was not refused"
grep -q 'already has' "$tmp/refused" || fail "refused for another reason: $(cat "$tmp/refused")"
head -c $(($(wc -c <"$tmp/backup.dump") / 2)) "$tmp/backup.dump" >"$tmp/truncated.dump"
# With the flag, so that only the check of the file can stop it.
! restore --replace-existing-runs "$tmp/truncated.dump" >"$tmp/refused" 2>&1 || fail "a truncated backup was accepted"
grep -q 'not a complete backup' "$tmp/refused" || fail "refused for another reason: $(cat "$tmp/refused")"
[ "$(fingerprint k)" = "$data" ] || fail "a refused restore changed the data"
[ "$(generations)" = "$deployed" ] || fail "a refused restore changed the deployments"
echo "ok: a restore over existing runs and a truncated backup are refused, with nothing changed"

# With the flag, on running pods: the newer run goes, and the pods come back.
restore --replace-existing-runs "$tmp/backup.dump" >/dev/null || fail "restore with --replace-existing-runs"
[ "$(k get deployment agentops-web agentops-worker -o jsonpath='{.items[*].spec.replicas}')" = "2 1" ] ||
  fail "replica counts were not put back"
left=$(k exec -i agentops-postgresql-0 -c postgresql -- psql -U agentops -d agentops -qAt -v ON_ERROR_STOP=1 \
  -v id="$(cat "$tmp/extra")" <<<"SELECT count(*) FROM runs WHERE id = :'id'")
[ "$left" = 0 ] || fail "a run made after the backup survived the restore"
upgrade 1 2
echo "ok: --replace-existing-runs replaces the data, and helm can still change both replica counts"

install_seconds=$(cat "$tmp/install-seconds")
echo "restore.sh took ${restore_seconds}s. Empty cluster to restored: $((install_seconds + restore_seconds))s (${install_seconds}s cluster and install)"
