#!/usr/bin/env bash
# Fault: the run queue is paused, as if left that way after maintenance. Every
# pod is Ready and every health check passes, but no run moves.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=faults/lib.sh
source faults/lib.sh

# The same Redis changes that BullMQ's Queue.pause() and Queue.resume() make.
# resume is the command in the runbook.
pause="if redis.call('EXISTS','bull:runs:wait')==1 then redis.call('RENAME','bull:runs:wait','bull:runs:paused') end; redis.call('HSET','bull:runs:meta','paused',1); redis.call('DEL','bull:runs:marker'); return 'paused'"
resume="if redis.call('EXISTS','bull:runs:paused')==1 then redis.call('RENAME','bull:runs:paused','bull:runs:wait') end; redis.call('HDEL','bull:runs:meta','paused'); redis.call('ZADD','bull:runs:marker',0,'0'); return 'resumed'"

inject() {
  redis EVAL "$pause" 0 >/dev/null
  [ "$(redis HEXISTS bull:runs:meta paused)" = 1 ] || fail "the queue did not pause"
  track_runs 3
}
fix() { redis EVAL "$resume" 0 >/dev/null; }
recovered() {
  [ "$(redis HEXISTS bull:runs:meta paused)" = 0 ] || fail "the queue is still paused"
  tracked_runs_finish
  new_workflow_succeeds
}
fault_main "$@"
