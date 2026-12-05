#!/usr/bin/env bash
# Kubernetes test for kubernetes/ on a kind cluster with three worker nodes, one per zone.
# Proves:
#   1. placement: one Redis pod and one Unbound pod per node, and no PersistentVolumeClaims;
#      each Unbound pod reads from the Redis pod on its own node and writes to the primary;
#      a pod outside the NetworkPolicy cannot reach Redis
#   2. the primary pod is deleted: it rebuilds from a replica and no key is lost
#   3. the primary's node is lost: replicas keep their data and Unbound keeps answering;
#      after the node is declared out of service, the primary reschedules onto a node that
#      already runs a replica and rebuilds every key from it, three resolvers are Ready
#      again, and every replica follows the new primary
#   4. the primary's supervisor: a replica detached by hand is pointed back at the primary
#
# Usage: IMAGE=unbound-redis:dev [CF_GATEWAY_ID=<location-id>] tests/k8s-test.sh
# Without CF_GATEWAY_ID, Unbound forwards to 1.1.1.1 over DNS-over-TLS instead.
# Needs: docker, kind, kubectl. Set KEEP_CLUSTER=1 to leave the cluster running.
set -euo pipefail
export MSYS_NO_PATHCONV=1

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="${IMAGE:-unbound-redis:dev}"
if [ -n "${CF_GATEWAY_ID:-}" ] && ! [[ "$CF_GATEWAY_ID" =~ ^[A-Za-z0-9-]+$ ]]; then
  echo "FAIL: CF_GATEWAY_ID may only contain letters, digits and hyphens" >&2
  exit 1
fi
CLUSTER=unbound-redis
PRIMARY_HOST=redis-primary-0.redis-headless
WORK="$(mktemp -d)"
# Native path for kind/kubectl (Git Bash on Windows); a no-op on Linux.
native() { cygpath -m "$1" 2>/dev/null || echo "$1"; }

