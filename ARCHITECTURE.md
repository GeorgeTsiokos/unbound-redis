# Why & Architecture

You cannot fix poorly written vendor software, and you cannot eliminate an organization's upstream DNS single point of failure (SPOF)—but you **can** make DNS reliable for mission-critical names at the resolver layer you control.

This document explains why `unbound-redis` exists, how it prevents two real-world DNS outage patterns, and how application teams can keep critical dependency names warm without coupling themselves to platform-level DNS infrastructure.

---

## Two Failure Modes Outside Your Control

### 1. Misconfigured Load Balancer → P1 Vendor Trading & Position Blotters

Poorly implemented Windows trading software assumed DNS never fails. Opening a real-time trade or currency position blotter triggered a DNS lookup; when a misconfigured F5 stopped answering queries, the blotter silently hung on a blank screen and never recovered—even after DNS came back.

What turned this into a P1 incident was how indistinguishable the failure looked to users: opening a blotter *normally* showed a blank screen for several minutes while the initial snapshot streamed in before rendering. Traders waited thinking the blotter was loading, no actionable error surfaced, and by the time the issue was escalated, desks were blind to live positions.

### 2. Upstream DNS SPOF → AKS Private Endpoint API SLA Violations

APIs running in AKS clusters resolved non-public data services over Azure Private Endpoints (`*.privatelink.*`). The cluster's upstream resolver was the company's centrally managed DNS server, which was subject to outages; when it stopped answering, those lookups failed as soon as CoreDNS's short cache entries expired.

Even though the underlying data service remained completely healthy, each API's resiliency policy kicked in: request handlers waited on DNS timeouts, applied exponential backoff, retried, failed again, and repeated until upstream DNS returned. That retry cascade pushed response latencies past SLA thresholds across every dependent service.

---

## How `unbound-redis` Solves Both Problems

Both incidents share the same vulnerability: standard caching resolvers on the market do not help. They cache records while TTLs are valid, but once a TTL expires (or the resolver restarts with an empty memory cache) they cannot answer during an upstream outage—the client blocks briefly waiting on the lookup, times out, and receives an error when a known-good answer was already available. `unbound-redis` eliminates that blast radius with four mechanisms working together:

```text
  client / pod query
          |
          v
  +-----------------+  fresh hit    +---------------------------------+
  | Unbound memory  |-------------->| immediate reply (remaining TTL) |
  +-----------------+               +---------------------------------+
     |          |
     | miss     | expired (serve-expired, client-timeout 1800)
     |          +------------------>+---------------------------------+
     v                              | try upstream (<= 1.8 s); else   |
  +-----------------+  expired hit  | stale (TTL 30s) + async refresh |
  | Redis (cachedb) |-------------->+---------------------------------+
  +-----------------+
     |          |
     |          | fresh hit         +---------------------------------+
     |          +------------------>| reply (remaining TTL) +         |
     |                              | refill Unbound memory           |
     |                              +---------------------------------+
     | cold miss (cached nowhere)
     v
  +-----------------+
  |  Upstream DNS   |  (DoT :853 or trusted internal DNS)
  +-----------------+
```

1. **Shared in-memory cache (`cachedb` + Redis):**
   Cached records live in Redis across all Unbound resolvers (with `PreferSameNode` local reads and a primary/replica topology on Kubernetes). A resolver restart, rollout, or pod reschedule no longer wipes the cache.
2. **Proactive background refresh (`prefetch: yes`):**
   Any query arriving in the last 10% of a record's TTL triggers an asynchronous upstream refresh in the background while returning the valid cached record immediately. Active names stay fresh without exposing callers to upstream latency.
3. **Stale responses (`serve-expired`, RFC 8767 defaults):**
   The shipped values are the RFC 8767 defaults, with the longest recommended cache times: `serve-expired: yes`, `serve-expired-client-timeout: 1800` (the RFC's 1.8 s client response timer), `serve-expired-reply-ttl: 30` (the RFC's 30 s stale TTL), `serve-expired-ttl: 259200` (the RFC's maximum stale timer, 3 days), `cache-max-ttl: 604800` (the RFC's 7-day TTL cap), and `cachedb-check-when-serve-expired: yes`. When a cached record has expired, Unbound asks the upstream and waits up to 1.8 s. If the upstream answers, the client gets a fresh record. If it doesn't, Unbound answers from memory or Redis with the stale record (TTL 30) and finishes the refresh in the background. When upstream DNS is unreachable, clients receive a valid IP after at most 1.8 s instead of waiting on timeouts. For zero added latency, set `serve-expired-client-timeout: 0` (see [Known Boundaries](#known-boundaries)):
   - **Windows trading blotter:** Receives a valid IP on the first lookup instead of hitting a DNS timeout error that leaves the blotter stuck on a blank screen.
   - **AKS APIs:** Connect to healthy Private Endpoints on the first attempt instead of triggering retry/backoff cascades and breaching SLAs.
