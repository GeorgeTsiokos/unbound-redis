# Highly Available DNS for Cloudflare Zero Trust

[![ci](https://github.com/GeorgeTsiokos/unbound-redis/actions/workflows/ci.yml/badge.svg)](https://github.com/GeorgeTsiokos/unbound-redis/actions/workflows/ci.yml)
[![release](https://github.com/GeorgeTsiokos/unbound-redis/actions/workflows/release.yml/badge.svg)](https://github.com/GeorgeTsiokos/unbound-redis/actions/workflows/release.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/GeorgeTsiokos/unbound-redis/badge)](https://scorecard.dev/viewer/?uri=github.com/GeorgeTsiokos/unbound-redis)

[Unbound](https://nlnetlabs.nl/projects/unbound/about/) caching DNS resolver backed by [Redis](https://redis.io/) in front of a [Cloudflare Zero Trust](https://www.cloudflare.com/zero-trust/) Gateway DNS location. Unbound answers from cache, serves expired records while refreshing in the background, and persists cached answers across resolver restarts and multiple instances via Redis.

Every upstream query uses DNS-over-TLS (DoT); trusted internal or plain DNS upstreams work too. Redis runs strictly in memory (no volumes or snapshots), since every record can be refetched from upstream. See [Why & Architecture](ARCHITECTURE.md) for the incident motivation (upstream DNS SPOFs, vendor apps, AKS Private Endpoints) and [Unbound with a Redis DNS cache](https://george.tsiokos.com/posts/2026/12/unbound-redis-dns-cache/) for the blog writeup.

## Architecture

Redis is the primary shared cache. Because Unbound's local memory cache cannot be disabled, it is sized down to a hot LRU (2 MB messages, 4 MB records) and refilled on Redis hits. If Redis is unavailable, Unbound serves hot names from memory and resolves misses upstream.

```
                         client queries
                               |
        +----------------------+----------------------+
        |                      |                      |
        v                      v                      v
   +---------+            +---------+            +---------+
   | Unbound |            | Unbound |            | Unbound |   (1 per node)
   +---------+            +---------+            +---------+
    |   |   |              |   |   |              |   |   |
    |   |   +--------------|---|---|---+--------------|---|---|---+--> Cloudflare Gateway
    |   |                  |   |                  |   |            (DoT :853, misses)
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

On Kubernetes, every Unbound pod writes to `redis-primary` and reads from `redis-replica` (`PreferSameNode`, favoring the Redis pod on its own node); the primary replicates directly to both replicas in a star topology, and cache misses go over DoT from Unbound to Cloudflare Gateway. Docker Compose and macOS run a single Unbound and a single Redis instance. For failure-mode design, corporate upstream adaptation, and the app-team dependency warmer `CronJob`, see [ARCHITECTURE.md](ARCHITECTURE.md).

## Deployments

| Folder | When to use | Guide |
|---|---|---|
| [`docker-compose/`](docker-compose/) | Single Docker host (including [`examples/synology/`](docker-compose/examples/synology/) for Synology DSM). | [docker-compose/README.md](docker-compose/README.md) |
| [`kubernetes/`](kubernetes/) | Cluster of 3+ nodes (Kubernetes 1.34+) with one resolver and one Redis pod per node (spread across zones when labeled). | [kubernetes/README.md](kubernetes/README.md) |
| [`macOS/`](macOS/) | Local testing via Apple [`container`](https://github.com/apple/container) on macOS 26 (Apple silicon). | [macOS/README.md](macOS/README.md) |

## Image

`ghcr.io/georgetsiokos/unbound-redis` is built from [`Dockerfile`](Dockerfile) using NLnet Labs' PGP-signed source tarball (NLnet Labs does not publish official Linux binaries or container images). The build verifies the tarball against [`keys/releases-g2.asc`](keys/releases-g2.asc) and fails unless that file holds solely NLnet Labs release key G2 (`2310 1869 0C4D 903E F419 146A A144 323D EAAC DF45`).

The resulting binaries (`unbound`, `unbound-control`, `unbound-checkconf`) are static-pie musl executables on `scratch` (no dynamic loader, shared libraries, or shell), running as UID `65532` on port `5353`. Redis is not bundled; deployments use the official `redis` image.

| Tag | Meaning |
|---|---|
| `1.26.2-r20261204.17.1` | Immutable (`<unbound version>-r<YYYYMMDD>.<run number>.<run attempt>`); release refuses to overwrite |
| `1.26.2` | Latest build of that Unbound version |
| `1.26` | Latest build of that minor version |
| `latest` | Latest build |
| `sha-<12 characters>` | First image built from that commit (rebuilds do not overwrite it) |

*Version numbers in examples here and in [SECURITY.md](SECURITY.md) are illustrative and are not updated by Renovate.*

Images target `linux/amd64` and `linux/arm64`, built and smoke-tested on native runners (including `ARG BUILDKIT_SBOM_SCAN_STAGE=true` build-stage SBOM capture and a Grype vulnerability gate against fixable High/Critical CVEs) before merging into one multi-arch manifest. Releases publish after an uncached CI pass on `main` (on pushes touching image build inputs), every Monday at 06:23 UTC for patched static libraries, and on manual dispatch from `main`. Pin an immutable tag or digest in production.

Verify signature ([cosign](https://docs.sigstore.dev/cosign/) v3) and build provenance ([GitHub CLI](https://cli.github.com/)):

```sh
cosign verify ghcr.io/georgetsiokos/unbound-redis:1.26.2 \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity-regexp '^https://github\.com/GeorgeTsiokos/unbound-redis/\.github/workflows/release\.yml@refs/heads/main$'

gh attestation verify oci://ghcr.io/georgetsiokos/unbound-redis:1.26.2 \
  --repo GeorgeTsiokos/unbound-redis
```

See [SECURITY.md](SECURITY.md) for BuildKit SBOM inspection, trust boundaries, and vulnerability reporting.

## Configuration

Each deployment forwards upstream queries via two redundant `forward-addr` directives:

| Deployment | How to configure |
|---|---|
| Gateway location ID | Zero Trust dashboard > DNS locations > your location > DoT hostname (`<id>.cloudflare-gateway.com`) |
| Docker Compose | Edit `forward-addr` in [`docker-compose/unbound.conf`](docker-compose/unbound.conf) |
| Kubernetes | Edit `forward-addr` in [`kubernetes/unbound.conf`](kubernetes/unbound.conf) |
| macOS | Pass `CF_GATEWAY_ID=<id> ./up.sh` |

Default shipped lines:

```text
forward-addr: 162.159.36.5@853#your-location-id.cloudflare-gateway.com
forward-addr: 162.159.46.5@853#your-location-id.cloudflare-gateway.com
```

Replace `your-location-id` on both lines with your own ID; Unbound validates the TLS certificate against the hostname after `#`. Never commit a real location ID.

| Upstream | `forward-addr` |
|---|---|
| Cloudflare DNS (no Gateway) | `1.1.1.1@853#cloudflare-dns.com` and `1.0.0.1@853#cloudflare-dns.com` |
| Custom DoT resolver | `<address>@853#<certificate-tls-name>` |
| Plain DNS *(not recommended)* | `<address>` (set `forward-tls-upstream: no`) |

Because Gateway enforces filtering and validates DNSSEC upstream, Unbound runs without a local validator (`module-config: "cachedb iterator"`). Do not use plain DNS in production: without a local validator, any spoofed upstream reply lands directly in the shared Redis cache.

### Zero Trust Gateway behavior

- **Log and policy granularity:** Gateway sees only cache misses originating from the resolver's address, so Gateway DNS logs and per-client/device policies lose individual client visibility.
- **Policy propagation delay:** Domains newly blocked in Zero Trust continue resolving from cache until their cached TTL expires. Because `serve-expired-client-timeout` is `0`, the first query after expiry also receives a stale cached answer immediately while Unbound refreshes in the background (so policy changes take effect on the following query, or up to `serve-expired-ttl` during an upstream outage).

## Contributing and security

See [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md), [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md), and [MAINTAINER.md](MAINTAINER.md).

## License

Apache-2.0 ([LICENSE](LICENSE)).

See [NOTICE](NOTICE) for third-party attributions. The component versions below are baseline examples from the initial Alpine build; each published image's BuildKit SBOM records the exact statically-linked versions.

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
