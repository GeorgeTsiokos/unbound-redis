#!/usr/bin/env bash
# End-to-end test for docker-compose/: proves that
#   1. a first query reaches the upstream over DoT, lands in Redis, and Redis ACLs are enforced
#   2. a restarted Unbound (empty memory cache) answers from Redis and promotes repeat hits to memory
#   3. with the upstream unreachable and the record expired, the stale answer is served
#   3b. a restarted Unbound during that outage still serves the stale answer from Redis
#   4. a real uncached domain fails during that outage (the documented limit)
#   5. with Redis stopped too, Unbound keeps answering from memory (and serves health.unbound.local.)
#   6. with Redis still down and upstream restored, Unbound resolves misses upstream
#
# Usage: IMAGE=unbound-redis:dev tests/compose-test.sh
# Forwards upstream misses to 1.1.1.1 / 1.0.0.1 over DNS-over-TLS.
set -euo pipefail
export MSYS_NO_PATHCONV=1   # Git Bash on Windows: keep container paths as-is

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="${IMAGE:-unbound-redis:dev}"
WORK="$(mktemp -d)"
cp "$ROOT/docker-compose/compose.yaml" "$ROOT/docker-compose/unbound.conf" \
  "$ROOT/docker-compose/users.acl" "$ROOT/docker-compose/cachedb-secret.conf" "$WORK/"
cd "$WORK"
export COMPOSE_PROJECT_NAME=unbound-redis-test

rand_hex() {
  local val=""
  if command -v openssl >/dev/null 2>&1; then
    val="$(openssl rand -hex 16)"
  else
    # Ignore SIGPIPE (141) from tr when head closes the pipe after 32 bytes.
    val="$(LC_ALL=C tr -dc 'a-f0-9' </dev/urandom | head -c 32 || true)"
  fi
  [[ "$val" =~ ^[0-9a-f]{32}$ ]] || { echo "FAIL: failed to generate 32-char hex secret" >&2; exit 1; }
  printf '%s' "$val"
}
unbound_pass="$(rand_hex)"
admin_pass="$(rand_hex)"
secret_seed="$(rand_hex)"
for f in users.acl cachedb-secret.conf; do
  UP="$unbound_pass" AP="$admin_pass" SS="$secret_seed" awk '
    {
      gsub(/change-me-unbound-password/, ENVIRON["UP"])
      gsub(/change-me-admin-password/, ENVIRON["AP"])
      gsub(/change-me-secret-seed/, ENVIRON["SS"])
      print
    }' "$f" > "$f.new" && mv "$f.new" "$f"
done

# Test config: a 15-20 second TTL window so records stay fresh across the Step 2
# restart (even if 1.1.1.1 returns a 1-2 s remaining TTL) yet expire during Step 3's
# 22 s wait, and Cloudflare 1.1.1.1 / 1.0.0.1 over DoT (exercising TLS with
# certificate verification).
# Edit unbound.conf with awk and a temp file (portable: no GNU-only sed -i, no \n in sed).
echo "upstream: 1.1.1.1 / 1.0.0.1 over DoT"
awk '
  /^    cache-max-ttl:/ { print "    cache-min-ttl: 15"; print "    cache-max-ttl: 20"; next }
  /^    forward-addr:/ {
    if (!seen) {
      print "    forward-addr: 1.1.1.1@853#cloudflare-dns.com"
      print "    forward-addr: 1.0.0.1@853#cloudflare-dns.com"
      seen = 1
    }
    next
  }
  { print }' unbound.conf > unbound.conf.new && mv unbound.conf.new unbound.conf
# Test-only overrides: the locally built image, no host ports, and a client to query from.
cat > compose.override.yaml <<YML
services:
  unbound:
    image: ${IMAGE}
    ports: !reset []
  client:
    image: alpine:3.25@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc
    command: ["sh", "-c", "apk add -q bind-tools && touch /tmp/ready && sleep infinity"]
    networks: [backend, egress]
YML

