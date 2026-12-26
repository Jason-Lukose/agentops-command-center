#!/usr/bin/env bash
# Restores a backup.sh file into an install of the chart with bundled PostgreSQL
# (K-19). Meant for a new install, made with demoData false. Web and worker are
# stopped while it runs. Redis is not restored: the workers queue unfinished runs
# again from PostgreSQL.
#
# Usage: restore.sh [options] <file>
#   -n, --namespace NAME     default agentops, or $AGENTOPS_NAMESPACE
#   -r, --release NAME       default agentops, or $AGENTOPS_RELEASE
#   -c, --context NAME       default the current context, or $AGENTOPS_CONTEXT
#   --replace-existing-runs  restore even though the database has runs. They are lost
set -euo pipefail
fail() { echo "FAIL: $*" >&2; exit 1; }
usage() { sed -n '/^# Usage/,/--replace/p' "$0" | cut -c3- >&2; exit 2; }

namespace=${AGENTOPS_NAMESPACE:-agentops}
release=${AGENTOPS_RELEASE:-agentops}
context=${AGENTOPS_CONTEXT:-}
replace=
file=
while [ $# -gt 0 ]; do
  case $1 in
    -n | --namespace) namespace=${2:?}; shift 2 ;;
    -r | --release) release=${2:?}; shift 2 ;;
    -c | --context) context=${2:?}; shift 2 ;;
    --replace-existing-runs) replace=1; shift ;;
    -*) usage ;;
    *) [ -z "$file" ] || usage; file=$1; shift ;;
  esac
done
[ -n "$file" ] || usage
context=${context:-$(kubectl config current-context)}
k() { kubectl --context "$context" -n "$namespace" "$@"; }
h() { helm --kube-context "$context" -n "$namespace" "$@"; }
pod=$release-postgresql-0
in_pod() { k exec -i "$pod" -c postgresql -- "$@"; }
dump=/tmp/agentops-restore-$$.dump # Inside the PostgreSQL pod.
sql=/tmp/agentops-restore-$$.sql
began=$SECONDS

# Changes the replica count and then lets go of the field. "kubectl scale" would
# leave kubectl as an owner of spec.replicas, and a later "helm upgrade" with a
# different count would stop on a server-side apply conflict. An unowned field
# is simply taken over by the next apply.
set_replicas() { # deployment, count
  local at error=
  k patch deployment "$1" --field-manager=agentops-restore --type=merge -p "{\"spec\":{\"replicas\":$2}}" >/dev/null || return 1
  # An owner can only be removed by its position in the list. Kubernetes updates
  # a running deployment all the time, which can move it. The patch is then
  # refused, so look again.
  for _ in $(seq 20); do
    at=$(k get deployment "$1" --show-managed-fields -o jsonpath='{range .metadata.managedFields[*]}{.manager}{"\n"}{end}' |
      awk '$0 == "agentops-restore" && !seen++ { print NR - 1 }') || return 1
    [ -n "$at" ] || return 0
    error=$(k patch deployment "$1" --type=json -p "[
      {\"op\":\"test\",\"path\":\"/metadata/managedFields/$at/manager\",\"value\":\"agentops-restore\"},
      {\"op\":\"remove\",\"path\":\"/metadata/managedFields/$at\"}]" 2>&1 >/dev/null) && return 0
    sleep 0.2
  done
  echo "could not let go of the replica count of $1: $error" >&2
  return 1
}
count_runs() {
  in_pod sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -qAt -v ON_ERROR_STOP=1' <<'SQL'
SELECT CASE WHEN to_regclass('public.runs') IS NULL THEN 'SELECT 0' ELSE 'SELECT count(*) FROM public.runs' END
\gexec
SQL
}
refuse_if_used() {
  local runs
  runs=$(count_runs)
  [ -n "$replace" ] || [ "$runs" = 0 ] ||
    fail "the database already has $runs runs, so nothing was changed. To lose them, add --replace-existing-runs"
}

# With autoscaling on, KEDA would start the workers again, so it is paused first.
paused=
pause_autoscaling() {
  local state
  if ! state=$(k get scaledobject.keda.sh "$release-worker" -o name 2>&1); then
    case $state in
      *NotFound* | *"doesn't have a resource type"*) return 0 ;; # No autoscaling here.
      *) fail "cannot tell whether autoscaling is on, and it would restart the workers: $state" ;;
    esac
  fi
  state=$(k get scaledobject.keda.sh "$release-worker" -o json |
    jq -r '.metadata.annotations["autoscaling.keda.sh/paused"] // "no"')
  [ "$state" = no ] || return 0
  k annotate scaledobject.keda.sh "$release-worker" autoscaling.keda.sh/paused=true >/dev/null
  paused=1
  k wait --for=delete "hpa/keda-hpa-$release-worker" --timeout=60s >/dev/null
}
resume_autoscaling() {
  [ -z "$paused" ] || k annotate scaledobject.keda.sh "$release-worker" autoscaling.keda.sh/paused- >/dev/null
  paused=
}
stopped=
start_app() {
  set_replicas "$release-web" "$web"
  set_replicas "$release-worker" "$worker"
  resume_autoscaling
}
cleanup() {
  status=$?
  set +e
  in_pod rm -f "$dump" "$sql" </dev/null >/dev/null 2>&1
  if [ -n "$stopped" ]; then
    echo "starting web ($web) and worker ($worker) again after the failure" >&2
    start_app || echo "Could not start them. Run: kubectl -n $namespace scale deployment $release-web --replicas=$web, and $release-worker --replicas=$worker" >&2
  fi
  exit "$status"
}