cleanup() {
  [ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT
k() { kubectl -n dns "$@"; }
fail() { echo "FAIL: $*" >&2; k get pods -o wide >&2 || true; exit 1; }
dbsize() { k exec "$1" -- env REDISCLI_AUTH="$ADMIN_PASS" redis-cli --user admin dbsize 2>/dev/null | tr -d '\r'; }
replication() { k exec "$1" -- env REDISCLI_AUTH="$ADMIN_PASS" redis-cli --user admin info replication 2>/dev/null | tr -d '\r'; }
node_of() { k get pod "$1" -o jsonpath='{.spec.nodeName}' 2>/dev/null || true; }
ready() { [ "$(k get pod "$1" -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null)" = true ]; }
wait_ready() { for _ in $(seq 1 100); do ready "$1" && return 0; sleep 3; done; fail "$1 never became ready"; }
dig_at() { grep -q . <<<"$(kubectl exec client -- dig @"$1" -p 5353 "$2" A +short +tries=1 +time=3 2>/dev/null)"; }
# True once the replica has a live link to the primary's stable name.
follows_primary() {
  local info; info="$(replication "$1")"
  grep -qx "master_host:$PRIMARY_HOST" <<<"$info" && grep -qx 'master_link_status:up' <<<"$info"
}
# Wait up to 30 s for a pod to hold the expected number of keys.
wait_keys() { for _ in $(seq 1 10); do [ "$(dbsize "$1")" = "$2" ] && return 0; sleep 3; done; fail "$1 holds $(dbsize "$1") keys, expected $2"; }
wait_follows() { for _ in $(seq 1 30); do follows_primary "$1" && return 0; sleep 3; done; fail "$1 does not follow $PRIMARY_HOST"; }

echo "0. cluster and manifests"
kind create cluster --config "$(native "$ROOT/tests/kind.yaml")" --wait 120s >/dev/null
# kind waits only for the control plane. Pods applied while workers are still tainted
# not-ready would all stack on the first Ready worker.
kubectl wait --for=condition=Ready nodes --all --timeout=180s >/dev/null
kind load docker-image "$IMAGE" --name "$CLUSTER" >/dev/null
cp -R "$ROOT/kubernetes" "$WORK/k"
# Edit with a temp file: BSD sed (macOS) and GNU sed disagree on -i.
edit() { local f="$1"; shift; sed "$@" "$f" > "$f.tmp" && mv "$f.tmp" "$f"; }
rand_hex() { openssl rand -hex 16 2>/dev/null || LC_ALL=C tr -dc 'a-f0-9' </dev/urandom | head -c 32; }
UNBOUND_PASS="$(rand_hex)"
ADMIN_PASS="$(rand_hex)"
SECRET_SEED="$(rand_hex)"
UP="$UNBOUND_PASS" AP="$ADMIN_PASS" SS="$SECRET_SEED" awk '
  {
    gsub(/change-me-unbound-password/, ENVIRON["UP"])
    gsub(/change-me-admin-password/, ENVIRON["AP"])
    gsub(/change-me-secret-seed/, ENVIRON["SS"])
    print
  }' "$WORK/k/redis-secret.yaml" > "$WORK/k/redis-secret.yaml.tmp" && mv "$WORK/k/redis-secret.yaml.tmp" "$WORK/k/redis-secret.yaml"
if [ -n "${CF_GATEWAY_ID:-}" ]; then
  edit "$WORK/k/unbound-configmap.yaml" "s/your-location-id/${CF_GATEWAY_ID}/g"
  echo "   upstream: the Gateway DNS location in CF_GATEWAY_ID"
else
  awk '
    /^        forward-addr:/ {
      if (!seen) {
        print "        forward-addr: 1.1.1.1@853#cloudflare-dns.com"
        print "        forward-addr: 1.0.0.1@853#cloudflare-dns.com"
        seen = 1
      }
      next
    }
    { print }' "$WORK/k/unbound-configmap.yaml" > "$WORK/k/unbound-configmap.yaml.tmp" \
    && mv "$WORK/k/unbound-configmap.yaml.tmp" "$WORK/k/unbound-configmap.yaml"
  edit "$WORK/k/network-policy.yaml" -e 's|162\.159\.36\.5/32|1.1.1.1/32|' -e 's|162\.159\.46\.5/32|1.0.0.1/32|'
  echo "   upstream: 1.1.1.1 / 1.0.0.1 over DoT (CF_GATEWAY_ID not set)"
fi
if [[ "$IMAGE" == *@* ]]; then
  newName="${IMAGE%@*}"
  if [[ "${newName##*/}" == *:* ]]; then
    newName="${newName%:*}"
  fi
  digest="${IMAGE#*@}"
  if [ -z "$newName" ] || [ -z "$digest" ]; then
    fail "IMAGE must include a tag or digest (got '$IMAGE')"
  fi
  image_field="digest: ${digest}"
elif [[ "${IMAGE##*/}" == *:* ]]; then
  newName="${IMAGE%:*}"
  newTag="${IMAGE##*:}"
  if [ -z "$newName" ] || [ -z "$newTag" ]; then
    fail "IMAGE must include a tag or digest (got '$IMAGE')"
  fi
  image_field="newTag: ${newTag}"
else
  fail "IMAGE must include a tag or digest (got '$IMAGE')"
fi
cat >> "$WORK/k/kustomization.yaml" <<YML
images:
  - name: ghcr.io/georgetsiokos/unbound-redis
    newName: ${newName}
    ${image_field}
YML
kubectl apply -k "$(native "$WORK/k")" >/dev/null
# A DNS client outside the restricted namespace, on the control plane so losing a worker never takes it down.
kubectl run client --image=alpine:3.25 --restart=Never \
  --overrides='{"spec":{"nodeSelector":{"node-role.kubernetes.io/control-plane":""},"tolerations":[{"key":"node-role.kubernetes.io/control-plane","operator":"Exists","effect":"NoSchedule"}]}}' \
  -- sh -c 'apk add -q bind-tools redis && touch /tmp/ready && sleep infinity' >/dev/null
for p in redis-primary-0 redis-replicas-0 redis-replicas-1; do wait_ready "$p"; done
k rollout status deploy/unbound --timeout=300s >/dev/null
# Unbound keeps its Redis connections, and each one's endpoint is fixed when it connects.
# Restart the resolvers now that every Redis pod is ready, so each read connection is
# placed with all three Redis pods to choose from (see kubernetes/README.md).
k rollout restart deploy/unbound >/dev/null
k rollout status deploy/unbound --timeout=300s >/dev/null
for _ in $(seq 1 60); do [ "$(k get pods -l app.kubernetes.io/name=unbound --no-headers | wc -l | tr -d " ")" = 3 ] && break; sleep 2; done
for _ in $(seq 1 60); do kubectl exec client -- test -f /tmp/ready 2>/dev/null && break; sleep 2; done
kubectl exec client -- redis-cli -v >/dev/null 2>&1 || fail "the client pod has no redis-cli"

echo "1. placement"
per_node() { k get pods -l "app.kubernetes.io/name=$1" -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort | uniq -c | awk '{print $1}' | sort | tr '\n' ' '; }
[ "$(per_node redis)" = "1 1 1 " ] || fail "expected one Redis pod per node, got: $(per_node redis)"
[ "$(per_node unbound)" = "1 1 1 " ] || fail "expected one Unbound pod per node, got: $(per_node unbound)"
pvcs=$(k get pvc --no-headers 2>/dev/null | wc -l | tr -d ' ')
[ "$pvcs" = 0 ] || fail "expected a memory-only cache, found $pvcs PersistentVolumeClaims"
echo "   ok: one Redis and one Unbound pod per node; 0 PersistentVolumeClaims"
# The client sits outside the NetworkPolicy's allowed pods: it may query Unbound but not Redis.
primary_ip=$(k get pod redis-primary-0 -o jsonpath='{.status.podIP}')
if kubectl exec client -- env REDISCLI_AUTH="$ADMIN_PASS" timeout 5 redis-cli --user admin -h "$primary_ip" ping 2>/dev/null | grep -q PONG; then
  fail "a pod outside the NetworkPolicy reached Redis"
fi
echo "   ok: NetworkPolicy keeps other pods off Redis"
if grep -q PONG <<<"$(k exec redis-primary-0 -- redis-cli ping 2>/dev/null || true)"; then
  fail "Redis answered unauthenticated PING (ACL not enforced)"
fi
echo "   ok: Redis rejects unauthenticated connections"
if k exec redis-primary-0 -- nc -z -w 3 1.1.1.1 853 2>/dev/null; then
  fail "Redis pod reached the internet despite Egress NetworkPolicy"
fi
echo "   ok: Egress NetworkPolicy blocks Redis internet access"

unbound_ips() { k get pods -l app.kubernetes.io/name=unbound -o jsonpath='{range .items[*]}{.status.podIP}{" "}{.spec.nodeName}{"\n"}{end}'; }
fill() { while read -r ip _; do for n in "$@"; do dig_at "$ip" "$n" || true; done; done < <(unbound_ips); sleep 2; }
fill example.com cloudflare.com github.com wikipedia.org kubernetes.io redis.io

# Reads go to the Redis pod on the resolver's node, writes to the primary.
hints=$(k get endpointslice -l kubernetes.io/service-name=redis-read \
  -o jsonpath='{range .items[*].endpoints[*]}{.nodeName}{" "}{.hints.forNodes[*].name}{"\n"}{end}')
[ "$(awk 'NF == 2 && $1 == $2' <<<"$hints" | wc -l | tr -d ' ')" = 3 ] \
  || fail "expected each redis-read endpoint hinted for its own node, got: $hints"
clients() { k exec "$1" -- env REDISCLI_AUTH="$ADMIN_PASS" redis-cli --user admin client list 2>/dev/null | tr -d '\r' | sed -n 's/.* addr=\([0-9.]*\):.*/\1/p' | sort -u; }
unbound_on() { unbound_ips | awk -v n="$1" '$2 == n { print $1 }'; }
all_unbound=$(unbound_ips | awk '{print $1}' | sort)
# One pass over the three Redis pods; prints the first problem and returns 1.
check_locality() {
  for p in redis-primary-0 redis-replicas-0 redis-replicas-1; do
    seen=$(clients "$p"); here=$(unbound_on "$(node_of "$p")")
    { [ -n "$here" ] && grep -qx "$here" <<<"$seen"; } || { echo "$p has no read connection from the Unbound pod on its node"; return 1; }
    if [ "$p" = redis-primary-0 ]; then
      missing=$(comm -23 <(echo "$all_unbound") <(echo "$seen"))
      [ -z "$missing" ] || { echo "the primary has no write connection from Unbound at: $missing"; return 1; }
    else
      from=$(comm -12 <(echo "$all_unbound") <(echo "$seen"))
      [ "$from" = "$here" ] || { echo "$p serves Unbound pods on other nodes: $(echo "$from" | tr '\n' ' ')"; return 1; }
    fi
  done
}
# A freshly started resolver may not have opened its Redis connections yet. Unbound
# connects at startup and retries after a failed connect, so give it time and send
# new names (cache misses force both a read and a write) until every connection exists.
problem=""
fresh_names="python.org rust-lang.org golang.org apache.org debian.org ubuntu.com docker.com archlinux.org gnu.org npmjs.com ietf.org w3.org"
for name in $fresh_names; do
  problem=$(check_locality) && break
  fill "$name"
  sleep 3
done
[ -z "$problem" ] || fail "$problem"
echo "   ok: redis-read hinted per node; each Redis pod reads for its own node's Unbound; the primary takes writes from all three"
before=$(dbsize redis-primary-0); [ "${before:-0}" -gt 0 ] || fail "nothing cached in Redis"

echo "2. primary pod deleted"
k delete pod redis-primary-0 >/dev/null; sleep 5; wait_ready redis-primary-0; sleep 5
grep -q "seed-primary: rebuilt" <<<"$(k logs redis-primary-0)" || fail "primary did not rebuild"
for p in redis-primary-0 redis-replicas-0 redis-replicas-1; do
  wait_keys "$p" "$before"
done
echo "   ok: primary rebuilt from a replica; all three pods hold $before keys"

echo "3. primary's node lost"
fill apple.com microsoft.com mozilla.org; before=$(dbsize redis-primary-0)
lost=$(node_of redis-primary-0)
docker stop "$lost" >/dev/null
start=$SECONDS
until [ "$(kubectl get node "$lost" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" != True ]; do
  [ $((SECONDS - start)) -lt 120 ] || fail "$lost still Ready 120s after it was stopped"
  sleep 2
done
echo "   $lost NotReady after $((SECONDS - start))s"
while read -r ip node; do
  [ "$node" = "$lost" ] && continue
  dig_at "$ip" github.com || fail "Unbound on $node stopped answering"
done < <(unbound_ips)
for p in redis-replicas-0 redis-replicas-1; do
  [ "$(node_of "$p")" = "$lost" ] && continue
  [ "$(dbsize "$p")" = "$before" ] || fail "surviving $p lost data: $(dbsize "$p") keys"
done
echo "   ok: with $lost NotReady, surviving replicas hold $before keys and Unbound answers"
# Non-graceful node shutdown: lets the StatefulSet and Deployment replace pods from the dead node.
kubectl taint nodes "$lost" node.kubernetes.io/out-of-service=nodeshutdown:NoExecute >/dev/null
for _ in $(seq 1 60); do n=$(node_of redis-primary-0); [ -n "$n" ] && [ "$n" != "$lost" ] && break; sleep 3; done
wait_ready redis-primary-0; sleep 5
new=$(node_of redis-primary-0)
replica_nodes=$(k get pods -l app.kubernetes.io/component=replica -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}')
grep -qx "$new" <<<"$replica_nodes" || fail "expected the primary to land beside a replica, but $new runs none"
grep -q "seed-primary: rebuilt" <<<"$(k logs redis-primary-0)" || fail "rescheduled primary did not rebuild"
wait_keys redis-primary-0 "$before"
echo "   ok: primary rescheduled beside a replica on $new and rebuilt $before keys"
ready_unbound() {
  k get pods -l app.kubernetes.io/name=unbound -o jsonpath='{range .items[*]}{.spec.nodeName}{" "}{.status.containerStatuses[0].ready}{"\n"}{end}' \
    | awk -v lost="$lost" '$1 != lost && $2 == "true"' | wc -l | tr -d ' '
}
for _ in $(seq 1 60); do [ "$(ready_unbound)" = 3 ] && break; sleep 3; done
[ "$(ready_unbound)" = 3 ] || fail "expected 3 Ready Unbound pods off $lost, got $(ready_unbound)"
while read -r ip node; do
  [ "$node" = "$lost" ] && continue
  dig_at "$ip" github.com || fail "Unbound on $node stopped answering"
done < <(unbound_ips)
echo "   ok: 3 Unbound pods Ready on the surviving nodes and answering"
for p in redis-replicas-0 redis-replicas-1; do
  [ "$(node_of "$p")" = "$lost" ] && continue
  wait_follows "$p"
done
echo "   ok: every surviving replica follows $PRIMARY_HOST with master_link_status:up"

echo "4. supervisor re-points a detached replica"
k exec redis-replicas-1 -- env REDISCLI_AUTH="$ADMIN_PASS" redis-cli --user admin replicaof no one >/dev/null
grep -qx 'role:master' <<<"$(replication redis-replicas-1)" || fail "redis-replicas-1 did not detach"
wait_follows redis-replicas-1
grep -q "seed-primary: redis-replicas-1.redis-headless is master" <<<"$(k logs redis-primary-0)" \
  || fail "the primary's supervisor did not log re-pointing redis-replicas-1"
[ "$(dbsize redis-replicas-1)" = "$(dbsize redis-primary-0)" ] || fail "redis-replicas-1 out of step with the primary"
echo "   ok: the supervisor pointed redis-replicas-1 back at $PRIMARY_HOST"

echo PASS
