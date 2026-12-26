#!/usr/bin/env bash
# Two bad releases on the kind-up.sh cluster: one whose pods cannot start, and
# one whose migration fails (K-16, K-18). The site must keep answering, and the
# commands an operator would use must bring a healthy release back. Removes what
# it made. HARM=outage kills the web pods during the first one, to show that the
# check notices.
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=test/lib.sh
source test/lib.sh

require_healthy
stamp=$(date -u +%Y%m%d%H%M%S)
bad=broken-$stamp
failing=failing-$stamp
fixed=fixed-$stamp
column=upgrade_check_$stamp
migration=${stamp}_upgrade_check

echo "building the bad and fixed versions"
for target in web worker; do
  build --tag "agentops-$target:$bad" --build-arg "BASE=agentops-$target:local" - <test/broken.Dockerfile
  docker tag "agentops-$target:local" "agentops-$target:$fixed"
  made+=("agentops-$target:$bad" "agentops-$target:$fixed")
done
columns+=("$column")
# The division fails after the ALTER. Prisma does not wrap a migration in a
# transaction, so the column stays, and the fixed migration must cope with that.
migration_image "$failing" agentops-migrate:local "$migration" "ALTER TABLE runs ADD COLUMN $column text; SELECT 1/0;"
migration_image "$fixed" agentops-migrate:local "$migration" "ALTER TABLE runs ADD COLUMN IF NOT EXISTS $column text;"
into_cluster "agentops-web:$bad" "agentops-worker:$bad" "agentops-web:$fixed" "agentops-worker:$fixed" \
  "agentops-migrate:$failing" "agentops-migrate:$fixed"

workflow() { ../app/scripts/drive-workflow.sh $site/api -K .local/curl.conf >/dev/null || fail "workflow $1"; }
pod_ids() { k get pods -l 'app.kubernetes.io/component in (web,worker)' -o json | jq -r '.items[].metadata.uid' | sort; }

echo "--- 1. a release whose web and worker cannot start"
start_load
wait_load '.succeeded >= 1'
before=$(load_value .succeeded)
h upgrade agentops chart "${values[@]}" --set "images.web.tag=$bad,images.worker.tag=$bad" \
  --wait --timeout 40s >"$tmp/helm.log" 2>&1 &
upgrade=$!
if [ "${HARM:-}" = outage ]; then
  sleep 10
  k delete pod -l app.kubernetes.io/component=web --grace-period=0 --force >/dev/null 2>&1
fi
if wait "$upgrade"; then fail "helm reported success for a release that cannot start"; fi
crashed=$(k get pods -o json | jq --arg bad ":$bad" '[.items[] | select(.spec.containers[0].image | endswith($bad))
  | select(.status.containerStatuses[0].restartCount > 0)] | length')
[ "$crashed" -ge 2 ] || fail "the broken pods did not crash, so this proves nothing"
during=$(($(load_value .succeeded) - before))
[ "$during" -gt 0 ] || fail "no run finished while the broken release was out"
echo "ok: helm reported failure, $crashed new pods crash, and the old ones finished $during runs meanwhile"

# The operator command. Name the revision: after two failures, "the previous
# one" is itself a failed release.
good=$(h history agentops -o json | jq 'map(select(.status == "deployed")) | last.revision')
echo "\$ helm rollback agentops $good --wait      (find the number with: helm history agentops)"
began=$(date +%s)
h rollback agentops "$good" --wait --timeout 3m >/dev/null || fail "helm rollback"
for part in web worker; do k rollout status "deployment/agentops-$part" --timeout=90s >/dev/null; done
curl -sf -K .local/curl.conf $site/api/health/ready >/dev/null || fail "not healthy after the rollback"
seconds=$(($(date +%s) - began))
pods_run local || fail "not every pod is back on the old version"
stop_load || fail "a run was lost or failed, or a health check failed, while the release was broken"
echo "ok: no health check failed in $(jq .health.total "$tmp/load.json"), and no run was lost (K-18)"
echo "ok: healthy ${seconds}s after the rollback command (the old pods never stopped serving)"
workflow "after the rollback"
echo "ok: a workflow succeeds after the rollback"

