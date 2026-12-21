# Kubernetes

Plain Kustomize manifests for three Unbound resolvers backed by a single shared Redis cache (one primary and two replicas, spread one Redis pod and one Unbound pod per node across three nodes). No Helm, Sentinel, or operators are required. For overall architecture, image provenance, and upstream options, see the [root README](../README.md).

Requires Kubernetes 1.34 or newer for `trafficDistribution: PreferSameNode` (beta in 1.34, GA in 1.35), and an IPv4 or dual-stack cluster: [`unbound.conf`](unbound.conf) binds `0.0.0.0@5353` with `do-ip6: no`, so IPv6-only clusters require switching to `::0@5353`, enabling `do-ip6: yes`, and using IPv6 addresses/CIDRs in `access-control`, `forward-addr`, and [`network-policy.yaml`](network-policy.yaml).

```sh
# 1. Generate random credentials in kubernetes/secrets/* and verify all files (including secret-seed).
scripts/init-secrets.sh kubernetes
scripts/init-secrets.sh --check kubernetes
#    If running from a git clone, mark generated files skip-worktree:
#    git update-index --skip-worktree kubernetes/secrets/users.acl kubernetes/secrets/replication.conf kubernetes/secrets/admin-password kubernetes/secrets/cachedb.conf
# 2. Configure your upstream forward-addr in kubernetes/unbound.conf (see "Configure upstream DNS" below).
# 3. Apply all manifests into the dns namespace.
kubectl apply -k kubernetes/
```

> **Memory only.** Redis has no PersistentVolumes, no AOF (`appendonly no`), and no RDB snapshots (`save ""`). All keys reside in the memory of the three Redis pods and can be refetched from upstream DNS; losing the entire Redis tier only clears the cache until clients query again.

## Manifest tour

Overview of the Kustomize base and generated resources:

- **[`kustomization.yaml`](kustomization.yaml)** targets the `dns` namespace, lists the static manifests, and defines `configMapGenerator` (`unbound`, `redis`) and `secretGenerator` (`redis-auth`, `unbound-auth`) with content-hash suffixes so editing configs or secrets automatically triggers rolling updates. Add an `images:` override here if you run a custom Unbound build.
- **[`namespace.yaml`](namespace.yaml)** creates the `dns` namespace with the `restricted` Pod Security Standard (`enforce`, `audit`, and `warn` at `latest`). Every pod runs non-root with a read-only root filesystem, all capabilities dropped, and `automountServiceAccountToken: false`.
- **[`secrets/`](secrets/)** holds placeholder credentials for two separate Secrets so Redis never mounts Unbound's `secret-seed`: `redis-auth` ([`secrets/users.acl`](secrets/users.acl), [`secrets/replication.conf`](secrets/replication.conf), [`secrets/admin-password`](secrets/admin-password)) and `unbound-auth` ([`secrets/cachedb.conf`](secrets/cachedb.conf)). Run [`scripts/init-secrets.sh`](../scripts/init-secrets.sh) `kubernetes` (or replace all `change-me-*` values manually) before applying; Redis pods refuse to start if placeholders remain.
- **[`redis.conf`](redis.conf)** and **[`seed-primary.sh`](seed-primary.sh)** (packaged into the `redis` `ConfigMap`) configure memory-only Redis (`maxmemory 64mb`, `volatile-ttl` eviction, `aclfile` + replication auth, diskless socket replication, `replica-serve-stale-data yes`) and the primary's POSIX `sh` entrypoint. Because a restarted primary boots without disk state, `seed-primary.sh` distinguishes empty replicas from unreachable ones, copies keys from a surviving replica within `SEED_TIMEOUT` (default 120s), verifies promotion to `role:master` before logging readiness, and supervises replicas every 15s (repointing drifted replicas and resetting replication links stuck down for 30s+).
- **[`redis-services.yaml`](redis-services.yaml)** defines three Services using short names resolved through each pod's DNS search path:
  - `redis-headless` gives pods stable DNS names (`redis-primary-0.redis-headless`, `redis-replica-N.redis-headless`) and sets `publishNotReadyAddresses: true` so `seed-primary.sh` can always reach replicas.
  - `redis-primary` routes Unbound writes to the primary.
  - `redis-replica` routes Unbound reads across all Redis pods (primary included) with `trafficDistribution: PreferSameNode`. It deliberately avoids `internalTrafficPolicy: Local`, which would drop reads on a node with no ready Redis pod instead of falling back.
