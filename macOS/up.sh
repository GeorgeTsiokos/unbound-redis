#!/usr/bin/env bash
# Start Unbound + Redis with Apple's `container` CLI (macOS 26, Apple silicon).
#
#   CF_GATEWAY_ID=<location-id> ./up.sh                 forward to your Cloudflare Gateway location
#   UPSTREAM=cloudflare-dns ./up.sh                     forward to 1.1.1.1 over DoT instead
#
# Safe to rerun: existing containers with the same names are replaced.
set -euo pipefail

NETWORK=unbound-redis
REDIS_NAME=unbound-redis-redis
UNBOUND_NAME=unbound-redis-unbound
REDIS_IMAGE=redis:8.12-alpine@sha256:5af80107c1eeecb484a2269b80a26d12bfa6521787da4663bd9f19f60a163483
UNBOUND_IMAGE="${UNBOUND_IMAGE:-ghcr.io/georgetsiokos/unbound-redis:1.26.2}"
DNS_BIND="${DNS_BIND:-127.0.0.1}"
DNS_PORT="${DNS_PORT:-1053}"
UPSTREAM="${UPSTREAM:-gateway}"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/unbound-redis"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

die() { echo "error: $*" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || die "this script is for macOS"
[ "$(uname -m)" = arm64 ] || die "Apple silicon (arm64) is required"
major="$(sw_vers -productVersion | cut -d. -f1)"
[ "$major" -ge 26 ] || die "macOS 26 or later is required (found $(sw_vers -productVersion))"
command -v container >/dev/null || die "the 'container' CLI is not installed (https://github.com/apple/container/releases)"
command -v jq >/dev/null || die "jq is required (brew install jq)"
command -v openssl >/dev/null || die "openssl is required"

case "$UPSTREAM" in
  cloudflare-dns) ;;
  gateway)
    if [ -z "${CF_GATEWAY_ID:-}" ]; then
      die "set CF_GATEWAY_ID to your Gateway DNS location's DoT subdomain, or set UPSTREAM=cloudflare-dns"
    elif [ "$CF_GATEWAY_ID" = "your-location-id" ]; then
      die "CF_GATEWAY_ID cannot be the placeholder 'your-location-id'"
    elif ! [[ "$CF_GATEWAY_ID" =~ ^[A-Za-z0-9-]+$ ]]; then
      die "CF_GATEWAY_ID may only contain letters, digits and hyphens"
    fi
    ;;
  *)
    die "UPSTREAM must be 'gateway' or 'cloudflare-dns' (got '$UPSTREAM')"
    ;;
esac

echo "Starting the container system..."
container system start --enable-kernel-install

networks="$(container network list --quiet)"
if ! grep -qx "$NETWORK" <<<"$networks"; then
  echo "Creating network $NETWORK..."
  container network create "$NETWORK" >/dev/null
fi

# Replace any earlier run.
for name in "$UNBOUND_NAME" "$REDIS_NAME"; do
  container delete --force "$name" >/dev/null 2>&1 || true
done

# Generate ephemeral per-run credentials and cache secret seed.
# Keep $STATE_DIR at 0700 as the host-user boundary and $STATE_DIR/admin-password at 0600
# (unmounted), while mounted directories/files are 0755/0644 so container UIDs 999 and 65532
# can read them across virtiofs.
umask 077
mkdir -p "$STATE_DIR/conf/secret" "$STATE_DIR/redis"
chmod 700 "$STATE_DIR"
chmod 755 "$STATE_DIR/conf" "$STATE_DIR/conf/secret" "$STATE_DIR/redis"
unbound_pass="$(openssl rand -hex 16)"
admin_pass="$(openssl rand -hex 16)"
secret_seed="$(openssl rand -hex 16)"
cat > "$STATE_DIR/redis/users.acl" <<EOF
user default on >${unbound_pass} ~* -@all +get +set +setex +expire +select +ping
user admin on >${admin_pass} ~* &* +@all
EOF
printf '%s\n' "$admin_pass" > "$STATE_DIR/admin-password"
chmod 600 "$STATE_DIR/admin-password"
chmod 644 "$STATE_DIR/redis/users.acl"

