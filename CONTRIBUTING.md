# Contributing

Contributions must keep the container image and all three deployments (Docker Compose, Kubernetes, and macOS) working.

## Ground rules

- Follow the [Code of Conduct](CODE_OF_CONDUCT.md).
- Report security issues privately per [SECURITY.md](SECURITY.md).
- Open an issue to agree on scope before starting large changes.
- Never commit real Cloudflare Gateway location IDs, secrets, or internal hostnames — always keep `your-location-id`.

## Sign off commits (DCO)

Every human commit must carry a `Signed-off-by:` trailer matching the commit author's email under the [Developer Certificate of Origin](https://developercertificate.org/). The `dco` workflow rejects unsigned PR commits (bot commits are exempt).

```sh
git commit -s
git rebase --signoff <base>   # amend existing commits
```

When committing from the GitHub web UI, include the trailer manually in the commit message:

```
Signed-off-by: Your Name <your-email@example.com>
```

## Local development and tests

Docker is required for all tests; Kubernetes tests also require [kind](https://kind.sigs.k8s.io/) and `kubectl`.

```sh
docker build -t unbound-redis:dev .
IMAGE=unbound-redis:dev tests/compose-test.sh
IMAGE=unbound-redis:dev tests/k8s-test.sh
```

- `CF_GATEWAY_ID` is optional. When unset, both tests forward over DoT to `1.1.1.1` (exercising TLS and certificate verification). Set `CF_GATEWAY_ID=<location-id>` to test against your Gateway location.
- Set `KEEP_CLUSTER=1` to keep the `kind` cluster running after `tests/k8s-test.sh`.
- Scripts run on Linux, WSL, and Git Bash, and must stay compatible with macOS bash 3.2 and BSD `sed` (CI validates on Linux only).
- [`tests/kind.yaml`](tests/kind.yaml) creates a control-plane node and three zoned workers using a digest-pinned `kindest/node:v1.37.0` image (Kubernetes 1.34+ is required for `trafficDistribution: PreferSameNode`). Update node pins deliberately with a matching digest.

| Test | Coverage |
|---|---|
| [`tests/compose-test.sh`](tests/compose-test.sh) | Populates Redis; verifies restarted Unbound answers from Redis and promotes repeat hits to local memory; serves stale records during upstream outage; fails uncached lookups during outage; serves hot memory records with both Redis and upstream down. |
| [`tests/k8s-test.sh`](tests/k8s-test.sh) | Verifies one Unbound and one Redis pod per node with zero PVCs; `PreferSameNode` read locality and primary writes; `NetworkPolicy` ingress and egress isolation; primary rebuild from replica on pod delete and node loss; supervisor re-pointing detached replicas. |

### macOS

[`macOS/`](macOS/) requires Apple [`container`](https://github.com/apple/container) on macOS 26 (Apple silicon). Because GitHub's macOS runners lack nested virtualization, CI only runs `shellcheck`, `unbound-checkconf`, and the `unbound.conf` drift check on `macOS/`. If you modify `macOS/`, run `./up.sh` and `./test.sh` on a Mac and include the output in your PR (or note that you do not have a Mac so a maintainer can run it).

## Pull requests

Keep each PR focused on a single concern, fill out [`.github/PULL_REQUEST_TEMPLATE.md`](.github/PULL_REQUEST_TEMPLATE.md) with test evidence, and update the relevant deployment README if behavior changes. Pull requests from forks lack access to the `CF_GATEWAY_ID` secret and run CI against `1.1.1.1` over DoT. Squash merge is the only merge method.

Required status checks:

| Check | What it verifies |
|---|---|
| `lint` | `shellcheck` (including POSIX `sh` check on `seed-primary.sh`), `hadolint`, `kubeconform`, `actionlint`, strict Renovate config validation, `docker compose config`, and the 4-way `unbound.conf` drift check across `unbound.conf`, `docker-compose/unbound.conf`, `macOS/unbound.conf`, and `kubernetes/unbound-configmap.yaml`. |
| `build` | Builds the image (supports `no-cache` from `release.yml`) and verifies `--enable-cachedb`, `Version`, UID `65532:65532`, absence of `/bin/sh`, `static-pie linked` + PIE `Type: DYN` (`readelf`), and `unbound-checkconf` across all four configs. |
| `compose` | Runs `tests/compose-test.sh`. |
| `kubernetes` | Runs `tests/k8s-test.sh`. |
| `dco` | Verifies every non-bot commit carries `Signed-off-by:` (exempting only `dependabot[bot]` and `renovate[bot]` PRs with their exact bot emails). |

## Dependencies

- **Unbound and macOS Redis ([Renovate](renovate.json)):** Updates `ARG UNBOUND_VERSION` in [`Dockerfile`](Dockerfile) from NLnet Labs releases, updates digest-pinned `ghcr.io/georgetsiokos/unbound-redis` references in [`docker-compose/compose.yaml`](docker-compose/compose.yaml), [`kubernetes/unbound-deployment.yaml`](kubernetes/unbound-deployment.yaml), and [`macOS/up.sh`](macOS/up.sh), and updates the digest-pinned `REDIS_IMAGE` in `macOS/up.sh`.
- **Everything else ([Dependabot](.github/dependabot.yml)):** Updates the Alpine builder digest, GitHub Actions SHAs, and digest-pinned Redis in Docker Compose and Kubernetes.

## Automated releases

Maintainers do not tag releases manually. [`.github/workflows/release.yml`](.github/workflows/release.yml) runs after an uncached CI pass on `main` (skipping docs-only pushes), every Monday at 06:23 UTC (to relink patched Alpine static libraries), and on manual dispatch from `main`. It builds and smoke-tests `linux/amd64` and `linux/arm64` natively, scans the build-stage SPDX SBOM with Grype (`--fail-on high --only-fixed`), merges the multi-arch manifest on `ghcr.io/georgetsiokos/unbound-redis`, attaches BuildKit SBOM and SLSA provenance plus a GitHub provenance attestation, and signs with `cosign` inside the `release` environment (`main`-only).

Published tags:
- `<unbound version>-r<YYYYMMDD>.<run number>.<run attempt>` (immutable, e.g., `1.26.2-r20261204.17.1`)
- `<unbound version>` (e.g., `1.26.2`)
- `<major.minor>` (e.g., `1.26`)
- `latest`
- `sha-<12-character commit>` (created once per commit; never overwritten by rebuilds)
