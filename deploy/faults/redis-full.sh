#!/usr/bin/env bash
# Fault. VARIANT=full (default): something else writes into Redis until it is at
# maxmemory, and with noeviction it then refuses new jobs. VARIANT=down: Redis is
# scaled to zero.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=faults/lib.sh
source faults/lib.sh

inject() {
  local id max used
  track_runs 3
  case ${VARIANT:-full} in
    down)
      k scale statefulset agentops-redis --replicas=0 >/dev/null
      k wait --for=delete pod/agentops-redis-0 --timeout=120s >/dev/null
      ;;
    full)
      max=$(redis CONFIG GET maxmemory | tail -1)
      [ "$max" -gt 0 ] || fail "Redis has no maxmemory"
      # SETRANGE makes 1 MB values without sending 1 MB, so this is quick. Writes
      # start to fail once Redis is over its limit.
      seq $((max / 1048576 + 8)) | sed 's/.*/SETRANGE cache:report:& 1048575 x/' |
        k exec -i agentops-redis-0 -- redis-cli >/dev/null
      used=$(redis INFO memory | tr -d '\r' | sed -n 's/^used_memory://p')
      [ "$used" -ge "$max" ] || fail "Redis is not full: $used of $max bytes"
      # The web saves this run, cannot queue it, and says so. Workers queue it
      # later by themselves.
      ! id=$(start_run) || fail "a run was accepted although Redis is full"
      id=$(api "$site/api/runs?status=queued&limit=1" | jq -r '.runs[0].id // empty')
      [ -z "$id" ] || echo "$id" >>"$state/runs"
      ;;
    *) fail "unknown VARIANT" ;;
  esac
}
fix() {
  if [ "${VARIANT:-full}" = down ]; then
    k scale statefulset agentops-redis --replicas=1 >/dev/null
    k rollout status statefulset/agentops-redis --timeout=300s >/dev/null
  else
    # Only the foreign keys. bull:* and recovery:* belong to AgentOps.
    k exec agentops-redis-0 -- sh -c "redis-cli --scan --pattern 'cache:report:*' | xargs -r redis-cli UNLINK" >/dev/null
  fi
}
recovered() {
  workloads_ready
  site_ready
  # A job whose lock could not be renewed is queued again, not failed.
  tracked_runs_finish
  new_workflow_succeeds
}
fault_main "$@"