- **[`redis-primary.yaml`](redis-primary.yaml)** runs a single-pod StatefulSet using `seed-primary.sh`, digest-pinned `redis:8.12-alpine`, `automountServiceAccountToken: false`, and memory-backed `/data` (`emptyDir.medium: Memory`, `sizeLimit: 64Mi`). Its readiness probe requires `role:master`, preventing `redis-primary` from sending writes while the pod is still syncing from a replica.
- **[`redis-replica.yaml`](redis-replica.yaml)** runs a two-pod StatefulSet with `--replicaof redis-primary-0.redis-headless 6379`, digest-pinned `redis:8.12-alpine`, `automountServiceAccountToken: false`, and memory-backed `/data`. Readiness requires an initial completed sync (`master_link_status:up` and `master_sync_in_progress:0`, recording `/data/.synced`) so an empty unsynced replica never enters `redis-replica`; once synced, the replica stays Ready and serves stale reads if the primary later goes down. Both Redis StatefulSets share preferred pod anti-affinity on `kubernetes.io/hostname` so one Redis pod lands per node during normal operation while allowing co-location after a node loss.
- **[`redis-pdb.yaml`](redis-pdb.yaml)** sets `maxUnavailable: 1` so voluntary drains take down at most one Redis pod at a time.
- **[`unbound.conf`](unbound.conf)** (packaged into the `unbound` `ConfigMap`) configures Unbound on port 5353 with `cachedb`, a small in-memory LRU (`msg-cache-size: 2m`, `rrset-cache-size: 4m`), `prefetch`, `serve-expired`, writes to `redis-primary`, reads from `redis-replica`, strict `/etc/unbound/secret/cachedb.conf` include, and DoT forwarding to your configured upstream (shipped with the Cloudflare Gateway template).
- **[`unbound-deployment.yaml`](unbound-deployment.yaml)** runs three Unbound pods using a `ScheduleAnyway` spread across `topology.kubernetes.io/zone` (so clusters without zone labels still schedule cleanly) and `DoNotSchedule` across `kubernetes.io/hostname` (`maxSkew: 1` spreads one pod per node across 3+ nodes, allowing a second pod on a surviving node after a node loss), with `matchLabelKeys: [pod-template-hash]` plus `nodeAffinityPolicy: Honor` and `nodeTaintsPolicy: Honor`. A single `projected` volume mounts `unbound.conf` and `secret/cachedb.conf` under `/etc/unbound` (no `subPath`), so `kubectl apply -k kubernetes/` rolls pods automatically whenever config or secrets change. Apply manifests only after all worker nodes are `Ready`, or restart the Deployment afterward so pods do not stack on early-ready nodes. Probes are TCP on 5353 because the image contains no shell and an upstream outage must not remove resolvers from the Service.
- **[`unbound-service.yaml`](unbound-service.yaml)** exposes port 53 targeting pod port 5353 with `trafficDistribution: PreferSameZone` (available in Kubernetes 1.34+, deprecating the `PreferClose` alias).
- **[`unbound-pdb.yaml`](unbound-pdb.yaml)** sets `minAvailable: 2` through voluntary disruptions.
- **[`network-policy.yaml`](network-policy.yaml)** enforces the Redis trust boundary (see [Trust boundary](#trust-boundary)).

## Reads and writes

Each Unbound pod writes to `redis-primary` and reads from `redis-replica`. With `trafficDistribution: PreferSameNode`, reads stay on the local node's Redis pod (primary or replica), falling back to the same zone and then any Redis pod in the cluster if the local node has no ready Redis pod. Writes always go to the primary, which replicates them asynchronously to the replicas.

Two operational caveats apply:

- **Connection pinning:** Unbound keeps persistent Redis connections, and the Service endpoint is selected once when a connection opens. An Unbound pod that connected while its local node lacked a ready Redis pod continues reading from a remote node until it reconnects. After Redis pods move (for example, after a node loss or rebuilt primary), run `kubectl -n dns rollout restart deployment/unbound` to re-pin reads locally.
- **CNI / kube-proxy support:** `trafficDistribution` is implemented by `kube-proxy`. Replacements that ignore `trafficDistribution` distribute reads across all Redis pods; caching still works, though reads may cross nodes.

## Sizing

Each Redis pod configures `maxmemory 64mb` (~80k–120k cached DNS records) plus a `64Mi` memory-backed `/data` `emptyDir` (`medium: Memory`) inside a `128Mi` memory request and `256Mi` limit (`redis-primary.yaml` and `redis-replica.yaml`), leaving headroom for Redis overhead, tmpfs sync staging, and copy-on-write forks. Each Unbound pod requests `64Mi` and limits memory to `192Mi` (`unbound-deployment.yaml`).

Because a node failure can place two Redis pods and two Unbound pods on a surviving node, size each node for that worst case:

| Per node, worst case | Requests | Limits |
|---|---|---|
| 2 Redis pods | 256Mi | 512Mi |
| 2 Unbound pods | 128Mi | 384Mi |
| Total | 384Mi | 896Mi |

If you raise Redis `maxmemory`, scale the Redis memory request, limit, and `/data` `sizeLimit` proportionally.

## Trust boundary

Unbound trusts whatever records it reads from Redis. [`secrets/`](secrets/) enforces Redis ACL authentication (`default` restricted to cache commands, `repl` restricted to `+psync +replconf +ping` for replication in `replication.conf`, and `admin` for probes and `seed-primary.sh`) in `redis-auth` and a private `secret-seed` in `unbound-auth` (so Redis never mounts Unbound's `secret-seed`). Run `scripts/init-secrets.sh kubernetes` and `scripts/init-secrets.sh --check kubernetes` before deploying—Redis refuses to start if `change-me-*` placeholders remain in `redis-auth`, and `--check` also verifies `secret-seed` in `cachedb.conf` and cross-file password alignment. If working inside a git clone, mark generated files with `git update-index --skip-worktree` (revert with `--no-skip-worktree`). Note that rotating credentials with `--force` orphans existing cached keys (due to the new `secret-seed`) and updates the Kustomize secret hashes, rolling Redis and Unbound pods with brief auth/replication errors while old and new passwords coexist.

> **Redis failure mode & observability:** Unbound fails closed at startup if `/etc/unbound/secret/cachedb.conf` is missing, but fails open at runtime if Redis becomes unreachable (answering hot names from memory and resolving misses upstream so DNS stays up). Monitor `redis-primary` / `redis-replica` readiness, `seed-primary:` logs, and Unbound `cachedb` connection errors or stagnant `num.query.cachedb` counters so a dead Redis tier is never silent.

[`network-policy.yaml`](network-policy.yaml) enforces both ingress and egress restrictions:

- **`redis` policy:** Allows ingress on TCP `6379` only from pods in `dns` carrying `app.kubernetes.io/name` in `[unbound, redis]`, and restricts egress strictly to `redis` peers on TCP `6379`, `kube-dns`, and NodeLocal DNSCache (`169.254.20.10/32`)—zero internet access. Keep those labels off any other workload in `dns`.
- **`unbound` policy:** Allows ingress on TCP/UDP `5353` from any source so pods in all namespaces and host-network node-local caches can query Unbound (Unbound's own `access-control` rules restrict clients to private ranges—if you front the Service with a `LoadBalancer` or `NodePort` using `externalTrafficPolicy: Cluster`, traffic SNATs to node IPs, which private `access-control` allows, so guard external exposure via `loadBalancerSourceRanges` or `NetworkPolicy`). Egress is restricted strictly to `redis` on TCP `6379`, `kube-dns`, NodeLocal DNSCache (`169.254.20.10/32`), and Cloudflare Gateway's DoT endpoints (`162.159.36.5/32`, `162.159.46.5/32` on TCP `853`). If you change `forward-addr`, update the `ipBlock` CIDRs/ports in [`network-policy.yaml`](network-policy.yaml) to match.

NetworkPolicies require an enforcing CNI (such as Calico, Cilium, or kindnet in current `kind` releases). [`tests/k8s-test.sh`](../tests/k8s-test.sh) verifies that unauthorized pods cannot reach Redis, unauthenticated Redis connections fail, and Redis cannot reach the internet.

## Configure upstream DNS

In [`unbound.conf`](unbound.conf), replace `your-location-id` on both `forward-addr` lines with your Cloudflare Zero Trust Gateway DNS location's DoT subdomain (Zero Trust dashboard > DNS locations > your location > DoT hostname), or switch both lines to another upstream from the [root README](../README.md#configuration):

```text
forward-addr: 162.159.36.5@853#your-location-id.cloudflare-gateway.com
forward-addr: 162.159.46.5@853#your-location-id.cloudflare-gateway.com
```

`forward-addr` specifies the upstream resolver's address, port `853`, and after `#` the name its TLS certificate must match. If you use a non-Gateway upstream, also update the `ipBlock` CIDRs and ports under `unbound` egress in [`network-policy.yaml`](network-policy.yaml).

Re-apply the manifests (`configMapGenerator` updates the ConfigMap hash and rolls Unbound automatically):

```sh
kubectl apply -k kubernetes/
```

## Point CoreDNS at Unbound

Keep CoreDNS handling cluster-local zones and forward external queries to the `unbound` Service ClusterIP:

```sh
kubectl -n dns get service unbound -o jsonpath='{.spec.clusterIP}'
kubectl -n kube-system edit configmap coredns
```

In the Corefile, replace `forward . /etc/resolv.conf` with `forward . <ClusterIP>`. CoreDNS reloads the Corefile automatically within a couple of minutes. If your pod CIDR falls outside the private ranges listed in [`unbound.conf`](unbound.conf), add it there first or Unbound will refuse queries from CoreDNS.

## Keeping mission-critical names warm

Because `serve-expired` only protects records already cached before an upstream outage, application teams should keep their critical dependency FQDNs warm in Redis. Maintain a per-team FQDN list in a `ConfigMap` and run the [`examples/cache-warmer.yaml`](examples/cache-warmer.yaml) `CronJob` inside **your own application namespace** (never inside `dns`):

```sh
kubectl -n <app-namespace> apply -f kubernetes/examples/cache-warmer.yaml
```

See [Why & Architecture](../ARCHITECTURE.md) for how this prevents retry cascades and cold-cache misses during upstream DNS outages.

## Verifying CoreDNS -> Unbound resolution

[`examples/dns-canary.yaml`](examples/dns-canary.yaml) runs a `CronJob` in an application or ops namespace (never inside `dns`) that resolves `health.unbound.local.` through the pod's normal CoreDNS -> Unbound path and fails if Unbound does not return `192.0.2.97`:

```sh
kubectl -n <app-namespace> apply -f kubernetes/examples/dns-canary.yaml
```

Because Unbound answers `local-data` directly without querying Redis or upstream DNS, this canary proves the Pod -> CoreDNS -> Unbound path is working without firing false alerts during an upstream outage. To customize the name or expected IP, update `local-zone` / `local-data` in [`unbound.conf`](unbound.conf) (using a non-routable RFC 5737 TEST-NET IP) and match `CANARY_NAME` / `CANARY_EXPECTED`.

## Runbook: a node is lost

What recovers automatically:

- The two surviving Unbound pods continue answering; the lost node's pod drops from the `unbound` Service once the node goes `NotReady`, and Kubernetes evicts and reschedules the Deployment pod after the default 300-second `NoExecute` toleration expires.
- Surviving Redis replicas keep their cached keys and continue serving reads.
- If the lost node hosted `redis-primary-0`, Unbound cannot write new entries until the primary returns, but continues answering from `redis-replica` and its small local memory cache.

What requires manual confirmation: Kubernetes does not delete StatefulSet pods on an unreachable node because it cannot distinguish a powered-off node from a network partition, and starting a second `redis-primary-0` while the first might still run would split the cache.

1. **Confirm the node is powered off** via your hypervisor, cloud console, or BMC. Do not proceed if the node is merely unreachable.
2. Mark the node out of service so Kubernetes deletes its pods:

   ```sh
   kubectl taint nodes <node> node.kubernetes.io/out-of-service=nodeshutdown:NoExecute
   ```

   The primary reschedules (usually alongside a replica), copies the cache from a replica within 120 seconds, and its supervisor repoints all replicas to it.
3. Verify pod placement and primary rebuild logs:

   ```sh
   kubectl -n dns get pods -o wide
   kubectl -n dns logs redis-primary-0 | grep seed-primary
   ```

4. When the node returns `Ready`, remove the taint:

   ```sh
   kubectl taint nodes <node> node.kubernetes.io/out-of-service=nodeshutdown:NoExecute-
   ```

5. Existing pods do not rebalance automatically. To restore one Redis and one Unbound pod per node and re-pin Unbound reads locally, delete one of the co-located Redis pods (below shows `redis-primary-0`, which is safe because it rebuilds from a replica; if the lost node hosted a replica and both replicas are co-located, delete one of those `redis-replica-N` pods instead so it resyncs from the primary), wait for it to become `Ready`, and restart Unbound (which both rebalances Unbound across nodes and re-pins its persistent Redis read connections):

   ```sh
   kubectl -n dns delete pod redis-primary-0
   kubectl -n dns wait --for=condition=Ready pod/redis-primary-0 --timeout=180s
   kubectl -n dns rollout restart deployment/unbound
   ```

## Tests

[`tests/k8s-test.sh`](../tests/k8s-test.sh) provisions a four-node `kind` cluster (control plane + three zoned workers via [`tests/kind.yaml`](../tests/kind.yaml)) and verifies pod placement, zero PVCs, `NetworkPolicy` and Redis ACL enforcement, `unbound` Service UDP/TCP/local resolution, `PreferSameNode` read locality, a restarted Unbound pod serving cached reads from Redis and promoting repeat hits to memory, primary rebuild after pod deletion and node loss, post-failover writes and replication, and supervisor recovery of a detached replica:

```sh
IMAGE=unbound-redis:dev tests/k8s-test.sh
```

The test forwards to `1.1.1.1` and `1.0.0.1` over DNS-over-TLS. Set `KEEP_CLUSTER=1` to leave the `kind` cluster running afterward.
