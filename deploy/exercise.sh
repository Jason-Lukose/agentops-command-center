#!/usr/bin/env bash
# The failure exercise (K-26): a fault chosen at random is injected into the
# kind-up.sh cluster, and the responder works from docs/RUNBOOK.md without being
# told which.
#
#   ./exercise.sh start    inject, and keep a little work flowing
#   ./exercise.sh reveal   show the fault and the times (after the diagnosis)
#   ./exercise.sh end      restore the original release
#
# The answer is in deploy/.local/exercise. Responders: do not look in
# deploy/.local or at the process list, and do not scroll to the fault scripts.
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=faults/lib.sh
source faults/lib.sh

box=.local/exercise
sealed=$box/sealed # base64, so that a glance does not give it away
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
unseal() { openssl base64 -d <"$sealed"; }
fault_of() { unseal | sed -n "s/^$1: //p"; }

stop_traffic() {
  local pid
  pid=$(cat "$box/traffic.pid" 2>/dev/null) || return 0
  # Only if that process is still ours.
  case $(ps -p "$pid" -o command= 2>/dev/null) in *exercise.sh\ __traffic*) kill "$pid" ;; esac
  rm -f "$box/traffic.pid"
}

case ${1:-} in
  start)
    [ ! -e "$sealed" ] || fail "an exercise is running. Finish it with: deploy/exercise.sh end"
    [ ! -e "$state" ] || fail "a fault is already injected. Restore it first"
    mkdir -p "$box"
    choices=(pods-not-starting:image pods-not-starting:secret stuck-queue: database-down:
      redis-full:full redis-full:down llm-failing:503 llm-failing:401 failed-migration:)
    faults=(pods-not-starting stuck-queue database-down redis-full llm-failing failed-migration)
    # Every fault is equally likely, then every variant of it.
    name=${faults[$((RANDOM % ${#faults[@]}))]}
    variants=()
    for choice in "${choices[@]}"; do
      [ "${choice%%:*}" != "$name" ] || variants+=("$choice")
    done
    choice=${variants[$((RANDOM % ${#variants[@]}))]}
    began=$(now)
    write_sealed() { printf 'fault: %s\nvariant: %s\nbegan: %s\ninjected: %s\n' "$name" "${choice#*:}" "$began" "$1" | openssl base64 >"$sealed"; }
    write_sealed unfinished
    echo "injecting. This can take a few minutes"
    # The output would name the fault.
    if ! VARIANT=${choice#*:} "faults/$name.sh" inject >"$box/inject.log" 2>&1; then
      "faults/$name.sh" restore >>"$box/inject.log" 2>&1 || fail "injection and restore failed. Details, which give the answer away: deploy/$box/inject.log"
      rm -f "$sealed"
      fail "injection failed and was undone. Details, which give the answer away: deploy/$box/inject.log"
    fi
    write_sealed "$(now)"
    nohup "$PWD/exercise.sh" __traffic >/dev/null 2>&1 &
    echo $! >"$box/traffic.pid"
    echo "The exercise has begun ($(now)). Start at docs/RUNBOOK.md and note the time of each step."
    ;;
  __traffic)
    for _ in $(seq 720); do # Stops by itself after about two hours.
      [ -e "$state" ] || exit 0
      traffic_once || true
      sleep 10
    done
    ;;
  reveal)
    [ -e "$sealed" ] || fail "no exercise is running"
    unseal
    echo "revealed: $(now)"
    ;;
  end)
    [ -e "$sealed" ] || fail "no exercise is running"
    stop_traffic
    name=$(fault_of fault)
    echo "restoring"
    "faults/$name.sh" restore
    workloads_ready
    site_ready
    new_workflow_succeeds
    unseal
    echo "ended: $(now)"
    rm -rf "$box"
    ;;
  *) echo "usage: $0 start|reveal|end" >&2; exit 2 ;;
esac
