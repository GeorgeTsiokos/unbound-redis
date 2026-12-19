#!/usr/bin/env bash
# Kubernetes test for kubernetes/ on a kind cluster with three worker nodes, one per zone.
# Proves:
#   1. placement: one Redis pod and one Unbound pod per node, and no PersistentVolumeClaims;
#      each Unbound pod reads from the Redis pod on its own node and writes to the primary;
#      NetworkPolicy ingress/egress and Redis ACL enforcement (with positive controls);
#      the unbound Service routes UDP 53, TCP 53, and local health.unbound.local. queries;
#      a restarted Unbound pod reads cached records from Redis
#   2. the primary pod is deleted: it rebuilds from a replica and no key is lost
#   3. the primary's node is lost: replicas keep their data and Unbound + Service keep answering;
#      after the node is declared out of service, the primary reschedules onto a node that
#      already runs a replica and rebuilds every key from it, three resolvers are Ready
#      again, every replica follows the new primary, and new writes succeed and replicate
#   4. the primary's supervisor: a replica detached by hand is pointed back at the primary
#
# Usage: IMAGE=unbound-redis:dev tests/k8s-test.sh
# Forwards upstream misses to 1.1.1.1 / 1.0.0.1 over DNS-over-TLS.
# Needs: docker, kind, kubectl. Set KEEP_CLUSTER=1 to leave the cluster running.
set -euo pipefail
export MSYS_NO_PATHCONV=1

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="${IMAGE:-unbound-redis:dev}"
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
unbound_stat() {
  k exec "$1" -- /usr/sbin/unbound-control -c /etc/unbound/unbound.conf stats_noreset 2>/dev/null \
    | tr -d '\r' | awk -F= -v key="$2" '$1 == key { print $2 }'
}
node_of() { k get pod "$1" -o jsonpath='{.spec.nodeName}' 2>/dev/null || true; }
ready() { [ "$(k get pod "$1" -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null)" = true ]; }
wait_ready() { for _ in $(seq 1 100); do ready "$1" && return 0; sleep 3; done; fail "$1 never became ready"; }
dig_query() {
  local server="$1" port="$2" name="$3"
  shift 3
  local out
  out="$(kubectl exec client -- dig @"$server" -p "$port" "$name" A +tries=1 +time=3 +noall +comments +answer "$@" 2>/dev/null)" || return 1
  grep -q 'status: NOERROR' <<<"$out" \
    && awk '$4 == "A" && $5 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ { found=1 } END { exit !found }' <<<"$out"
}
dig_at() { dig_query "$1" 5353 "$2"; }
dig_svc() { dig_query "$1" 53 "$2"; }
dig_svc_tcp() { dig_query "$1" 53 "$2" +tcp; }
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
rand_hex() {
  local val=""
  if command -v openssl >/dev/null 2>&1; then
    val="$(openssl rand -hex 16)"
  else
    # Ignore SIGPIPE (141) from tr when head closes the pipe after 32 bytes.
    val="$(LC_ALL=C tr -dc 'a-f0-9' </dev/urandom | head -c 32 || true)"
  fi
  [[ "$val" =~ ^[0-9a-f]{32}$ ]] || fail "failed to generate 32-char hex secret"
  printf '%s' "$val"
}
UNBOUND_PASS="$(rand_hex)"
REPL_PASS="$(rand_hex)"
ADMIN_PASS="$(rand_hex)"
SECRET_SEED="$(rand_hex)"
for sf in "$WORK/k/secrets/users.acl" "$WORK/k/secrets/replication.conf" "$WORK/k/secrets/admin-password" "$WORK/k/secrets/cachedb.conf"; do
  UP="$UNBOUND_PASS" RP="$REPL_PASS" AP="$ADMIN_PASS" SS="$SECRET_SEED" awk '
    {
      gsub(/change-me-unbound-password/, ENVIRON["UP"])
      gsub(/change-me-repl-password/, ENVIRON["RP"])
      gsub(/change-me-admin-password/, ENVIRON["AP"])
      gsub(/change-me-secret-seed/, ENVIRON["SS"])
      print
    }' "$sf" > "$sf.tmp" && mv "$sf.tmp" "$sf"
done
awk '
  /^    forward-addr:/ {
    if (!seen) {
      print "    forward-addr: 1.1.1.1@853#cloudflare-dns.com"
      print "    forward-addr: 1.0.0.1@853#cloudflare-dns.com"
      seen = 1
    }
    next
  }
  { print }' "$WORK/k/unbound.conf" > "$WORK/k/unbound.conf.tmp" \
  && mv "$WORK/k/unbound.conf.tmp" "$WORK/k/unbound.conf"
