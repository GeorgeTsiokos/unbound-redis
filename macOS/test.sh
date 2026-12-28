#!/usr/bin/env bash
# Test a running stack (start it with ./up.sh first). Uses macOS's built-in dig.
#   1. a first query succeeds and lands in Redis
#   2. after restarting only Unbound, the answer comes from Redis and a repeat query hits memory
#   3. the local health.unbound.local. name answers
# The upstream-outage test is covered by the Linux tests (tests/compose-test.sh), not here.
#
# Usage: DNS_PORT=1053 ./test.sh
set -euo pipefail

DNS_PORT="${DNS_PORT:-1053}"
REDIS_NAME=unbound-redis-redis
UNBOUND_NAME=unbound-redis-unbound
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/unbound-redis"
ADMIN_PASS_FILE="$STATE_DIR/admin-password"
NAME=example.com

die() { echo "error: $*" >&2; exit 1; }
fail() {
  echo "FAIL: $*" >&2
  if command -v container >/dev/null; then
    container logs "$UNBOUND_NAME" 2>&1 | tail -20 >&2 || true
  fi
  exit 1
}
q() { dig @127.0.0.1 -p "$DNS_PORT" "$1" A +tries=1 +time=5 +noall +comments +answer; }
# The image has no shell, so call the binary directly.
stat() {
  container exec "$UNBOUND_NAME" /usr/sbin/unbound-control -c /etc/unbound/unbound.conf stats_noreset \
    | tr -d '\r' | awk -F= -v k="$1" '$1==k{print $2}'
}
redis_admin() {
  # shellcheck disable=SC2016
  container exec "$REDIS_NAME" sh -c \
    'REDISCLI_AUTH="$(awk '\''/^user admin / {sub(/^>/, "", $4); print $4}'\'' /etc/redis/users.acl)"; export REDISCLI_AUTH; exec redis-cli --user admin "$@"' \
    _ "$@"
}

[ "$(uname -s)" = Darwin ] || die "this script is for macOS"
command -v container >/dev/null || die "the 'container' CLI is not installed (https://github.com/apple/container/releases); if you use Docker on macOS, use docker-compose/ instead"
command -v dig >/dev/null || die "dig is required"
[ -s "$ADMIN_PASS_FILE" ] || die "missing $ADMIN_PASS_FILE (start the stack with ./up.sh first)"
unauth_out="$(container exec "$REDIS_NAME" redis-cli ping 2>&1 || true)"
grep -qi 'NOAUTH' <<<"$unauth_out" \
  || die "$REDIS_NAME did not reject unauthenticated PING with NOAUTH (got: $unauth_out)"
[ "$(redis_admin ping 2>/dev/null | tr -d '\r')" = PONG ] \
  || die "$REDIS_NAME is not running (start the stack with ./up.sh first)"
container exec "$UNBOUND_NAME" /usr/sbin/unbound-control -c /etc/unbound/unbound.conf status >/dev/null 2>&1 \
  || die "$UNBOUND_NAME is not running (start the stack with ./up.sh first)"

echo "1. first query reaches the upstream and lands in Redis"
answered=0
out=""
for _ in 1 2 3 4 5; do
  out="$(q "$NAME" 2>&1 || true)"
  if grep -q "status: NOERROR" <<<"$out"; then
    answered=1
    break
  fi
  sleep 2
done
[ "$answered" = 1 ] \
  || fail "no answer for $NAME on 127.0.0.1:$DNS_PORT (if ./up.sh used a different port, pass DNS_PORT=<port> ./test.sh): $out"
sleep 1
keys="$(redis_admin dbsize | tr -d '\r')"
[ "${keys:-0}" -gt 0 ] || fail "Redis is empty"
echo "   ok: $keys key(s) in Redis"

echo "2. restarted Unbound (empty memory cache) answers from Redis"
container stop "$UNBOUND_NAME" >/dev/null
container start "$UNBOUND_NAME" >/dev/null
ready=0
for _ in $(seq 1 30); do
  hc_out="$(q health.unbound.local. 2>/dev/null || true)"
  if grep -q "status: NOERROR" <<<"$hc_out"; then
    ready=1
    break
  fi
  sleep 1
done
[ "$ready" = 1 ] || fail "Unbound did not become ready after restart"
out="$(q "$NAME" 2>&1 || true)"
grep -q "status: NOERROR" <<<"$out" || fail "no answer after restart: $out"
hits="$(stat num.query.cachedb)"
[ "${hits:-0}" -gt 0 ] || fail "answer did not come from Redis (num.query.cachedb=${hits:-})"
echo "   ok: num.query.cachedb=$hits"
out="$(q "$NAME" 2>&1 || true)"
grep -q "status: NOERROR" <<<"$out" || fail "no answer on repeat query: $out"
hits2="$(stat num.query.cachedb)"
[ "${hits2:-0}" -eq "$hits" ] || fail "repeat query went to Redis again (num.query.cachedb $hits -> ${hits2:-})"
echo "   ok: repeat query served from memory (num.query.cachedb still $hits2)"

echo "3. the health check name answers locally"
hc="$(dig @127.0.0.1 -p "$DNS_PORT" health.unbound.local. +short 2>&1 || true)"
grep -qx '192\.0\.2\.97' <<<"$hc" || fail "health.unbound.local. did not answer 192.0.2.97: $hc"
echo "   ok"

echo "The upstream-outage test is covered by the Linux tests (tests/compose-test.sh)."
echo PASS
