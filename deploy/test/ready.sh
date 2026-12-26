# Sourced by the checks that start work right after an install or a restart.
# shellcheck shell=bash

# Waits until every web pod reaches both databases. One good answer from the
# site only speaks for the pod that gave it: another pod can still be
# reconnecting to Redis, and starting a run there is a 503 by design (ADR 0003).
web_ready() { # the kubectl function to use, already set to the right namespace
  local pods pod waiting
  for _ in $(seq 60); do
    pods=$("$1" get pods -l app.kubernetes.io/component=web --field-selector=status.phase=Running -o name)
    waiting=
    for pod in $pods; do
      "$1" exec "$pod" -- node -e '
        fetch("http://127.0.0.1:3000/api/health/ready").then((r) => r.json())
          .then((b) => process.exit(b.status === "ok" ? 0 : 1), () => process.exit(1))' >/dev/null 2>&1 || waiting=1
    done
    [ -z "$pods" ] || [ -n "$waiting" ] || return 0
    sleep 0.5
  done
  return 1
}
