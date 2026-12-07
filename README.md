# Highly Available DNS

[![ci](https://github.com/GeorgeTsiokos/unbound-redis/actions/workflows/ci.yml/badge.svg)](https://github.com/GeorgeTsiokos/unbound-redis/actions/workflows/ci.yml)
[![release](https://github.com/GeorgeTsiokos/unbound-redis/actions/workflows/release.yml/badge.svg)](https://github.com/GeorgeTsiokos/unbound-redis/actions/workflows/release.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/GeorgeTsiokos/unbound-redis/badge)](https://scorecard.dev/viewer/?uri=github.com/GeorgeTsiokos/unbound-redis)

Standard caching DNS resolvers lose their cache when a pod or container restarts—and once record TTLs expire during an upstream DNS outage, lookups fail until upstream recovers. `unbound-redis` eliminates that blast radius by pairing [Unbound](https://nlnetlabs.nl/projects/unbound/about/) with a shared in-memory [Redis](https://redis.io/) cache (`cachedb`), proactive background refreshing (`prefetch`), and stale-record serving (`serve-expired`, RFC 8767) so resolvers keep answering even when upstream DNS is unreachable or resolvers roll.

Upstream cache misses forward over encrypted DNS-over-TLS (DoT, port `853`) to any DoT-capable resolver—public resolvers (such as `1.1.1.1`), Zero Trust DNS gateways (such as Cloudflare Zero Trust Gateway), or TLS-enabled corporate DNS—or to trusted internal DNS over a private network. Redis runs strictly in memory (no volumes or snapshots), since every record can be refetched from upstream. See [Why & Architecture](ARCHITECTURE.md) for the real-world incident motivation (upstream DNS SPOFs, vendor apps, AKS Private Endpoints) and [Unbound with a Redis DNS cache](https://george.tsiokos.com/posts/2026/12/unbound-redis-dns-cache/) for the blog writeup.

## Architecture

Redis is the primary shared cache. Because Unbound's local memory cache cannot be disabled, it is sized down to a hot LRU (2 MB messages, 4 MB records) and refilled on Redis hits. If Redis is unavailable, Unbound serves hot names from memory and resolves misses upstream.

```text
                         client queries
                               |
        +----------------------+----------------------+
        |                      |                      |
        v                      v                      v
   +---------+            +---------+            +---------+
   | Unbound |            | Unbound |            | Unbound |   (1 per node)
   +---------+            +---------+            +---------+
    |   |   |              |   |   |              |   |   |
    |   |   +--------------|---|---|---+--------------|---|---|---+--> Upstream DNS
    |   |                  |   |                  |   |            (DoT :853 or internal, misses)
    +---|------------------+---|------------------+   |
    |   | writes               |                      |
    |   | reads                | reads                | reads (PreferSameNode)
    v   v                      v                      v
+---------------+      +---------------+      +---------------+
| Redis primary |      | Redis replica |      | Redis replica |
+---------------+      +---------------+      +---------------+
        |                      ^                      ^
        +----- replicates ---->+                      |
        +---------------- replicates ---------------->+
```

On Kubernetes, every Unbound pod writes to `redis-primary` and reads from `redis-replica` (`PreferSameNode`, favoring the Redis pod on its own node); the primary replicates directly to both replicas in a star topology, and cache misses forward from Unbound to your configured upstream resolver (DoT `:853` by default). Docker Compose and macOS run a single Unbound and a single Redis instance. For failure-mode design, corporate upstream adaptation, and the app-team dependency warmer `CronJob`, see [ARCHITECTURE.md](ARCHITECTURE.md).

## Deployments

| Folder | When to use | Guide |
|---|---|---|
| [`docker-compose/`](docker-compose/) | Single Docker host (including [`examples/synology/`](docker-compose/examples/synology/) for Synology DSM). | [docker-compose/README.md](docker-compose/README.md) |
| [`kubernetes/`](kubernetes/) | Cluster of 3+ nodes (Kubernetes 1.34+) with one resolver and one Redis pod per node (spread across zones when labeled). | [kubernetes/README.md](kubernetes/README.md) |
| [`macOS/`](macOS/) | Local testing via Apple [`container`](https://github.com/apple/container) on macOS 26+ (Apple silicon). | [macOS/README.md](macOS/README.md) |

## Image

`ghcr.io/georgetsiokos/unbound-redis` is built from [`Dockerfile`](Dockerfile) using NLnet Labs' PGP-signed source tarball (NLnet Labs does not publish official Linux binaries or container images). The build verifies the tarball against [`keys/releases-g2.asc`](keys/releases-g2.asc) and fails unless that file holds solely NLnet Labs release key G2 (`2310 1869 0C4D 903E F419 146A A144 323D EAAC DF45`).

The resulting binaries (`unbound`, `unbound-control`, `unbound-checkconf`) are static-PIE musl executables on `scratch` (no dynamic loader, shared libraries, or shell), running as UID `65532` on port `5353`. Redis is not bundled; deployments use the official `redis` image.

| Tag | Meaning |
|---|---|
| `1.26.2-r20261204.17.1` | Immutable (`<unbound version>-r<YYYYMMDD>.<run number>.<run attempt>`); release refuses to overwrite |
| `1.26.2` | Latest build of that Unbound version |
| `1.26` | Latest build of that minor version |
| `latest` | Latest build |

*Version numbers in documentation examples are illustrative and are not updated by Renovate. Commit SHAs are recorded in the `org.opencontainers.image.revision` annotation, BuildKit provenance, and GitHub attestations.*

Images target `linux/amd64` and `linux/arm64`, built and smoke-tested on native runners (including `ARG BUILDKIT_SBOM_SCAN_STAGE=true` build-stage SBOM capture and a Grype vulnerability gate against fixable High/Critical CVEs) before merging into one multi-arch manifest. Releases publish after an uncached CI pass on `main` (on pushes touching image build inputs), every Monday at 06:23 UTC for patched static libraries, and on manual dispatch from `main`. Pin an immutable tag or digest in production.

Verify signature ([cosign](https://docs.sigstore.dev/cosign/) v3, stored in `ghcr.io/georgetsiokos/unbound-redis-signatures` so `unbound-redis` keeps clean tags) and native GitHub build provenance ([GitHub CLI](https://cli.github.com/)):

```sh
COSIGN_REPOSITORY=ghcr.io/georgetsiokos/unbound-redis-signatures \
  cosign verify ghcr.io/georgetsiokos/unbound-redis:1.26.2 \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity-regexp '^https://github\.com/GeorgeTsiokos/unbound-redis/\.github/workflows/release\.yml@refs/heads/main$'

gh attestation verify oci://ghcr.io/georgetsiokos/unbound-redis:1.26.2 \
  --repo GeorgeTsiokos/unbound-redis
```

See [SECURITY.md](SECURITY.md) for BuildKit SBOM inspection, trust boundaries, and vulnerability reporting.

## Configuration

Each deployment forwards upstream misses via two redundant `forward-addr` directives under `forward-zone: "."`:

| Upstream | `forward-addr` |
|---|---|
| Cloudflare DNS (DoT) | `1.1.1.1@853#cloudflare-dns.com` and `1.0.0.1@853#cloudflare-dns.com` |
| Cloudflare Zero Trust Gateway *(shipped template)* | `162.159.36.5@853#your-location-id.cloudflare-gateway.com` and `162.159.46.5@853#your-location-id.cloudflare-gateway.com` |
| Custom DoT resolver | `<address>@853#<certificate-tls-name>` |
| Trusted internal / corporate DNS *(private network only)* | `<address>` (set `forward-tls-upstream: no`; see [Corporate & Internal Upstream DNS](ARCHITECTURE.md#corporate--internal-upstream-dns)) |

Default shipped lines:

```text
forward-addr: 162.159.36.5@853#your-location-id.cloudflare-gateway.com
forward-addr: 162.159.46.5@853#your-location-id.cloudflare-gateway.com
```

`forward-addr` specifies the upstream resolver's address, port `853`, and after `#` the name its TLS certificate must match. Replace `your-location-id` on both lines with your own ID (or switch to any upstream from the table above). Never commit a real location ID.

| Deployment | How to configure |
|---|---|
| Docker Compose | Edit `forward-addr` in [`docker-compose/unbound.conf`](docker-compose/unbound.conf) |
| Kubernetes | Edit `forward-addr` in [`kubernetes/unbound.conf`](kubernetes/unbound.conf) (and update `ipBlock` CIDRs/ports in [`kubernetes/network-policy.yaml`](kubernetes/network-policy.yaml) if using a non-Gateway upstream) |
| macOS | Forwards to `1.1.1.1` / `1.0.0.1` over DoT out of the box (`./up.sh`); edit `forward-addr` in [`macOS/unbound.conf`](macOS/unbound.conf) to use another upstream |
| Cloudflare Gateway location ID | Zero Trust dashboard > DNS locations > your location > DoT hostname (`<id>.cloudflare-gateway.com`) |

Unbound runs without a local DNSSEC validator (`module-config: "cachedb iterator"`), expecting upstream DoT or a trusted internal resolver to validate and enforce policy. Do not use plain DNS over untrusted networks: without a local validator, any spoofed upstream reply lands directly in the shared Redis cache.

### Cloudflare Zero Trust Gateway notes

When forwarding to Cloudflare Zero Trust Gateway:

- **Log and policy granularity:** Gateway sees only cache misses originating from the resolver's address, so Gateway DNS logs and per-client/device policies lose individual client visibility.
- **Policy propagation delay:** Domains newly blocked in Zero Trust continue resolving from cache until their cached TTL expires. With the RFC 8767 default `serve-expired-client-timeout: 1800`, Unbound waits up to 1.8 s for the upstream after expiry, so with a healthy upstream policy changes apply on the first query after the TTL lapses. Only when the upstream is slow or down does the client get a stale answer (up to `serve-expired-ttl`, 3 days). Setting the timeout to `0` answers from cache at once and refreshes in the background, so policy changes then take effect on the following query.

## Contributing and security

See [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md), [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md), and [MAINTAINER.md](MAINTAINER.md).

## License

Apache-2.0 ([LICENSE](LICENSE)).

See [NOTICE](NOTICE) for third-party attributions. The component versions below are baseline examples from the initial Alpine build; each published image's BuildKit SBOM records the exact statically linked versions.

| Component | License |
|---|---|
| Unbound 1.26.2 | BSD-3-Clause |
| musl 1.2.6 | MIT |
| OpenSSL 3.5.10 | Apache-2.0 |
| libevent 2.1.13 | BSD-3-Clause |
| hiredis 1.3.0 | BSD-3-Clause |
| Expat 2.11.0 | MIT |
| Mozilla CA bundle | MPL-2.0 |

OCI license label: `Apache-2.0 AND BSD-3-Clause AND MIT AND MPL-2.0`.
