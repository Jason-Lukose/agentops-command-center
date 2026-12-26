#!/usr/bin/env bash
# Backs up the chart's bundled PostgreSQL to a file on this computer (K-19).
# Put it back with restore.sh. With an external database, use your provider's
# backups instead.
#
# Usage: backup.sh [options] <file>
#   -n, --namespace NAME   default agentops, or $AGENTOPS_NAMESPACE
#   -r, --release NAME     default agentops, or $AGENTOPS_RELEASE
#   -c, --context NAME     default the current context, or $AGENTOPS_CONTEXT
set -euo pipefail
fail() { echo "FAIL: $*" >&2; exit 1; }
usage() { sed -n '/^# Usage/,/--context/p' "$0" | cut -c3- >&2; exit 2; }

namespace=${AGENTOPS_NAMESPACE:-agentops}
release=${AGENTOPS_RELEASE:-agentops}
context=${AGENTOPS_CONTEXT:-}
file=
while [ $# -gt 0 ]; do
  case $1 in
    -n | --namespace) namespace=${2:?}; shift 2 ;;
    -r | --release) release=${2:?}; shift 2 ;;
    -c | --context) context=${2:?}; shift 2 ;;
    -*) usage ;;
    *) [ -z "$file" ] || usage; file=$1; shift ;;
  esac
done
[ -n "$file" ] || usage
# Fixed now, so that someone switching contexts meanwhile changes nothing.
context=${context:-$(kubectl config current-context)}
k() { kubectl --context "$context" -n "$namespace" "$@"; }
pod=$release-postgresql-0
in_pod() { k exec "$pod" -c postgresql "$@"; }

k get pod "$pod" >/dev/null || fail "no bundled PostgreSQL pod $pod in namespace $namespace ($context)"
[ ! -e "$file" ] || fail "$file already exists, and backups are never overwritten"

umask 077 # Only you can read the backup.
partial=$(mktemp "$file.partial.XXXXXX")
trap 'rm -f "$partial"' EXIT

# The variables are expanded inside the pod, over its local socket, so no
# password is typed, shown, or sent.
in_pod -- sh -c 'pg_dump -Fc --no-owner --no-privileges -U "$POSTGRES_USER" -d "$POSTGRES_DB"' >"$partial" ||
  fail "pg_dump failed. No backup was written"
# Reads the whole file back. "pg_restore --list" reads only the table of contents
# at the start, so it would accept a file that was cut short on the way here.
k exec -i "$pod" -c postgresql -- pg_restore -f /dev/null <"$partial" ||
  fail "the copy on this computer is incomplete or damaged. No backup was written"

[ ! -e "$file" ] || fail "$file appeared during the backup, and backups are never overwritten"
mv "$partial" "$file"
echo "ok: backup written to $file ($(wc -c <"$file" | tr -d ' ') bytes) and read back in full"
echo "It contains every run's input and output. Store it as carefully as the database itself."
