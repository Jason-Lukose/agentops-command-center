#!/usr/bin/env bash
# Fault: an upgrade whose database migration fails halfway. Helm stops, the old
# version keeps serving, and Prisma refuses later migrations until this one is
# resolved. The fix is "A failed migration" in docs/OPERATIONS.md, followed by a
# rollback that returns the cluster to where it was.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=faults/lib.sh
source faults/lib.sh

inject() {
  local stamp tag column migration
  stamp=$(date -u +%Y%m%d%H%M%S)
  tag=failing-$stamp column=fault_check_$stamp migration=${stamp}_fault_check
  remember tag "$tag"
  remember column "$column"
  remember migration "$migration"
  # The division fails after the ALTER, which stays applied.
  docker build --quiet --provenance=false --tag "agentops-migrate:$tag" \
    --build-arg "BASE=${MIGRATE_BASE:-agentops-migrate:local}" --build-arg "NAME=$migration" \
    --build-arg "SQL=ALTER TABLE runs ADD COLUMN $column text; SELECT 1/0;" - <test/migrate.Dockerfile >/dev/null
  kind load docker-image --name agentops "agentops-migrate:$tag" --quiet
  track_runs 3
  if h upgrade agentops chart --reset-then-reuse-values --set "images.migrate.tag=$tag" --wait --timeout 45s >/dev/null 2>&1; then
    fail "helm reported success although the migration fails"
  fi
  [ "$(failed_rows "$migration")" != 0 ] || fail "Prisma recorded no failed migration, so nothing was injected"
}

failed_rows() { # migration name
  db "select count(*) from _prisma_migrations where migration_name='$1' and finished_at is null and rolled_back_at is null"
}

# The runbook's one-off job: the chart's migration job with another command.
resolve() { # migration name, migration image tag
  local values
  values=$(mktemp)
  h get values agentops -o yaml >"$values"
  k delete job agentops-operator --ignore-not-found --cascade=foreground >/dev/null
  h template agentops chart -f "$values" --set "images.migrate.tag=$2" --show-only templates/migrate.yaml |
    k create --dry-run=client -f - -o json |
    jq --arg name "$1" '.metadata = {name: "agentops-operator"} | .spec.backoffLimit = 0
      | .spec.template.spec.containers[0].command =
        ["node", "node_modules/prisma/build/index.js", "migrate", "resolve", "--rolled-back", $name]' |
    k create -f - >/dev/null
  rm -f "$values"
  k wait --for=condition=complete job/agentops-operator --timeout=2m >/dev/null || fail "migrate resolve"
  k delete job agentops-operator >/dev/null
}

fix() {
  local tag column migration
  tag=$(recall tag) column=$(recall column) migration=$(recall migration)
  [ -n "$tag" ] || return 0
  k delete job agentops-migrate --ignore-not-found --cascade=foreground >/dev/null
  # Undo the half-applied change by hand.
  db "set client_min_messages=warning; set lock_timeout='10s'; alter table runs drop column if exists $column" >/dev/null
  if [ "$(failed_rows "$migration")" != 0 ]; then
    resolve "$migration" "$tag"
  fi
  rollback_release
  # Cleaning up after the test, not part of the runbook: this migration exists
  # only here, so remove every trace of it.
  db "delete from _prisma_migrations where migration_name='$migration'" >/dev/null
  docker rmi "agentops-migrate:$tag" >/dev/null 2>&1 || true
  docker exec agentops-control-plane ctr -n k8s.io images rm "docker.io/library/agentops-migrate:$tag" >/dev/null 2>&1 || true
}
recovered() {
  [ "$(failed_rows "$(recall migration)")" = 0 ] || fail "Prisma still has a failed migration"
  workloads_ready
  site_ready
  tracked_runs_finish
  new_workflow_succeeds
}
fault_main "$@"