echo "--- 2. a release whose migration fails"
# One-off job made from the chart's own migration job: same image, Secret,
# security settings and labels, so the restricted level and the network policy
# accept it. Only the command differs.
operator_job() { # migrate image tag, then arguments for prisma
  local image_tag=$1
  shift
  k delete job agentops-operator --ignore-not-found --cascade=foreground >/dev/null
  h template agentops chart "${values[@]}" --set "images.migrate.tag=$image_tag" --show-only templates/migrate.yaml |
    k create --dry-run=client -f - -o json |
    jq '.metadata = {name: "agentops-operator"} | .spec.backoffLimit = 0
      | .spec.template.spec.containers[0].command = (["node", "node_modules/prisma/build/index.js"] + $ARGS.positional)' \
      --args -- "$@" |
    k create -f - >/dev/null
  for _ in $(seq 120); do
    case $(k get job agentops-operator -o json | jq -r 'if .status.succeeded then "ok" elif .status.failed then "failed" else "" end') in
      ok) return 0 ;;
      failed) return 1 ;;
    esac
    sleep 0.5
  done
  return 1
}

start_load
wait_load '.succeeded >= 1'
before=$(load_value .succeeded)
pods=$(pod_ids)
if h upgrade agentops chart "${values[@]}" --set "$(tags "$fixed" "$failing")" --wait --timeout 30s >"$tmp/helm.log" 2>&1; then
  fail "helm reported success although the migration fails"
fi
[ "$(pod_ids)" = "$pods" ] || fail "helm touched the pods although the migration failed"
pods_run local || fail "the old version is not what is serving"
left=$(db "select count(*) from information_schema.columns where table_name='runs' and column_name='$column'")
[ "$(db "select count(*) from _prisma_migrations where migration_name='$migration' and finished_at is null and rolled_back_at is null")" -ge 1 ] ||
  fail "Prisma recorded no failed migration, so this proves nothing"
during=$(($(load_value .succeeded) - before))
[ "$during" -gt 0 ] || fail "no run finished after the failed upgrade"
echo "ok: helm stopped before the pods, and the old version finished $during runs"
[ "$left" = 0 ] || echo "note: the statement before the failing one stayed applied. Before upgrading again, undo it by hand or ship a migration that accepts it (IF NOT EXISTS)"

# Helm gave up, but the job still retries. Left alone, a retry could record a
# new failure after the old one is resolved.
echo "\$ kubectl -n agentops delete job agentops-migrate --cascade=foreground"
k delete job agentops-migrate --cascade=foreground >/dev/null
if operator_job local migrate deploy; then fail "a later migration was not refused"; fi
k logs job/agentops-operator -c migrate | grep -q P3009 || fail "refused for another reason than P3009"
echo "ok: until it is resolved, Prisma refuses every later migration (P3009)"
cat <<TEXT
\$ helm template agentops deploy/chart <same -f and --set as the failed upgrade> --show-only templates/migrate.yaml \\
    | kubectl create --dry-run=client -f - -o json \\
    | jq '.metadata={name:"agentops-operator"} | .spec.backoffLimit=0 | .spec.template.spec.containers[0].command=["node","node_modules/prisma/build/index.js","migrate","resolve","--rolled-back","$migration"]' \\
    | kubectl -n agentops create -f -
TEXT
operator_job "$failing" migrate resolve --rolled-back "$migration" || { k logs job/agentops-operator -c migrate >&2; fail "migrate resolve"; }
echo "ok: the failed migration is marked as rolled back"

h upgrade agentops chart "${values[@]}" --set "$(tags "$fixed" "$fixed")" --wait --timeout 4m >"$tmp/helm.log" 2>&1 ||
  { cat "$tmp/helm.log" >&2; fail "the upgrade after the recovery"; }
pods_run "$fixed" || fail "not every pod runs the fixed version"
[ "$(db "select count(*) from information_schema.columns where table_name='runs' and column_name='$column'")" = 1 ] || fail "the fixed migration did not run"
stop_load || fail "a run was lost or failed, or a health check failed, around the failed migration"
workflow "after the recovery"
echo "ok: the next upgrade succeeds with the fixed migration, no health check failed, and no run was lost"
