#!/usr/bin/env bash
# Upgrades the kind-up.sh release to a new version, with a new database
# migration, while runs are active (K-15, K-16, K-17). Returns to the old
# version and removes the test migration, so it can be run again and again.
#
#   IMAGES=local ./check-upgrade.sh   the new version reuses the built images
#                                     instead of building the code in app/
#   MIGRATION_SQL='...'               replaces the test migration, to show that
#                                     the check fails on a harmful one (%col% is
#                                     the new column)
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=test/lib.sh
source test/lib.sh

require_healthy
stamp=$(date -u +%Y%m%d%H%M%S)
tag=next-$stamp
column=upgrade_check_$stamp
migration=${stamp}_upgrade_check
# The column is added and committed before the sleep, so no lock is held while
# the job lingers. A migration that keeps the lock would block every query.
sql=${MIGRATION_SQL:-"SET lock_timeout = '5s'; BEGIN; ALTER TABLE runs ADD COLUMN %col% text; COMMIT; SELECT pg_sleep(10);"}
sql=${sql//%col%/$column}

echo "building version $tag"
for target in web worker; do
  if [ "${IMAGES:-build}" = local ]; then docker tag "agentops-$target:local" "agentops-$target:$tag"
  else build --target "$target" --tag "agentops-$target:$tag" ../app; fi
  made+=("agentops-$target:$tag")
done
base=agentops-migrate:local
if [ "${IMAGES:-build}" != local ]; then
  base=agentops-migrate:$tag-base
  build --target migrate --tag "$base" ../app
  made+=("$base")
fi
columns+=("$column")
migration_image "$tag" "$base" "$migration" "$sql"
into_cluster "agentops-web:$tag" "agentops-worker:$tag" "agentops-migrate:$tag"

start_load
wait_load '.succeeded >= 1 and .unfinished >= 3'
# Watching also reports the previous job being deleted, so note which that is.
old_job=$(k get job agentops-migrate --ignore-not-found -o jsonpath='{.metadata.uid}')
# kubectl itself, not the k function, so that $! is the process to stop.
kubectl --context kind-agentops -n agentops get jobs -l app.kubernetes.io/component=migrate --watch-only -o jsonpath='{.metadata.uid}{"\n"}' >"$tmp/jobs" 2>/dev/null &
watch=$!

echo "upgrading while runs are active"
touch "$tmp/window"
began=$(date +%s)
h upgrade agentops chart "${values[@]}" --set "$(tags "$tag" "$tag")" --wait --timeout 4m >"$tmp/helm.log" 2>&1 &
upgrade=$!

# While the migration job is still running and the column is already there, old
# code must go on creating and finishing runs, and no read may wait on a lock.
job_active() { [ "$(k get job agentops-migrate -o jsonpath='{.status.active}' 2>/dev/null)" = 1 ]; }
first=
last=
since=0
until_=0
blocked=0
while kill -0 "$upgrade" 2>/dev/null; do
  if job_active; then
    if row=$(db "set lock_timeout='1s'; select count(*), count(*) filter (where status='succeeded') from runs
        where exists (select 1 from information_schema.columns where table_name='runs' and column_name='$column')" 2>"$tmp/db.log"); then
      if [ "${row%|*}" -gt 0 ] && job_active; then
        [ -n "$first" ] || { first=$row since=$SECONDS; }
        last=$row until_=$SECONDS
      fi
    elif grep -q 'lock timeout' "$tmp/db.log"; then
      blocked=$((blocked + 1))
    fi
  fi
  sleep 0.5
done
wait "$upgrade" || { cat "$tmp/helm.log" >&2; fail "helm upgrade"; }
seconds=$(($(date +%s) - began))
rm "$tmp/window"
sleep 2
stop_load || fail "a run was lost or failed, or a health check failed, during the upgrade"
kill "$watch" 2>/dev/null || true
report() { jq -r "$1" "$tmp/load.json"; }

active=$(report '[.window.activeAtStart // {} | .[]] | add // 0')
[ "$active" -gt 0 ] || fail "no run was in progress when the upgrade began, so this proves nothing"
echo "ok: $active runs were in progress when the upgrade began, $(report .window.acceptedDuring) were accepted and $(report .window.finishedDuring) finished during it"
echo "ok: all $(report .accepted) accepted runs reached a final state, $(report .succeeded) succeeded, $(report '.failed | length') failed by the mock provider (K-17)"
echo "ok: $(report .health.total) health checks, none failed, longest gap $(report .health.longestGapMs) ms"
refused=$(report '.starts.rejected + .starts.errored + .approvals.rejected + .approvals.networkErrors')
[ "$refused" = 0 ] || echo "warn: $refused start or approve requests were refused or errored: $(report '.starts.samples + .approvals.samples | join("; ")')"

[ "$blocked" = 0 ] || fail "the migration held a lock that blocked reads of runs for over a second ($blocked times)"
[ $((until_ - since)) -ge 6 ] || fail "the new column was readable for only $((until_ - since))s of the job's 10s sleep"
created=$((${last%|*} - ${first%|*}))
done_=$((${last#*|} - ${first#*|}))
{ [ "$created" -gt 0 ] && [ "$done_" -gt 0 ]; } || fail "while the migration ran, $created runs were created and $done_ finished"
echo "ok: with the column added and the job still running, old code created $created runs and finished $done_ in $((until_ - since))s (K-16)"

jobs_seen=$(sort -u "$tmp/jobs" | grep -vx "${old_job:-none}" || true)
[ "$(grep -c . <<<"$jobs_seen")" = 1 ] || fail "expected one new migration job, saw: $jobs_seen"
[ "$(k get job agentops-migrate -o json | jq -c '[.status.succeeded, .status.failed // 0]')" = "[1,0]" ] || fail "the migration job did not succeed first time"
[ "$(k get pods -l app.kubernetes.io/component=migrate -o name | grep -c .)" = 1 ] || fail "more than one migration pod"
[ "$(db "select count(*), count(finished_at) from _prisma_migrations where migration_name='$migration'")" = "1|1" ] || fail "the migration was not applied exactly once"
for part in web worker; do
  k exec "deploy/agentops-$part" -- sh -c '[ ! -e /app/node_modules/prisma ] && [ -z "$(find /app -name migration.sql)" ]' ||
    fail "the $part image could run migrations"
done
echo "ok: one migration job applied it once, and web and worker have nothing to migrate with (K-15)"
[ "$(db "select count(*) from information_schema.columns where table_name='runs' and column_name='$column'")" = 1 ] || fail "the column is missing"
pods_run "$tag" || fail "not every web and worker pod runs $tag"
echo "ok: the new column exists and every web and worker pod runs $tag"
echo "ok: the upgrade took ${seconds}s"