# Everything that can be checked is checked before anything changes.
[ -f "$file" ] || fail "no such file: $file"
[ -n "$(h list --deployed --short --filter "^$release\$")" ] ||
  fail "release $release in namespace $namespace ($context) is not in the deployed state"
k get pod "$pod" >/dev/null || fail "no bundled PostgreSQL pod $pod"
web=$(k get deployment "$release-web" -o jsonpath='{.spec.replicas}')
worker=$(k get deployment "$release-worker" -o jsonpath='{.spec.replicas}')
# The migration job, as this release defines it, to run again later.
hooks=$(h get hooks "$release")
[ "$(grep -c '^kind:' <<<"$hooks")" = 1 ] && grep -qx 'kind: Job' <<<"$hooks" ||
  fail "expected the release to have exactly one hook, the migration job"

trap cleanup EXIT
# Turned into SQL inside the pod before the database is touched. A damaged file
# stops here, and a lost connection later cannot cut the SQL short.
# "kubectl exec" can report success after writing only part of its input, so
# compare checksums and send it again if they differ. The second cat matters:
# with one, most copies were cut short on the test cluster.
want=$(openssl dgst -sha256 -r <"$file" | cut -d' ' -f1)
got=
for _ in 1 2 3 4 5; do
  in_pod sh -c 'umask 077; cat | cat >"$1"' sh "$dump" <"$file"
  got=$(in_pod sha256sum "$dump" </dev/null | cut -d' ' -f1)
  [ "$got" != "$want" ] || break
done
[ "$got" = "$want" ] || fail "could not copy $file into the pod intact. Nothing was changed"
in_pod pg_restore --no-owner --no-privileges -f "$sql" "$dump" </dev/null ||
  fail "$file is not a complete backup. Nothing was changed"
in_pod grep -q '^CREATE TABLE public\.runs ' "$sql" </dev/null ||
  fail "$file is not an AgentOps backup. Nothing was changed"
refuse_if_used
echo "ok: the backup file is complete"

echo "stopping web ($web) and worker ($worker) in $namespace ($context)"
stopped=1
pause_autoscaling
set_replicas "$release-web" 0
set_replicas "$release-worker" 0
pods="app.kubernetes.io/instance=$release,app.kubernetes.io/component in (web,worker)"
for _ in $(seq 180); do
  left=$(k get pods -l "$pods" --field-selector=status.phase!=Succeeded,status.phase!=Failed -o name)
  [ -n "$left" ] || break
  sleep 1
done
[ -z "$left" ] || fail "pods did not stop: $left"
refuse_if_used # A run may have been started while the pods were stopping.

# One transaction: replace everything in the schema, or change nothing. Dropping
# the schema also removes tables that are newer than the backup.
in_pod sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -q -v ON_ERROR_STOP=1 --single-transaction \
  -c "SET lock_timeout = 30000" -c "SET client_min_messages = warning" \
  -c "DROP SCHEMA public CASCADE" \
  -c "CREATE SCHEMA public AUTHORIZATION pg_database_owner" \
  -c "GRANT USAGE ON SCHEMA public TO PUBLIC" \
  -f "$1" >/dev/null' sh "$sql" </dev/null || fail "the restore failed and was rolled back. The database is as before"
echo "ok: data restored in one transaction"

# The backup may come from an older version, so migrate it to this one.
job=$release-migrate
k delete job "$job" --ignore-not-found --cascade=foreground --timeout=120s >/dev/null
k create -f - >/dev/null <<<"$hooks"
for _ in $(seq 620); do
  state=$(k get job "$job" -o jsonpath='{.status.succeeded}/{.status.conditions[?(@.type=="Failed")].status}')
  [ "$state" != 1/ ] && [ "$state" != /True ] || break
  sleep 1
done
[ "$state" = 1/ ] || fail "the data is restored but the migration job did not succeed. See: kubectl -n $namespace logs job/$job"
echo "ok: migration job succeeded"

start_app
stopped=
k rollout status deployment "$release-web" --timeout=300s >/dev/null
k rollout status deployment "$release-worker" --timeout=300s >/dev/null
echo "ok: web ($web) and worker ($worker) are ready. Restored in $((SECONDS - began))s"