4. **App-team dependency warming (`CronJob` in the app's own namespace):**
   `serve-expired` has one prerequisite: a record must already be in the cache before upstream breaks. A blotter opened for the first time that morning, or an infrequent Private Endpoint lookup whose TTL already lapsed, will still miss if nobody queried it recently.

---

## Keeping Mission-Critical Names Warm (Kubernetes `CronJob`)

Rather than centralizing every team's dependencies inside the shared `dns` namespace, each development team maintains its own short list of critical dependency FQDNs in a `ConfigMap` and runs a lightweight `CronJob` inside **its own application namespace**.

See [`kubernetes/examples/cache-warmer.yaml`](kubernetes/examples/cache-warmer.yaml) for a ready-to-use `restricted`-PSS-compliant example.

### Why a `CronJob` beats static overrides (`/etc/hosts` or `local-data`)

- **Follows real DNS changes automatically:** When upstream DNS is healthy, normal TTLs and `prefetch` keep records current if an endpoint IP or Private Endpoint target changes.
- **Survives upstream outages cleanly:** Because the `CronJob` resolves critical names on a short schedule (for example, every 5 minutes), every listed dependency stays populated in Redis and covered by `serve-expired` for up to 3 days (`serve-expired-ttl: 259200`) if upstream DNS goes down.
- **Clear ownership boundary:** Application teams own their dependency list and schedule in their own namespace, without needing permissions or changes in `dns`.

---

## Corporate & Internal Upstream DNS

This repository ships with a Cloudflare Zero Trust Gateway DNS-over-TLS template (`forward-zone: "."`), where Unbound disables local DNSSEC validation (`module-config: "cachedb iterator"`) because the upstream validates and enforces policy.

In a corporate environment with trusted internal DNS servers (such as corporate Infoblox/BIND/AD DNS, an F5 DNS listener, or an Azure DNS Private Resolver / `168.63.129.16`):

1. **Point `forward-zone: "."` at your trusted upstream set** (multiple `forward-addr:` entries for redundancy):
   - Plain DNS over a private network/VNet (`forward-tls-upstream: no`) when the trusted internal upstream handles DNS security, or DoT (`forward-tls-upstream: yes` with `<address>@853#<tls-name>`, specifying the upstream resolver's address, port `853`, and after `#` the name its certificate must match) if internal DNS terminates TLS.
2. **Update Kubernetes `NetworkPolicy` egress** in [`kubernetes/network-policy.yaml`](kubernetes/network-policy.yaml):
   - Replace the Cloudflare Gateway `ipBlock` CIDRs and port `853` under `unbound` egress with your corporate upstream DNS server CIDRs and port (UDP/TCP `53` or TCP `853`).

---

## Known Boundaries

- **Client timeout, `1800` vs `0` (`serve-expired-client-timeout`):** This setting decides whether a client waits for the upstream before it gets a stale record. Each value has benefits:
  - **`1800` (RFC 8767 default, shipped):** After a record expires, Unbound waits up to 1.8 s for the upstream. When the upstream is healthy, clients get a fresh answer, so Zero Trust policy changes and DNS target changes take effect on the first query after expiry. The cost is up to 1.8 s of added latency on that query when the upstream is slow or down. A client whose own timeout is shorter than 1.8 s gives up before the stale record arrives.
  - **`0` (serve from cache, update asynchronously):** Unbound answers at once from memory or Redis and refreshes in the background, so clients never wait on the upstream. This protects latency-sensitive callers such as the trading blotter and AKS retry cascades, even when the upstream is slow rather than down. The cost is that the first query after expiry always gets the stale record (TTL `30`), even when the upstream is healthy, so a changed answer or a new block reaches clients one query late.
- **Uncached names still fail during an outage:** A hostname never resolved (or evicted under memory pressure or past `serve-expired-ttl`) cannot be synthesized when upstream DNS is down. This is why mission-critical names belong in an app team's cache-warmer `ConfigMap`.
- **Stale window (`serve-expired-ttl`):** Set to `259200` seconds (3 days, the RFC 8767 maximum) by default, alongside `cache-max-ttl: 604800` (the RFC's 7-day TTL cap). Lower `serve-expired-ttl` for rapidly rotating DNS targets, or raise it if upstream outages can last longer than three days.
- **Plain DNS trust:** Only use `forward-tls-upstream: no` over a trusted private network; on untrusted networks without a local DNSSEC validator, spoofed responses will be cached in Redis.
