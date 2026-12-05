#!/usr/bin/env bash
# Stop and remove the Unbound and Redis containers, network, and rendered config.
set -euo pipefail

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/unbound-redis"

die() { echo "error: $*" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || die "this script is for macOS"
command -v container >/dev/null || die "the 'container' CLI is not installed (https://github.com/apple/container/releases)"

for name in unbound-redis-unbound unbound-redis-redis; do
  container delete --force "$name" >/dev/null 2>&1 || true
done
container network delete unbound-redis >/dev/null 2>&1 || true
rm -f "$STATE_DIR/conf/unbound.conf" "$STATE_DIR/conf/secret/cachedb.conf" \
  "$STATE_DIR/redis/users.acl" "$STATE_DIR/redis/admin-password"
echo "Removed the unbound-redis containers and network."
