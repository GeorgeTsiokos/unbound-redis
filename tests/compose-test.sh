#!/usr/bin/env bash
# End-to-end test for docker-compose/: proves that
#   1. a first query reaches the upstream over DoT and lands in Redis
#   2. a restarted Unbound (empty memory cache) answers from Redis
#   3. with the upstream unreachable and the record expired, the stale answer is served
#   4. a name never seen before fails during that outage (the documented limit)
#   5. with Redis stopped too, Unbound keeps answering from memory
#
# Usage: IMAGE=unbound-redis:dev [CF_GATEWAY_ID=<location-id>] tests/compose-test.sh
set -euo pipefail
export MSYS_NO_PATHCONV=1   # Git Bash on Windows: keep container paths as-is

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="${IMAGE:-unbound-redis:dev}"
if [ -n "${CF_GATEWAY_ID:-}" ] && ! [[ "$CF_GATEWAY_ID" =~ ^[A-Za-z0-9-]+$ ]]; then
  echo "FAIL: CF_GATEWAY_ID may only contain letters, digits and hyphens" >&2
  exit 1
fi
WORK="$(mktemp -d)"
cp "$ROOT/docker-compose/compose.yaml" "$ROOT/docker-compose/unbound.conf" \
  "$ROOT/docker-compose/users.acl" "$ROOT/docker-compose/cachedb-secret.conf" "$WORK/"
cd "$WORK"
export COMPOSE_PROJECT_NAME=unbound-redis-test

rand_hex() { openssl rand -hex 16 2>/dev/null || LC_ALL=C tr -dc 'a-f0-9' </dev/urandom | head -c 32; }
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

# Test config: a 20-second TTL ceiling so records expire quickly, and the upstream.
# With CF_GATEWAY_ID set the upstream is your Gateway DoT location (the ID is never printed).
# Without it, Cloudflare 1.1.1.1 / 1.0.0.1 over DoT is used (still TLS with certificate verification).
# Edit unbound.conf with awk and a temp file (portable: no GNU-only sed -i, no \n in sed).
USE_CF=0
if [ -n "${CF_GATEWAY_ID:-}" ]; then
  USE_CF=1
  echo "upstream: Cloudflare Gateway DoT location (from CF_GATEWAY_ID)"
else
  echo "upstream: 1.1.1.1 / 1.0.0.1 over DoT (CF_GATEWAY_ID not set)"
fi
USE_CF="$USE_CF" GW="${CF_GATEWAY_ID:-}" awk '
  $0 == "    prefetch: yes" { print; print "    cache-max-ttl: 20"; next }
  /^    forward-addr:/ && ENVIRON["USE_CF"] == "0" {
    if (!seen) {
      print "    forward-addr: 1.1.1.1@853#cloudflare-dns.com"
      print "    forward-addr: 1.0.0.1@853#cloudflare-dns.com"
      seen = 1
    }
    next
  }
  ENVIRON["GW"] != "" { gsub(/your-location-id/, ENVIRON["GW"]) }
  { print }' unbound.conf > unbound.conf.new && mv unbound.conf.new unbound.conf
# Test-only overrides: the locally built image, no host ports, and a client to query from.
cat > compose.override.yaml <<YML
services:
  unbound:
    image: ${IMAGE}
    ports: !reset []
  client:
    image: alpine:3.25
    command: ["sh", "-c", "apk add -q bind-tools && touch /tmp/ready && sleep infinity"]
    networks: [backend, egress]
YML

cleanup() { docker compose down -v >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; docker compose logs unbound 2>&1 | tail -20 >&2 || true; exit 1; }
q() { docker compose exec -T client dig @unbound -p 5353 "$1" A +tries=1 +time=3 +noall +answer +comments; }
stat() { docker compose exec -T unbound /usr/sbin/unbound-control -c /etc/unbound/unbound.conf stats_noreset | tr -d '\r' | awk -F= -v k="$1" '$1==k{print $2}'; }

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

echo "1. first query reaches the upstream over DoT and lands in Redis"
# The first DoT query pays for a cold TLS handshake, so allow a few attempts.
answered=0
for _ in 1 2 3 4 5; do
  if q "$NAME" | grep "status: NOERROR" >/dev/null; then answered=1; break; fi
  sleep 2
done
[ "$answered" = 1 ] || fail "no answer from upstream"
sleep 1
if grep -q PONG <<<"$(docker compose exec -T redis redis-cli ping 2>/dev/null || true)"; then
  fail "Redis answered unauthenticated PING (ACL not enforced)"
fi
keys=$(docker compose exec -T -e REDISCLI_AUTH="$admin_pass" redis redis-cli --user admin dbsize | tr -d '\r')
[ "$keys" -gt 0 ] || fail "Redis is empty"
echo "   ok: $keys key(s) in Redis"

echo "2. restarted Unbound (empty memory cache) answers from Redis"
docker compose restart unbound >/dev/null 2>&1
ready=0
for _ in $(seq 1 30); do
  hc_out="$(q health.check 2>/dev/null || true)"
  if grep -q "status: NOERROR" <<<"$hc_out"; then
    ready=1
    break
  fi
  sleep 1
done
[ "$ready" = 1 ] || fail "Unbound did not become ready after restart"
q "$NAME" | grep "status: NOERROR" >/dev/null || fail "no answer after restart"
hits=$(stat num.query.cachedb)
[ "${hits:-0}" -gt 0 ] || fail "answer did not come from Redis (num.query.cachedb=${hits:-})"
echo "   ok: num.query.cachedb=$hits"
# The Redis hit refilled Unbound's memory cache, so the same query must not reach Redis again.
q "$NAME" | grep "status: NOERROR" >/dev/null || fail "no answer on repeat query"
hits2=$(stat num.query.cachedb)
[ "${hits2:-0}" -eq "$hits" ] || fail "repeat query went to Redis again (num.query.cachedb $hits -> ${hits2:-})"
echo "   ok: repeat query served from memory (num.query.cachedb still $hits2)"

echo "3. upstream unreachable: the expired answer is still served"
docker network disconnect "${COMPOSE_PROJECT_NAME}_egress" "$(docker compose ps -q unbound)"
sleep 22   # longer than cache-max-ttl, so the cached record has expired
out=$(q "$NAME")
echo "$out" | grep "status: NOERROR" >/dev/null || fail "no stale answer during outage: $out"
ttl=$(echo "$out" | awk '$4=="A"{print $2; exit}')
if ! { [[ "$ttl" =~ ^[0-9]+$ ]] && [ "$ttl" -le 30 ]; }; then
  fail "expected a stale reply TTL <= 30, got $ttl"
fi
echo "   ok: stale answer with TTL $ttl while the upstream is unreachable"

echo "4. a name never seen before fails during the outage (documented limit)"
if q "never-seen-$RANDOM.example.org" | grep "status: NOERROR" >/dev/null; then fail "unexpected answer for an uncached name"; fi
echo "   ok: uncached name does not resolve"

echo "5. Redis and upstream down: a hot name is still served from Unbound's small cache"
docker compose stop redis >/dev/null 2>&1
q "$NAME" | grep "status: NOERROR" >/dev/null || fail "no answer with Redis stopped"
docker compose exec -T client dig @unbound -p 5353 health.check +short | grep 127.0.0.1 >/dev/null || fail "health check name not answered"
echo "   ok: hot name and local health check still served"

echo PASS
