#!/usr/bin/env bash
# Proves K-01: every image runs as non-root on a read-only filesystem and
# contains no secrets. Needs no database, because liveness does not use one.
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "FAIL: $*" >&2; exit 1; }
cleanup() { docker rm -f agentops-check-web agentops-check-worker >/dev/null 2>&1 || true; }
trap cleanup EXIT
cleanup

for target in web worker migrate; do
  docker build --quiet --target "$target" --tag "agentops-$target:local" . >/dev/null
done

for target in web worker migrate; do
  image="agentops-$target:local"
  name="agentops-check-$target"
  [ "$target" = web ] && url=http://127.0.0.1:3000/api/health/live || url=http://127.0.0.1:8081/health/live

  uid=$(docker run --rm --entrypoint id "$image" -u)
  [ "$uid" != 0 ] || fail "$target runs as root"

  if [ "$target" != migrate ]; then # A job that exits. smoke.sh runs it, also read-only.
    docker run -d --name "$name" --read-only --cap-drop ALL --security-opt no-new-privileges \
      -e DATABASE_URL=postgresql://none@127.0.0.1:1/none -e REDIS_URL=redis://127.0.0.1:1 \
      -e PROVIDER_MODE=mock "$image" >/dev/null
    live=no
    for _ in $(seq 40); do
      if docker exec "$name" node -e "fetch('$url').then(r => process.exit(r.ok ? 0 : 1), () => process.exit(1))"; then
        live=yes; break
      fi
      sleep 0.25
    done
    [ "$live" = yes ] || { docker logs "$name" | tail -20; fail "$target is not live on a read-only filesystem"; }
  fi

  env_files=$(docker run --rm --entrypoint find "$image" / -xdev -name '.env*' -not -path '/proc/*' 2>/dev/null || true)
  [ -z "$env_files" ] || fail "$target contains $env_files"
  if docker history --no-trunc --format '{{.CreatedBy}}' "$image" | grep -iE 'password|api_key|postgresql://'; then
    fail "$target history contains a credential"
  fi

  size=$(docker image inspect "$image" --format '{{.Size}}')
  echo "ok: $target  uid=$uid  read-only  no .env  $((size / 1000000)) MB"
done
