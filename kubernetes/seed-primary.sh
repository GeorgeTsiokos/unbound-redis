#!/bin/sh
# Entrypoint of the Redis primary. POSIX sh (busybox in redis:alpine).
#
# 1. Seed. With no PersistentVolume a restarted primary boots empty, and every
#    replica would resync from it and lose the cache. If a replica still holds
#    data, copy it from that replica before taking writes. Finding a replica and
#    copying from it may take up to SEED_TIMEOUT seconds in total; after that the
#    primary gives up, detaches and starts empty.
# 2. Supervise. For the primary's whole life, every SUPERVISE_INTERVAL seconds,
#    point any replica that is a master, or follows another host, back at this
#    primary, and reset replication links stuck disconnected (>= 30s) so no replica is left
#    serving a frozen copy of the cache.
set -u

PORT=6379
REDISCLI_AUTH="$(cat /etc/redis-secret/admin-password)"
export REDISCLI_AUTH
# Short names resolve through the pod's DNS search path, so no cluster domain.
SELF="$(hostname).redis-headless"
REPLICA_COUNT="${REPLICA_COUNT:-2}"
SEED_TIMEOUT="${SEED_TIMEOUT:-120}"
SUPERVISE_INTERVAL="${SUPERVISE_INTERVAL:-15}"
deadline=$(( $(date +%s) + SEED_TIMEOUT ))

log() { echo "seed-primary: $*"; }
if grep -q 'change-me-' /etc/redis-secret/users.acl /etc/redis-secret/replication.conf /etc/redis-secret/admin-password; then
  log "ERROR: placeholder change-me-* credentials detected in /etc/redis-secret; replace secrets before deploying (see scripts/init-secrets.sh)" >&2
  exit 1
fi
replica() { echo "redis-replica-$1.redis-headless"; }
# Ask a peer, with a short timeout so a dead host never stalls the loop.
peer() { _h="$1"; shift; timeout 2 redis-cli --user admin -h "$_h" -p "$PORT" "$@" 2>/dev/null | tr -d '\r'; }
me() { timeout 2 redis-cli --user admin -p "$PORT" "$@" 2>/dev/null | tr -d '\r'; }
# field "<INFO output>" <name> prints that field's value.
field() { printf '%s\n' "$1" | sed -n "s/^$2://p"; }
expired() { [ "$(date +%s)" -ge "$deadline" ]; }

supervise() {
  while :; do
    if [ "$(field "$(me info replication)" role)" = master ]; then
      i=0
      while [ "$i" -lt "$REPLICA_COUNT" ]; do
        r="$(replica "$i")"
        info="$(peer "$r" info replication)"
        role="$(field "$info" role)"
        upstream="$(field "$info" master_host)"
        link="$(field "$info" master_link_status)"
        syncing="$(field "$info" master_sync_in_progress)"
        down_sec="$(field "$info" master_link_down_since_seconds)"
        # An empty role means the replica did not answer; try again next round.
        if [ "$role" = master ] || { [ "$role" = slave ] && [ "$upstream" != "$SELF" ]; }; then
          log "${r} is ${role}${upstream:+ of ${upstream}}, pointing it at ${SELF}"
          peer "$r" replicaof "$SELF" "$PORT" >/dev/null
        elif [ "$role" = slave ] && [ "$link" != up ] && [ "$syncing" != 1 ]; then
          log "WARN: ${r} follows ${SELF} but master_link_status=${link:-unknown} (down ${down_sec:-?}s)"
          case "$down_sec" in
            ''|*[!0-9]*) ;;
            *)
              if [ "$down_sec" -ge 30 ]; then
                log "${r} link down for ${down_sec}s, resetting replication to ${SELF}"
                peer "$r" replicaof no one >/dev/null
                peer "$r" replicaof "$SELF" "$PORT" >/dev/null
              fi
              ;;
          esac
        fi
        i=$((i + 1))
      done
    fi
    sleep "$SUPERVISE_INTERVAL"
  done
}

# Find a replica that holds data. Stop early once every replica has answered empty.
seed=""
keys=0
all_empty=no
empty=0
while :; do
  empty=0
  i=0
  while [ "$i" -lt "$REPLICA_COUNT" ]; do
    n="$(peer "$(replica "$i")" dbsize)"
    case "$n" in
      ''|*[!0-9]*) ;;
      0) empty=$((empty + 1)) ;;
      *) seed="$(replica "$i")"; keys="$n"; break 2 ;;
    esac
    i=$((i + 1))
  done
  if [ "$empty" -eq "$REPLICA_COUNT" ]; then
    all_empty=yes
    break
  fi
  expired && break
  sleep 2
done

set -- redis-server /etc/redis/redis.conf
if [ -n "$seed" ]; then
  log "${seed} holds ${keys} keys, rebuilding from it"
  # A replica that has lost its primary refuses to serve a sync, so detach the
  # seed first. The other replicas get NOMASTERLINK from us until we are loaded,
  # which keeps them from replicating an empty dataset.
  peer "$seed" replicaof no one >/dev/null
  set -- "$@" --replicaof "$seed" "$PORT"
elif [ "$all_empty" = yes ]; then
  log "all ${REPLICA_COUNT} replicas answered empty, starting empty"
else
  log "timed out after ${SEED_TIMEOUT}s waiting for replicas (${empty}/${REPLICA_COUNT} answered empty), starting empty"
fi

(
  if [ -n "$seed" ]; then
    synced=no
    while :; do
      info="$(me info replication)"
      if [ "$(field "$info" master_link_status)" = up ] && [ "$(field "$info" master_sync_in_progress)" = 0 ]; then
        synced=yes
        break
      fi
      expired && break
      sleep 1
    done
    promoted=no
    attempts=0
    while [ "$attempts" -lt 15 ]; do
      me replicaof no one >/dev/null
      if [ "$(field "$(me info replication)" role)" = master ]; then
        promoted=yes
        break
      fi
      attempts=$((attempts + 1))
      sleep 1
    done
    if [ "$promoted" != yes ]; then
      log "ERROR: failed to promote self to master after ${attempts} attempts; terminating"
      kill -TERM "$$" 2>/dev/null || true
      exit 1
    fi
    if [ "$synced" = yes ]; then
      peer "$seed" replicaof "$SELF" "$PORT" >/dev/null
      log "rebuilt $(me dbsize) keys, now primary"
    else
      log "no copy from ${seed} within ${SEED_TIMEOUT}s, starting empty ($(me dbsize) keys)"
    fi
  fi
  supervise
) &
exec "$@"