edit "$WORK/k/network-policy.yaml" -e 's|162\.159\.36\.5/32|1.1.1.1/32|' -e 's|162\.159\.46\.5/32|1.0.0.1/32|'
echo "   upstream: 1.1.1.1 / 1.0.0.1 over DoT"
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
kubectl run client --image=alpine:3.25@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc --restart=Never \
  --overrides='{"spec":{"nodeSelector":{"node-role.kubernetes.io/control-plane":""},"tolerations":[{"key":"node-role.kubernetes.io/control-plane","operator":"Exists","effect":"NoSchedule"}]}}' \
  -- sh -c 'apk add -q bind-tools redis && touch /tmp/ready && sleep infinity' >/dev/null
for p in redis-primary-0 redis-replica-0 redis-replica-1; do wait_ready "$p"; done
k rollout status deploy/unbound --timeout=300s >/dev/null
# Wait for PreferSameNode EndpointSlice hints and kube-proxy sync before restarting Unbound,
# so each resolver opens its persistent read connection against its local node's Redis pod.
hints_ready=0
for _ in $(seq 1 30); do
  hints="$(k get endpointslice -l kubernetes.io/service-name=redis-replica \
    -o jsonpath='{range .items[*].endpoints[*]}{.nodeName}{" "}{.hints.forNodes[*].name}{"\n"}{end}' 2>/dev/null || true)"
  if [ "$(awk 'NF == 2 && $1 == $2' <<<"$hints" | wc -l | tr -d ' ')" = 3 ]; then
    hints_ready=1
    break
  fi
  sleep 2
done
[ "$hints_ready" = 1 ] || fail "redis-replica EndpointSlice hints not ready before rollout restart: $hints"
sleep 3
# Unbound keeps its Redis connections, and each one's endpoint is fixed when it connects.
# Restart the resolvers now that every Redis pod is ready, so each read connection is
# placed with all three Redis pods to choose from (see kubernetes/README.md).
k rollout restart deploy/unbound >/dev/null
k rollout status deploy/unbound --timeout=300s >/dev/null
for _ in $(seq 1 60); do [ "$(k get pods -l app.kubernetes.io/name=unbound --no-headers | wc -l | tr -d " ")" = 3 ] && break; sleep 2; done
for _ in $(seq 1 60); do kubectl exec client -- test -f /tmp/ready 2>/dev/null && break; sleep 2; done
kubectl exec client -- redis-cli -v >/dev/null 2>&1 || fail "the client pod has no redis-cli"

echo "1. placement, security controls, and Service"
per_node() { k get pods -l "app.kubernetes.io/name=$1" -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort | uniq -c | awk '{print $1}' | sort | tr '\n' ' '; }
[ "$(per_node redis)" = "1 1 1 " ] || fail "expected one Redis pod per node, got: $(per_node redis)"
[ "$(per_node unbound)" = "1 1 1 " ] || fail "expected one Unbound pod per node, got: $(per_node unbound)"
pvcs=$(k get pvc --no-headers 2>/dev/null | wc -l | tr -d ' ')
[ "$pvcs" = 0 ] || fail "expected a memory-only cache, found $pvcs PersistentVolumeClaims"
echo "   ok: one Redis and one Unbound pod per node; 0 PersistentVolumeClaims"

# Security check 1 (with positive control): allowed Redis peer reaches primary, external client is blocked.
primary_ip=$(k get pod redis-primary-0 -o jsonpath='{.status.podIP}')
peer_ping="$(k exec redis-replica-0 -- env REDISCLI_AUTH="$ADMIN_PASS" timeout 5 redis-cli --user admin -h "$primary_ip" ping 2>/dev/null | tr -d '\r' || true)"
[ "$peer_ping" = PONG ] || fail "positive control failed: redis-replica-0 could not PING primary at $primary_ip (got: $peer_ping)"
np_rc=0
np_out="$(kubectl exec client -- env REDISCLI_AUTH="$ADMIN_PASS" timeout 3 redis-cli --user admin -h "$primary_ip" ping 2>&1)" || np_rc=$?
if [ "$np_rc" -eq 0 ] || grep -q PONG <<<"$np_out"; then
  fail "a pod outside the NetworkPolicy reached Redis (rc=$np_rc, out=$np_out)"