echo "Starting Redis..."
container run -d --name "$REDIS_NAME" \
  --network "$NETWORK" \
  --read-only \
  --tmpfs /data:mode=1777 \
  -v "$STATE_DIR/redis:/etc/redis:ro" \
  --user 999:1000 \
  --cap-drop ALL \
  --memory 256M \
  "$REDIS_IMAGE" \
  redis-server --appendonly no --save "" --maxmemory 64mb --maxmemory-policy volatile-ttl --aclfile /etc/redis/users.acl >/dev/null

# Containers cannot find each other by bare hostname on a custom network yet
# (apple/container#1809), so read Redis's IP and put it in the config.
redis_ip=""
for _ in $(seq 1 30); do
  redis_ip="$(container inspect "$REDIS_NAME" 2>/dev/null \
    | jq -r '[(.[0].status.networks[]?, .[0].networks[]?) | (.ipv4Address // .address // empty)] | first // empty | split("/")[0]' 2>/dev/null || true)"
  [ -n "$redis_ip" ] && break
  sleep 1
done
[[ "$redis_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || die "could not read the Redis IP from 'container inspect $REDIS_NAME' (expected .[0].status.networks[].ipv4Address); is the container running?"

redis_ready=0
for _ in $(seq 1 30); do
  if [ "$(container exec -e "REDISCLI_AUTH=$admin_pass" "$REDIS_NAME" redis-cli --user admin ping 2>/dev/null | tr -d '\r')" = PONG ]; then
    redis_ready=1
    break
  fi
  sleep 1
done
[ "$redis_ready" = 1 ] || die "Redis did not respond to PING within 30s"

conf="$STATE_DIR/conf/unbound.conf"
if [ "$UPSTREAM" = cloudflare-dns ]; then
  awk -v ip="$redis_ip" '
    { gsub(/REDIS_IP/, ip) }
    /^    forward-addr:/ {
      if (!seen) {
        print "    forward-addr: 1.1.1.1@853#cloudflare-dns.com"
        print "    forward-addr: 1.0.0.1@853#cloudflare-dns.com"
        seen = 1
      }
      next
    }
    { print }' "$HERE/unbound.conf" > "$conf"
else
  sed -e "s|REDIS_IP|$redis_ip|" -e "s|your-location-id|$CF_GATEWAY_ID|g" "$HERE/unbound.conf" > "$conf"
fi
cat > "$STATE_DIR/conf/secret/cachedb.conf" <<EOF
cachedb:
    secret-seed: "${secret_seed}"
    redis-server-password: "${unbound_pass}"
EOF
chmod 644 "$conf" "$STATE_DIR/conf/secret/cachedb.conf"

echo "Starting Unbound..."
# A directory mount: single-file mounts are not supported.
container run -d --name "$UNBOUND_NAME" \
  --network "$NETWORK" \
  --read-only \
  --tmpfs /tmp \
  --user 65532:65532 \
  --cap-drop ALL \
  --memory 256M \
  -v "$STATE_DIR/conf:/etc/unbound:ro" \
  -p "$DNS_BIND:$DNS_PORT:5353/udp" \
  -p "$DNS_BIND:$DNS_PORT:5353/tcp" \
  "$UNBOUND_IMAGE" >/dev/null

unbound_ready=0
for _ in $(seq 1 30); do
  if container exec "$UNBOUND_NAME" /usr/sbin/unbound-control -c /etc/unbound/unbound.conf status >/dev/null 2>&1; then
    unbound_ready=1
    break
  fi
  sleep 1
done
if [ "$unbound_ready" != 1 ]; then
  container logs "$UNBOUND_NAME" 2>&1 | tail -20 >&2 || true
  die "Unbound did not become ready within 30s"
fi

query_host="$DNS_BIND"
[ "$query_host" = 0.0.0.0 ] && query_host=127.0.0.1
echo
echo "Up. Query it with:"
echo "  dig @$query_host -p $DNS_PORT example.com"
if [ "$DNS_BIND" != 127.0.0.1 ]; then
  echo "Note: listening on $DNS_BIND, so other machines on your network can query it."
fi