cleanup() { docker compose down -v >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; docker compose logs unbound 2>&1 | tail -20 >&2 || true; exit 1; }
q() { docker compose exec -T client dig @unbound -p 5353 "$1" A +tries=1 +time=5 +noall +answer +comments; }
has_a_record() {
  grep -q 'status: NOERROR' <<<"$1" \
    && awk '$4 == "A" && $5 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ { found=1 } END { exit !found }' <<<"$1"
}
wait_unbound() {
  local ready=0 hc_out=""
  for _ in $(seq 1 30); do
    hc_out="$(q health.unbound.local. 2>/dev/null || true)"
    if has_a_record "$hc_out"; then
      ready=1
      break
    fi
    sleep 1
  done
  [ "$ready" = 1 ] || fail "Unbound did not become ready"
}
stat() { docker compose exec -T unbound /usr/sbin/unbound-control -c /etc/unbound/unbound.conf stats_noreset | tr -d '\r' | awk -F= -v k="$1" '$1==k{print $2}'; }
redis_admin() {
  docker compose exec -T redis sh -c \
    'REDISCLI_AUTH="$(awk '\''/^user admin / {sub(/^>/, "", $4); print $4}'\'' /etc/redis/users.acl)"; export REDISCLI_AUTH; exec redis-cli --user admin "$@"' \
    _ "$@"
}
redis_hits() {
  redis_admin info stats | tr -d '\r' | sed -n 's/^keyspace_hits://p'
}

if ! up_out="$(docker compose up -d --wait 2>&1)"; then
  fail "docker compose up failed: $up_out"
fi
ready=0
for _ in $(seq 1 60); do
  if docker compose exec -T client test -f /tmp/ready 2>/dev/null; then ready=1; break; fi
  sleep 2
done
[ "$ready" = 1 ] || fail "client container did not become ready"
docker compose exec -T unbound /usr/sbin/unbound-checkconf /etc/unbound/unbound.conf >/dev/null || fail "unbound-checkconf"
NAME=example.com
UNCACHED=iana.org

echo "1. first query reaches the upstream over DoT and lands in Redis"
# The first DoT query pays for a cold TLS handshake, so allow a few attempts.
answered=0
for _ in 1 2 3 4 5; do
  out="$(q "$NAME" 2>&1 || true)"
  if has_a_record "$out"; then answered=1; break; fi
  sleep 2
done
[ "$answered" = 1 ] || fail "no answer from upstream"
sleep 1
unauth_out="$(docker compose exec -T redis redis-cli ping 2>&1 || true)"
grep -qi 'NOAUTH' <<<"$unauth_out" || fail "Redis did not reject unauthenticated PING with NOAUTH (got: $unauth_out)"
keys=$(redis_admin dbsize | tr -d '\r')
[ "$keys" -gt 0 ] || fail "Redis is empty"
echo "   ok: $keys key(s) in Redis (ACL enforced)"

echo "2. restarted Unbound (empty memory cache) answers from Redis"
docker compose restart unbound >/dev/null 2>&1
wait_unbound
out="$(q "$NAME" 2>&1 || true)"
has_a_record "$out" || fail "no answer after restart: $out"
hits=$(stat num.query.cachedb)
[ "${hits:-0}" -gt 0 ] || fail "answer did not come from Redis (num.query.cachedb=${hits:-}, reply: $out)"
echo "   ok: num.query.cachedb=$hits"
# The Redis hit refilled Unbound's memory cache, so the same query must not reach Redis again.
out="$(q "$NAME" 2>&1 || true)"
has_a_record "$out" || fail "no answer on repeat query: $out"
hits2=$(stat num.query.cachedb)
[ "${hits2:-0}" -eq "$hits" ] || fail "repeat query went to Redis again (num.query.cachedb $hits -> ${hits2:-})"
echo "   ok: repeat query served from memory (num.query.cachedb still $hits2)"

echo "3. upstream unreachable: the expired answer is still served"
unbound_cid="$(docker compose ps -q unbound)"
docker network disconnect "${COMPOSE_PROJECT_NAME}_egress" "$unbound_cid"
sleep 22   # longer than cache-max-ttl, so the cached record has expired
expired_before=$(stat total.num.expired)
out="$(q "$NAME" 2>&1 || true)"
has_a_record "$out" || fail "no stale answer during outage: $out"
ttl="$(awk '!found && $4 == "A" { print $2; found = 1 }' <<<"$out")"
if ! { [[ "$ttl" =~ ^[0-9]+$ ]] && [ "$ttl" -le 30 ]; }; then
  fail "expected a stale reply TTL <= 30, got ${ttl:-empty}"
