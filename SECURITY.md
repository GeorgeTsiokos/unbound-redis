# Security

## Reporting a vulnerability

Report security vulnerabilities privately via [GitHub private vulnerability reporting](https://github.com/GeorgeTsiokos/unbound-redis/security/advisories/new) instead of opening a public issue. Reports are acknowledged within a few days.

Report upstream flaws directly to [NLnet Labs](https://nlnetlabs.nl/security-report/) (Unbound) or the [Redis project](https://github.com/redis/redis/security/policy) (Redis).

## Image build security

- **PGP-verified source.** [`Dockerfile`](Dockerfile) downloads NLnet Labs' source tarball over HTTPS/TLS 1.2+ (`--proto '=https' --tlsv1.2`), asserts `unbound -V` reports `Version ${UNBOUND_VERSION}`, and fails unless [`keys/releases-g2.asc`](keys/releases-g2.asc) contains solely NLnet Labs release key G2 (`2310 1869 0C4D 903E F419 146A A144 323D EAAC DF45`) with a `VALIDSIG` from that keyring and no `EXPKEYSIG`, `REVKEYSIG`, `EXPSIG`, `BADSIG`, or `ERRSIG` status lines.
- **Hardened static-PIE binaries on `scratch`.** `unbound`, `unbound-control`, and `unbound-checkconf` are compiled with explicit hardening flags (`-fPIE -fstack-protector-strong -fstack-clash-protection -D_FORTIFY_SOURCE=2`, plus `-fcf-protection` on `amd64` and `-mbranch-protection=standard` on `arm64`, linked with `-static-pie -Wl,-z,relro,-z,now -Wl,-z,noexecstack`) linking musl, OpenSSL, libevent, hiredis, and Expat. Both the build and CI verify ELF headers with `readelf` (`Type: DYN`, zero `NEEDED` shared libraries, and no `INTERP` program interpreter), and CI and release smoke tests also confirm `file` reports `static-pie linked`. The final image contains only those binaries, the CA bundle, third-party license texts under `/usr/share/licenses/`, a default config, and the `nonroot` user.
- **Least privilege.** Unbound runs as UID/GID `65532` on port `5353` with `hide-identity` and `hide-version`. Compose drops all capabilities, enforces `read_only: true`, `no-new-privileges:true`, `mem_limit`, and `pids_limit`, and isolates Redis on an `internal: true` network. Kubernetes enforces the `restricted` Pod Security Standard, disables `automountServiceAccountToken`, keeps Redis `/data` in RAM (`emptyDir.medium: Memory`), and applies strict ingress/egress `NetworkPolicy` rules.
- **Upstream Redis image.** Deployments run the official `redis:8.12-alpine` image pinned by digest in Compose, Kubernetes, and `macOS/up.sh`.
- **SBOM & vulnerability gating.** The builder stage runs `apk upgrade --no-cache` before `apk add --no-cache` so pre-installed Alpine base packages (`musl`, `busybox`, etc.) receive security patches between monthly base-image digest bumps. `ARG BUILDKIT_SBOM_SCAN_STAGE=true` captures all statically linked Alpine packages in the BuildKit SBOM, and the release workflow smoke-tests each architecture and gates publication with Grype (`--fail-on high --only-fixed`) on the local OCI build **before** pushing per-arch digests to GHCR. Weekly Monday rebuilds (06:23 UTC, uncached via `no-cache: true`) run the full uncached CI test suite before publishing.

## Trust boundaries

Unbound trusts every record returned by Redis. Each deployment layers three protections on Redis:
1. **Authentication & ACLs:** Unbound connects as Redis `default` restricted to cache commands (`+get +set +setex +expire +select +ping`), while Kubernetes isolates replication onto a dedicated `repl` ACL user (`+psync +replconf +ping` in `replication.conf`) separate from `admin` (used for readiness probes and `seed-primary.sh`).
2. **Per-deployment `secret-seed`:** Unbound keys Redis entries using `secret-seed` from a mounted include file (`/etc/unbound/secret/cachedb.conf`), failing closed at startup if the file is missing. In Kubernetes, `unbound-auth` (`cachedb.conf`) is separate from `redis-auth` so Redis pods never mount Unbound's `secret-seed`. Generate and verify random credentials via [`scripts/init-secrets.sh`](scripts/init-secrets.sh) (`--check` verifies `secret-seed` as well as cross-file password alignment) before deploying—Redis refuses to start if placeholders remain in its mounted files. Rotating secrets with `--force` orphans cached keys (new `secret-seed`) and, on Kubernetes, rolls all pods with brief auth/replication disruption while old and new passwords coexist.
3. **Network isolation:**

| Deployment | Network boundary and controls |
|---|---|
| Kubernetes | `redis` `NetworkPolicy` allows ingress on TCP `6379` only from `dns` pods labeled `app.kubernetes.io/name` in (`unbound`, `redis`), and egress only to `redis` peers (`6379`), `kube-dns`, and NodeLocal DNSCache (`169.254.20.10/32`). `unbound` `NetworkPolicy` restricts egress to `redis` (`6379`), `kube-dns`, NodeLocal DNSCache, and the configured DoT upstream IPs (`162.159.36.5/32`, `162.159.46.5/32` on TCP `853`). |
| Docker Compose | Redis runs on an `internal: true` `backend` network (zero internet egress, no published port). DNS binds `127.0.0.1` by default unless `DNS_BIND` is changed. `scripts/init-secrets.sh compose` writes `users.acl` and `cachedb-secret.conf` with mode `0600` (and sets container UID ownership `999:1000` and `65532:65532` when run as root). |
| macOS | Designed for local testing only (`127.0.0.1:1053` by default). `up.sh` generates random ephemeral Redis ACL credentials and `secret-seed` inside a `0700` state directory (`~/.local/state/unbound-redis`), keeping `admin-password` at `0600` unmounted and mounted config/ACL files at `0755`/`0644` for non-root container UIDs. |

Unbound's `access-control` rules restrict which client subnets may query the resolver.

### Exposure & NAT edge cases

- **Docker Compose (`DNS_BIND` on a LAN IP) & `ufw`:** Exposes port `53` to that interface; configure `access-control` for your LAN CIDR. Note that on Linux, Docker's `iptables`/`nftables` port publishing bypasses `ufw` rules by default.
- **Docker Desktop & rootless Docker:** Client traffic forwarded through Docker Desktop or rootless networking is SNATed to the bridge gateway IP, so `access-control` cannot distinguish individual external clients.
- **Kubernetes (`LoadBalancer` / `NodePort`):** External traffic arriving through a `LoadBalancer` or `NodePort` Service (with default `externalTrafficPolicy: Cluster`) is SNATed to node IPs, which Unbound's private-range `access-control` rules allow—restrict `loadBalancerSourceRanges` or `NetworkPolicy` if exposing beyond the cluster.
- **macOS (`macOS/`):** Intended only for local testing on `127.0.0.1:1053`, not as a Mac system or LAN resolver.
- **Plain DNS warning:** Unbound disables local DNSSEC validation (`module-config: "cachedb iterator"`). Using an unencrypted plain-DNS upstream risks caching spoofed replies in Redis.

## Verifying an image

Releases are signed keylessly with [Sigstore cosign](https://docs.sigstore.dev/cosign/) v3 (`--recursive`, covering per-platform manifests) into a companion GHCR package (`ghcr.io/georgetsiokos/unbound-redis-signatures`), store native GitHub build provenance attestations in GitHub's attestation service (`push-to-registry: false`), and embed BuildKit SBOM (`.SBOM.SPDX` and build-stage `.SBOM.AdditionalSPDXs`) and SLSA provenance directly in the OCI index so `ghcr.io/georgetsiokos/unbound-redis` contains only human tags.

Signature:

```sh
COSIGN_REPOSITORY=ghcr.io/georgetsiokos/unbound-redis-signatures \
  cosign verify ghcr.io/georgetsiokos/unbound-redis:1.26.2 \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity-regexp '^https://github\.com/GeorgeTsiokos/unbound-redis/\.github/workflows/release\.yml@refs/heads/main$'
```

GitHub provenance attestation (stored natively in GitHub's attestation service; optionally pass `--signer-workflow GeorgeTsiokos/unbound-redis/.github/workflows/release.yml`):

```sh
gh attestation verify oci://ghcr.io/georgetsiokos/unbound-redis:1.26.2 \
  --repo GeorgeTsiokos/unbound-redis
```

BuildKit SBOM and SLSA provenance:

```sh
docker buildx imagetools inspect ghcr.io/georgetsiokos/unbound-redis:1.26.2 --format '{{ json .SBOM }}'
docker buildx imagetools inspect ghcr.io/georgetsiokos/unbound-redis:1.26.2 --format '{{ json .Provenance }}'
```

## Supported versions

Only the latest release receives security fixes. Pin an immutable tag (`1.26.2-r20261204.17.1`, format `<unbound version>-r<YYYYMMDD>.<run number>.<run attempt>`, which the release workflow refuses to overwrite) or a manifest digest in production, and update whenever a new release ships.

*Version numbers mentioned in this document are illustrative and are not updated by Renovate.*
