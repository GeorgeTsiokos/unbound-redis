# Contributing

Contributions must keep the container image and all three deployments (Docker Compose, Kubernetes, and macOS) working.

## Ground rules

- Follow the [Code of Conduct](CODE_OF_CONDUCT.md).
- Report security issues privately per [SECURITY.md](SECURITY.md).
- Open an issue to agree on scope before starting large changes.
- Never commit real Cloudflare Gateway location IDs, secrets, or internal hostnames—always keep `your-location-id` and the `change-me-*` placeholders.

## Sign off commits (DCO)

Every human commit must carry a `Signed-off-by:` trailer matching the commit author's email under the [Developer Certificate of Origin](https://developercertificate.org/). The `dco` workflow rejects PR commits missing a matching `Signed-off-by:` trailer (only `renovate[bot]` commits on its own PRs are exempt).

```sh
git commit -s
git rebase --signoff <base>   # amend existing commits
```

When committing from the GitHub web UI, include the trailer manually in the commit message:

```text
Signed-off-by: Your Name <your-email@example.com>
```

## Local development and tests

Docker is required for all tests; Kubernetes tests also require [kind](https://kind.sigs.k8s.io/) and `kubectl`.

```sh
docker build -t unbound-redis:dev .
IMAGE=unbound-redis:dev tests/compose-test.sh
IMAGE=unbound-redis:dev tests/k8s-test.sh
```

- Both tests forward over DoT to `1.1.1.1` and `1.0.0.1` (exercising TLS and certificate verification) without requiring external credentials.
- Set `KEEP_CLUSTER=1` to keep the `kind` cluster running after `tests/k8s-test.sh`.
- Scripts run on Linux, WSL, and Git Bash, and must stay compatible with macOS bash 3.2 and BSD `sed` (CI validates on Linux only).
- [`tests/kind.yaml`](tests/kind.yaml) creates a control-plane node and three zoned workers using a digest-pinned `kindest/node:v1.37.0` image (Kubernetes 1.34+ is required for `trafficDistribution: PreferSameNode`). Update node pins deliberately with a matching digest.

| Test | Coverage |
|---|---|
| [`tests/compose-test.sh`](tests/compose-test.sh) | Verifies Redis ACL enforcement (`NOAUTH`) and populates Redis; verifies restarted Unbound answers from Redis and promotes repeat hits to local memory; serves stale records during upstream outage (both warm and after Unbound restart from Redis); fails uncached lookups during outage; serves hot memory records and `health.unbound.local.` with both Redis and upstream down; resolves upstream when Redis is down and upstream is healthy. |
| [`tests/k8s-test.sh`](tests/k8s-test.sh) | Verifies one Unbound and one Redis pod per node with zero PVCs; `unbound` Service UDP/TCP/local resolution; `PreferSameNode` read locality, primary writes, and Redis reads after Unbound pod restart; positive-controlled `NetworkPolicy` and ACL checks; primary rebuild from replica on pod delete and node loss; post-failover writes and replication; supervisor re-pointing detached replicas. |

### macOS

[`macOS/`](macOS/) requires Apple [`container`](https://github.com/apple/container) on macOS 26+ (Apple silicon). Because GitHub's macOS runners lack nested virtualization, CI only runs `shellcheck`, `unbound-checkconf`, the 4-way `unbound.conf` drift check, and the cross-deployment image pin drift check on `macOS/`. If you modify `macOS/`, run `./up.sh` and `./test.sh` on a Mac and include the output in your PR (or note that you do not have a Mac so a maintainer can run it).

## Pull requests

Keep each PR focused on a single concern, fill out [`.github/PULL_REQUEST_TEMPLATE.md`](.github/PULL_REQUEST_TEMPLATE.md) with test evidence, and update the relevant deployment README if behavior changes. Both pull requests and release builds run CI against `1.1.1.1` / `1.0.0.1` over DoT. On `main`, branches must be up to date before merging, 1 approving code-owner review is required (with last-push approval and stale review dismissal), squash merge is the only merge method, and signed commits are required.

Required status checks:

| Check | What it verifies |
|---|---|
| `lint` | `shellcheck` (including POSIX `sh` checks on `kubernetes/seed-primary.sh` and the embedded example CronJob scripts), `hadolint`, `kubeconform`, `actionlint`, strict Renovate config validation, extraction coverage, and Docker digest-pinning support (`autoReplaceStringTemplate` with `newDigest` and no `digestPinningUnsupported` Docker dependencies), `docker compose config`, 4-way `unbound.conf` drift check, `scripts/init-secrets.sh` (generate and `--check` on copies of the placeholder files), and cross-deployment `redis`/`unbound-redis` image pin drift check. |
| `build` | Builds the image (supports `no-cache` from `release.yml` or manual `workflow_dispatch`) and verifies `--enable-cachedb` and the linked `cachedb` module (`Dockerfile` also asserts `Version ${UNBOUND_VERSION}`), UID `65532:65532`, absence of `/bin/sh`, `static-pie linked` (`file`) + PIE `Type: DYN` with zero `NEEDED`/`INTERP` (`readelf`), `/usr/share/licenses/`, fail-closed `unbound-checkconf` without `/etc/unbound/secret/cachedb.conf`, and `unbound-checkconf` across all four configs with a secret mounted. |
| `compose` | Runs `tests/compose-test.sh` against the built image; a PR that changes the pinned image in `docker-compose/compose.yaml` also runs it against that published image. |
| `kubernetes` | Runs `tests/k8s-test.sh`. |
| `dco` | Verifies every non-bot commit carries `Signed-off-by:` (exempting only `renovate[bot]` PRs with its exact bot email). |

The `changes` job in [`.github/workflows/ci.yml`](.github/workflows/ci.yml) gates `build`, `compose`, `kubernetes`, and heavy container-based `lint` steps (`kubeconform`, `actionlint`, Renovate extraction) to paths that affect them (skipped jobs report `skipped`, which satisfies required status checks), while fast `lint` checks and `dco` always run; unclassified paths fail safe to the full suite. [`.github/workflows/codeql.yml`](.github/workflows/codeql.yml) runs CodeQL `actions` SAST on pull requests and pushes to `main` touching `.github/workflows/**` (plus a weekly schedule).

## Dependencies

- **[Renovate](renovate.json)** manages all dependencies: Unbound releases (`ARG UNBOUND_VERSION`), published `ghcr.io/georgetsiokos/unbound-redis` tags/digests, and security advisories (GitHub vulnerability alerts + OSV) run immediately, while all other routine updates (GitHub Actions, the Alpine builder digest in [`Dockerfile`](Dockerfile), Redis across all deployments, BusyBox/Alpine test & example images, and CI tool images) run monthly.

## Automated releases

Maintainers do not tag releases manually. [`.github/workflows/release.yml`](.github/workflows/release.yml) runs after an uncached CI pass on `main` (on pushes touching image build inputs), every Monday at 06:23 UTC (running `apk upgrade --no-cache` to relink patched base and added Alpine static libraries between monthly base-image digest bumps), and on manual dispatch from `main`. It builds `linux/amd64` and `linux/arm64` locally, scans each build-stage SPDX SBOM with Grype (`--fail-on high --only-fixed`) and runs architecture smoke tests **before** pushing per-arch digests, verifies pushed layer digests match the scanned local build, merges them into the immutable multi-arch manifest on `ghcr.io/georgetsiokos/unbound-redis` (with embedded BuildKit SBOM and SLSA provenance), creates a native GitHub provenance attestation (`push-to-registry: false`), and signs via `cosign` into `ghcr.io/georgetsiokos/unbound-redis-signatures` inside the `release` environment **before** moving floating tags (`latest`, `<major.minor>`, and `<version>`).

Published tags:
- `<unbound version>-r<YYYYMMDD>.<run number>.<run attempt>` (immutable, e.g., `1.26.2-r20261204.17.1`)
- `<unbound version>` (e.g., `1.26.2`)
- `<major.minor>` (e.g., `1.26`)
- `latest`