fi
expired_after=$(stat total.num.expired)
[ "${expired_after:-0}" -gt "${expired_before:-0}" ] || fail "total.num.expired did not increment (${expired_before:-0} -> ${expired_after:-0})"
echo "   ok: stale answer with TTL $ttl (total.num.expired=$expired_after) while upstream is unreachable"

echo "3b. restarted Unbound during outage serves stale answer from Redis"
docker compose restart unbound >/dev/null 2>&1
unbound_cid="$(docker compose ps -q unbound)"
unbound_nets="$(docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$unbound_cid")"
if grep -q "${COMPOSE_PROJECT_NAME}_egress" <<<"$unbound_nets"; then
  fail "egress network reattached after restart"
fi
wait_unbound
rhits_before="$(redis_hits)"
out="$(q "$NAME" 2>&1 || true)"
has_a_record "$out" || fail "no stale answer from Redis after restart during outage: $out"
ttl="$(awk '!found && $4 == "A" { print $2; found = 1 }' <<<"$out")"
if ! { [[ "$ttl" =~ ^[0-9]+$ ]] && [ "$ttl" -le 30 ]; }; then
  fail "expected a stale-from-Redis reply TTL <= 30, got ${ttl:-empty}"
fi
# Unbound counts cachedb-check-when-serve-expired replies under total.num.expired
# rather than num.query.cachedb; Redis keyspace_hits confirms the record came from Redis.
expired_outage=$(stat total.num.expired)
rhits_after="$(redis_hits)"
[ "${expired_outage:-0}" -gt 0 ] || fail "total.num.expired did not increment after restart (${expired_outage:-0})"
[ "${rhits_after:-0}" -gt "${rhits_before:-0}" ] || fail "Redis keyspace_hits did not increment (${rhits_before:-0} -> ${rhits_after:-0})"
echo "   ok: restarted Unbound served stale from Redis (TTL $ttl, expired=$expired_outage, redis keyspace_hits ${rhits_before:-0}->${rhits_after:-0})"

echo "4. a real uncached domain fails during the outage (documented limit)"
uncached_rc=0
uncached_out="$(q "$UNCACHED" 2>&1)" || uncached_rc=$?
if [ "$uncached_rc" -eq 0 ] && grep -Eq 'status: (NOERROR|NXDOMAIN)' <<<"$uncached_out"; then
  fail "unexpected answer for uncached domain $UNCACHED during outage: $uncached_out"
fi
echo "   ok: uncached domain $UNCACHED failed during outage (exit $uncached_rc)"

echo "5. Redis and upstream down: a hot name is still served from Unbound's small cache"
docker compose stop redis >/dev/null 2>&1
out="$(q "$NAME" 2>&1 || true)"
has_a_record "$out" || fail "no answer with Redis stopped: $out"
hc="$(docker compose exec -T client dig @unbound -p 5353 health.unbound.local. +short 2>&1 || true)"
grep -qx '192\.0\.2\.97' <<<"$hc" || fail "health check name not answered (got: $hc)"
echo "   ok: hot name and local health check still served"

echo "6. Redis down with upstream restored: Unbound fails open and resolves upstream"
docker network connect "${COMPOSE_PROJECT_NAME}_egress" "$unbound_cid"
# Step 3b restarted unbound while detached from egress (only attached to the internal
# backend network), leaving Docker's embedded DNS (127.0.0.11) without external forwarders.
# Restart unbound once egress is reattached so 127.0.0.11 restores external forwarding and
# getaddrinfo("redis") fails fast with NXDOMAIN instead of blocking 10s on SERVFAIL in musl
# while Redis is stopped.
docker restart "$unbound_cid" >/dev/null 2>&1
wait_unbound
answered=0
for _ in 1 2 3 4 5; do
  out="$(q "$UNCACHED" 2>&1 || true)"
  if has_a_record "$out"; then answered=1; break; fi
  sleep 2
done
[ "$answered" = 1 ] || fail "Unbound could not resolve $UNCACHED upstream while Redis was down: $out"
echo "   ok: resolved $UNCACHED upstream with Redis down"

echo PASS
