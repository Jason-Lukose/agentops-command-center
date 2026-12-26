# Shared by check-upgrade.sh and check-rollback.sh. Sourced from deploy/.
# shellcheck shell=bash
k() { kubectl --context kind-agentops -n agentops "$@"; }
h() { helm --kube-context kind-agentops -n agentops "$@"; }
fail() { echo "FAIL: $*" >&2; k get pods >&2; exit 1; }
site=https://agentops.localhost:8443
values=(-f values-demo.yaml -f kind/values-local.yaml)
# Keep monitoring and autoscaling on if monitoring-up.sh turned them on.
if [ "$(h get values agentops -o json | jq '.monitoring.enabled // false')" = true ]; then
  values+=(-f kind/values-monitoring.yaml)
fi
tmp=$(mktemp -d)
load_pid=
start_rev=
made=()    # image names to remove afterwards
columns=() # test columns to remove from the database

# Over the socket inside the pod, so no password is needed or shown.
db() { k exec agentops-postgresql-0 -- psql -U agentops -d agentops -v ON_ERROR_STOP=1 -qtAc "$1"; }

# Every check starts on a healthy release and returns to it.
require_healthy() {
  [ "$(h status agentops -o json | jq -r .info.status)" = deployed ] || fail "the release is not healthy to begin with"
  start_rev=$(h history agentops -o json | jq 'last.revision')
  curl -sf -K .local/curl.conf $site/api/health/ready >/dev/null || fail "the site is not ready to begin with"
}

# One build at a time: Docker has little memory on a laptop.
build() { docker build --quiet --provenance=false "$@" >/dev/null; }
migration_image() { # tag, base image, migration name, SQL
  build --tag "agentops-migrate:$1" --build-arg "BASE=$2" --build-arg "NAME=$3" --build-arg "SQL=$4" - <test/migrate.Dockerfile
  made+=("agentops-migrate:$1")
}
into_cluster() { kind load docker-image --name agentops "$@" --quiet; }
tags() { echo "images.web.tag=$1,images.worker.tag=$1,images.migrate.tag=$2"; }

start_load() {
  rm -f "$tmp"/status "$tmp"/window
  # At most 6 unfinished runs: two workers finish about one every two seconds,
  # and an unlimited queue would take minutes to empty.
  node load.mjs --rate 2 --max-active 6 --status-file "$tmp/status" --window-file "$tmp/window" >"$tmp/load.json" &
  load_pid=$!
}
load_value() { jq "$1" "$tmp/status" 2>/dev/null || echo 0; }
wait_load() { # jq condition on the live counts
  for _ in $(seq 120); do
    [ "$(load_value "$1")" = true ] && return
    kill -0 "$load_pid" 2>/dev/null || fail "the load client stopped early"
    sleep 0.5
  done
  fail "the load never reached: $1"
}
stop_load() {
  local rc=0
  kill -TERM "$load_pid"
  wait "$load_pid" || rc=$?
  load_pid=
  return $rc
}

clean_up() {
  local rc=$? image column
  set +e
  [ -z "$load_pid" ] || kill -KILL "$load_pid" 2>/dev/null
  jobs -p | xargs -r kill 2>/dev/null
  if [ -n "$start_rev" ]; then
    if [ "$(h history agentops -o json | jq 'last.revision')" != "$start_rev" ]; then
      echo "returning to revision $start_rev"
      k delete job agentops-migrate agentops-operator --ignore-not-found --cascade=foreground >/dev/null
      h rollback agentops "$start_rev" --wait --timeout 3m >/dev/null || { echo "FAIL: could not return to revision $start_rev" >&2; rc=1; }
    fi
    k delete job agentops-operator --ignore-not-found >/dev/null
    # helm rollback never undoes a migration, so the test removes its own.
    for column in ${columns[@]+"${columns[@]}"}; do
      db "set client_min_messages=warning; set lock_timeout='10s'; alter table runs drop column if exists $column" >/dev/null
    done
    db "delete from _prisma_migrations where migration_name like '%\\_upgrade\\_check'" >/dev/null
  fi
  for image in ${made[@]+"${made[@]}"}; do
    docker rmi "$image" >/dev/null 2>&1
    # ctr removes this one name. crictl would also remove other tags of the same image.
    docker exec agentops-control-plane ctr -n k8s.io images rm "docker.io/library/$image" >/dev/null 2>&1
  done
  rm -rf "$tmp"
  exit $rc
}
trap clean_up EXIT
trap 'exit 130' INT TERM

# Web and worker pods that are staying: all of them must be Ready on this tag.
pods_run() { # tag
  k get pods -l 'app.kubernetes.io/component in (web,worker)' -o json | jq -e --arg tag "$1" '
    [.items[] | select(.metadata.deletionTimestamp == null)] | length >= 2 and all(.[];
      (.spec.containers[0].image == "agentops-\(.metadata.labels["app.kubernetes.io/component"]):\($tag)")
      and any(.status.conditions[]; .type == "Ready" and .status == "True"))' >/dev/null
}
