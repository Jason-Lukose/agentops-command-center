#!/usr/bin/env bash
# Fault: the bundled PostgreSQL is scaled to zero while runs are in progress. Its
# volume and data stay.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=faults/lib.sh
source faults/lib.sh

inject() {
  track_runs 4
  k scale statefulset agentops-postgresql --replicas=0 >/dev/null
  k wait --for=delete pod/agentops-postgresql-0 --timeout=120s >/dev/null
}
fix() {
  k scale statefulset agentops-postgresql --replicas=1 >/dev/null
  k rollout status statefulset/agentops-postgresql --timeout=300s >/dev/null
}
recovered() {
  workloads_ready
  site_ready
  # A run caught mid-step can be marked failed with a database error.
  FAILED_OK=1 tracked_runs_finish
  new_workflow_succeeds
}
fault_main "$@"
