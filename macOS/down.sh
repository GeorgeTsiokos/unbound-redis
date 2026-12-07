#!/usr/bin/env bash
# Stop and remove the Unbound and Redis containers, network, rendered config, and ephemeral credentials.
set -euo pipefail

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/unbound-redis"

die() { echo "error: $*" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || die "this script is for macOS"
command -v container >/dev/null || die "the 'container' CLI is not installed (https://github.com/apple/container/releases)"

rc=0
removed=0

containers="$(container list --all --quiet 2>/dev/null || true)"
for name in unbound-redis-unbound unbound-redis-redis; do
  if grep -qx "$name" <<<"$containers"; then
    out=""
    status=0
    out="$(container delete --force "$name" 2>&1)" || status=$?
    if [ "$status" -eq 0 ]; then
      echo "Removed container: $name"
      removed=$((removed + 1))
    else
      echo "error removing container $name: $out" >&2
      rc=1
    fi
  fi
done

networks="$(container network list --quiet 2>/dev/null || true)"
if grep -qx "unbound-redis" <<<"$networks"; then
  out=""
  status=0
  out="$(container network delete unbound-redis 2>&1)" || status=$?
  if [ "$status" -eq 0 ]; then
    echo "Removed network: unbound-redis"
    removed=$((removed + 1))
  else
    echo "error removing network unbound-redis: $out" >&2
    rc=1
  fi
fi

# Also clean up legacy $STATE_DIR/redis/admin-password from older runs.
state_removed=0
for f in \
  "$STATE_DIR/admin-password" \
  "$STATE_DIR/conf/unbound.conf" \
  "$STATE_DIR/conf/secret/cachedb.conf" \
  "$STATE_DIR/redis/users.acl" \
  "$STATE_DIR/redis/admin-password"; do
  if [ -e "$f" ]; then
    rm -f "$f"
    state_removed=$((state_removed + 1))
  fi
done
if [ "$state_removed" -gt 0 ]; then
  echo "Removed $state_removed state file(s) under $STATE_DIR"
  removed=$((removed + state_removed))
fi

if [ "$removed" -eq 0 ] && [ "$rc" -eq 0 ]; then
  echo "Nothing to remove."
fi
exit "$rc"