fi
echo "   ok: NetworkPolicy allows Redis peers and blocks external pods (rc=$np_rc)"

# Security check 2 (with positive control): authenticated PING returns PONG; unauthenticated returns NOAUTH.
auth_ping="$(k exec redis-primary-0 -- env REDISCLI_AUTH="$ADMIN_PASS" redis-cli --user admin ping 2>/dev/null | tr -d '\r' || true)"
[ "$auth_ping" = PONG ] || fail "positive control failed: authenticated Redis PING failed (got: $auth_ping)"
unauth_ping="$(k exec redis-primary-0 -- redis-cli ping 2>&1 || true)"
grep -qi 'NOAUTH' <<<"$unauth_ping" || fail "Redis did not reject unauthenticated PING with NOAUTH (got: $unauth_ping)"
echo "   ok: Redis rejects unauthenticated connections with NOAUTH"
repl_ping="$(k exec redis-primary-0 -- env REDISCLI_AUTH="$REPL_PASS" redis-cli --user repl ping 2>/dev/null | tr -d '\r' || true)"
[ "$repl_ping" = PONG ] || fail "replication user PING failed (got: $repl_ping)"
repl_set="$(k exec redis-primary-0 -- env REDISCLI_AUTH="$REPL_PASS" redis-cli --user repl set acl-probe 1 2>&1 || true)"
grep -qi 'NOPERM' <<<"$repl_set" || fail "replication user was not denied SET with NOPERM (got: $repl_set)"
echo "   ok: repl ACL user authenticates PING and is denied non-replication commands (NOPERM)"

# Security check 3 (with positive controls): Redis reaches Redis peer on 6379 and client reaches 1.1.1.1:853,
# while Redis egress to 1.1.1.1:853 is blocked.
k exec redis-primary-0 -- nc -z -w 3 redis-replica-0.redis-headless 6379 >/dev/null 2>&1 \
  || fail "positive control failed: redis-primary-0 could not reach redis-replica-0:6379"
kubectl exec client -- nc -z -w 5 1.1.1.1 853 >/dev/null 2>&1 \
  || fail "positive control failed: client could not reach 1.1.1.1:853"
if k exec redis-primary-0 -- nc -z -w 3 1.1.1.1 853 >/dev/null 2>&1; then
  fail "Redis pod reached the internet despite Egress NetworkPolicy"
fi
echo "   ok: Egress NetworkPolicy blocks Redis internet access (with peer & client positive controls)"

unbound_ips() { k get pods -l app.kubernetes.io/name=unbound -o jsonpath='{range .items[*]}{.status.podIP}{" "}{.spec.nodeName}{"\n"}{end}'; }
fill() { while read -r ip _; do for n in "$@"; do dig_at "$ip" "$n" || true; done; done < <(unbound_ips); sleep 2; }
fill example.com cloudflare.com github.com wikipedia.org kubernetes.io redis.io

# Verify the unbound Service itself over UDP 53, TCP 53, and DNS name.
unbound_svc_ip="$(k get svc unbound -o jsonpath='{.spec.clusterIP}')"
svc_ok=0
for _ in 1 2 3 4 5; do
  if dig_svc "$unbound_svc_ip" example.com && dig_svc_tcp "$unbound_svc_ip" example.com; then
    svc_ok=1
    break
  fi
  sleep 2
done
[ "$svc_ok" = 1 ] || fail "unbound Service ($unbound_svc_ip) failed UDP or TCP query for example.com"
svc_hc="$(kubectl exec client -- dig @unbound.dns.svc.cluster.local -p 53 health.unbound.local. A +short +tries=1 +time=3 2>/dev/null || true)"
grep -qx '192\.0\.2\.97' <<<"$svc_hc" || fail "unbound.dns.svc.cluster.local health.unbound.local. returned '$svc_hc'"
echo "   ok: unbound Service answers UDP 53, TCP 53, and health.unbound.local."

# Reads go to the Redis pod on the resolver's node, writes to the primary.
hints=$(k get endpointslice -l kubernetes.io/service-name=redis-replica \
  -o jsonpath='{range .items[*].endpoints[*]}{.nodeName}{" "}{.hints.forNodes[*].name}{"\n"}{end}')
[ "$(awk 'NF == 2 && $1 == $2' <<<"$hints" | wc -l | tr -d ' ')" = 3 ] \
  || fail "expected each redis-replica endpoint hinted for its own node, got: $hints"
clients() { k exec "$1" -- env REDISCLI_AUTH="$ADMIN_PASS" redis-cli --user admin client list 2>/dev/null | tr -d '\r' | sed -n 's/.* addr=\([0-9.]*\):.*/\1/p' | sort -u; }
unbound_on() { unbound_ips | awk -v n="$1" '$2 == n { print $1 }'; }
all_unbound=$(unbound_ips | awk '{print $1}' | sort)
# One pass over the three Redis pods; prints the first problem and returns 1.
check_locality() {
  for p in redis-primary-0 redis-replica-0 redis-replica-1; do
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
# a distinct uncached name to each resolver (sharing one name across all three pods
# lets later pods hit the replicated cache and skip writing to the primary).
problem=""
fresh_names=(
  python.org rust-lang.org golang.org
  apache.org debian.org ubuntu.com
  docker.com archlinux.org gnu.org
  npmjs.com ietf.org w3.org
  freebsd.org openbsd.org netbsd.org
  nginx.org haproxy.org envoyproxy.io
)
idx=0
while [ "$idx" -lt "${#fresh_names[@]}" ]; do
  problem=$(check_locality) && break
  while read -r ip _; do
    [ "$idx" -lt "${#fresh_names[@]}" ] || break
    dig_at "$ip" "${fresh_names[$idx]}" || true
    idx=$((idx + 1))
  done < <(unbound_ips)
  sleep 3
done
if [ -n "$problem" ]; then
  problem=$(check_locality) || true
fi
[ -z "$problem" ] || fail "$problem"
echo "   ok: redis-replica hinted per node; each Redis pod reads for its own node's Unbound; the primary takes writes from all three"
before=$(dbsize redis-primary-0); [ "${before:-0}" -gt 0 ] || fail "nothing cached in Redis"

# Verify a restarted Unbound pod in Kubernetes actually serves cached reads from Redis
# and promotes the hit to local memory on repeat query.
old_unbound_pod="$(k get pods -l app.kubernetes.io/name=unbound -o jsonpath='{.items[0].metadata.name}')"
existing_unbound_pods="$(k get pods -l app.kubernetes.io/name=unbound -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')"
k delete pod "$old_unbound_pod" >/dev/null
new_unbound_pod=""
for _ in $(seq 1 60); do
  current_pods="$(k get pods -l app.kubernetes.io/name=unbound -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')"
  while IFS= read -r cand; do
    [ -z "$cand" ] && continue
    if ! grep -qx "$cand" <<<"$existing_unbound_pods" && ready "$cand"; then
      new_unbound_pod="$cand"
      break 2
    fi
  done <<<"$current_pods"
  sleep 2
done
[ -n "$new_unbound_pod" ] || fail "replacement Unbound pod never became ready"
new_unbound_ip="$(k get pod "$new_unbound_pod" -o jsonpath='{.status.podIP}')"
hit_name=""
k8s_hits1=0
for cand_name in example.com cloudflare.com github.com wikipedia.org kubernetes.io redis.io; do
  dig_at "$new_unbound_ip" "$cand_name" || fail "replacement Unbound pod $new_unbound_pod failed to answer $cand_name"
  k8s_hits1="$(unbound_stat "$new_unbound_pod" num.query.cachedb)"
  if [ "${k8s_hits1:-0}" -gt 0 ]; then
    hit_name="$cand_name"
    break
  fi
  sleep 1
done
[ -n "$hit_name" ] || fail "replacement Unbound pod $new_unbound_pod did not serve any cached name from Redis (num.query.cachedb=${k8s_hits1:-0})"
dig_at "$new_unbound_ip" "$hit_name" || fail "replacement Unbound pod $new_unbound_pod failed repeat query for $hit_name"
k8s_hits2="$(unbound_stat "$new_unbound_pod" num.query.cachedb)"
[ "${k8s_hits2:-0}" -eq "$k8s_hits1" ] || fail "repeat query on $new_unbound_pod went to Redis again ($k8s_hits1 -> ${k8s_hits2:-0})"
echo "   ok: restarted Unbound pod $new_unbound_pod served $hit_name from Redis (num.query.cachedb=$k8s_hits1) then memory"

echo "2. primary pod deleted"
k delete pod redis-primary-0 >/dev/null; sleep 5; wait_ready redis-primary-0; sleep 5
grep -q "seed-primary: rebuilt" <<<"$(k logs redis-primary-0)" || fail "primary did not rebuild"
for p in redis-primary-0 redis-replica-0 redis-replica-1; do
  wait_keys "$p" "$before"
done
echo "   ok: primary rebuilt from a replica; all three pods hold $before keys"

echo "3. primary's node lost"
fill apple.com microsoft.com mozilla.org; before=$(dbsize redis-primary-0)
# Replication is asynchronous: wait until every replica follows the primary and holds the
# new keys before stopping the node, so the surviving-replica check below does not race it.
for p in redis-replica-0 redis-replica-1; do
  wait_follows "$p"
  wait_keys "$p" "$before"
done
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
# node-lifecycle-controller marks pods NotReady asynchronously after the node condition flips;
# wait for the unbound EndpointSlice to drop the lost node and for kube-proxy to sync.
unbound_ep_drained() {
  k get endpointslice -l kubernetes.io/service-name=unbound \
    -o jsonpath='{range .items[*].endpoints[*]}{.nodeName}{" "}{.conditions.ready}{"\n"}{end}' \
    | awk -v lost="$lost" '
        $1 == lost && $2 == "true" { bad = 1 }
        $1 != lost && $2 == "true" { good++ }
        END { exit !(good == 2 && !bad) }'
}
ep_drained=0
for _ in $(seq 1 30); do
  if unbound_ep_drained; then ep_drained=1; break; fi
  sleep 1
done
[ "$ep_drained" = 1 ] || fail "unbound EndpointSlice did not drop $lost after it became NotReady"
svc_notready_ok=0
for _ in 1 2 3 4 5; do
  if dig_svc "$unbound_svc_ip" github.com; then svc_notready_ok=1; break; fi
  sleep 2
done
[ "$svc_notready_ok" = 1 ] || fail "unbound Service stopped answering while $lost was NotReady"
for p in redis-replica-0 redis-replica-1; do
  [ "$(node_of "$p")" = "$lost" ] && continue
  [ "$(dbsize "$p")" = "$before" ] || fail "surviving $p lost data: $(dbsize "$p") keys"
done
echo "   ok: with $lost NotReady, surviving replicas hold $before keys and Unbound + Service answer"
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
for p in redis-replica-0 redis-replica-1; do
  [ "$(node_of "$p")" = "$lost" ] && continue
  wait_follows "$p"
done
echo "   ok: every surviving replica follows $PRIMARY_HOST with master_link_status:up"

# Verify new writes succeed after primary failover and replicate to surviving replicas.
before_write=$(dbsize redis-primary-0)
surviving_ip="$(unbound_ips | awk -v lost="$lost" '!found && $2 != lost { print $1; found = 1 }')"
[ -n "$surviving_ip" ] || fail "no surviving Unbound pod found off $lost"
# With num-threads: 2, each thread's first write closes its stale TCP connection to the old
# primary without retrying; >=3 uncached queries ensure at least one reconnects and writes.
for wname in iana.org kernel.org eff.org fsf.org; do
  w_ok=0
  for _ in 1 2 3 4 5; do
    if dig_at "$surviving_ip" "$wname"; then w_ok=1; break; fi
    sleep 2
  done
  [ "$w_ok" = 1 ] || fail "post-failover query for $wname failed"
done
after_write="$before_write"
for _ in $(seq 1 15); do
  after_write=$(dbsize redis-primary-0)
  [ "${after_write:-0}" -gt "$before_write" ] && break
  sleep 1
done
[ "${after_write:-0}" -gt "$before_write" ] || fail "writes did not reach rescheduled primary ($before_write -> ${after_write:-0})"
for p in redis-replica-0 redis-replica-1; do
  [ "$(node_of "$p")" = "$lost" ] && continue
  wait_keys "$p" "$after_write"
done
echo "   ok: post-failover writes succeeded ($before_write -> $after_write keys) and replicated"

echo "4. supervisor re-points a detached replica"
k exec redis-replica-1 -- env REDISCLI_AUTH="$ADMIN_PASS" redis-cli --user admin replicaof no one >/dev/null
grep -qx 'role:master' <<<"$(replication redis-replica-1)" || fail "redis-replica-1 did not detach"
wait_follows redis-replica-1
grep -q "seed-primary: redis-replica-1.redis-headless is master" <<<"$(k logs redis-primary-0)" \
  || fail "the primary's supervisor did not log re-pointing redis-replica-1"
[ "$(dbsize redis-replica-1)" = "$(dbsize redis-primary-0)" ] || fail "redis-replica-1 out of step with the primary"
echo "   ok: the supervisor pointed redis-replica-1 back at $PRIMARY_HOST"

echo PASS
