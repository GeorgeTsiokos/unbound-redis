# AGENTS.md

Operational reference for AI coding agents working in `unbound-redis`.

## Repository layout

| Path | Purpose |
|---|---|
| `Dockerfile` | Multi-stage build (`alpine:3.25` digest-pinned -> `scratch`) compiling static-PIE Unbound with `cachedb`/`hiredis`, verified via NLnet Labs PGP G2 key |
| `ARCHITECTURE.md` | Incident rationale (F5 blotters, AKS Private Endpoints), corporate upstream guidance, and app-team cache-warmer pattern |
| `unbound.conf` | Default Unbound configuration baked into `/etc/unbound/unbound.conf` in the image |
| `docker-compose/` | Single-host Compose stack (`compose.yaml`, `unbound.conf`, `users.acl`, `cachedb-secret.conf`, `README.md`) and optional `examples/` |
| `kubernetes/` | Kustomize manifests and generators (`kustomization.yaml`, `unbound.conf`, `redis.conf`, `seed-primary.sh`, `secrets/*`, `namespace.yaml`, `network-policy.yaml`, `redis-*.yaml`, `unbound-*.yaml`, `README.md`) and optional `examples/` |
| `licenses/` | Verbatim third-party license texts bundled into `/usr/share/licenses/` in the image |
| `macOS/` | Apple `container` CLI scripts for macOS 26+ (Apple silicon) (`up.sh`, `down.sh`, `test.sh`, `unbound.conf`, `README.md`) |
| `tests/` | End-to-end integration tests (`compose-test.sh`, `k8s-test.sh`, `kind.yaml`) |
| `scripts/` | Maintenance scripts (`configure-github.sh`, `init-secrets.sh`) |
| `keys/releases-g2.asc` | Pinned NLnet Labs PGP release signing key G2 (`2310 1869 0C4D 903E F419 146A A144 323D EAAC DF45`) |
| `renovate.json` | Dependency updates across all ecosystems (monthly schedule, immediate security alerts) |
| `.gitignore` | Ignores local `.env` overrides, scratch files, and build artifacts (`image.tar`) |
| `.github/` | CI (`ci.yml`), CodeQL (`codeql.yml`), release (`release.yml`), DCO (`dco.yml`), Scorecard (`.github/workflows/scorecard.yml`), Scorecard check annotations (`.github/scorecard.yml`), templates |

## Critical invariants

1. **4-way `unbound.conf` sync.** Keep settings aligned across all four config sources:
   - `unbound.conf`
   - `docker-compose/unbound.conf`
   - `macOS/unbound.conf`
   - `kubernetes/unbound.conf`
   Only deployment-specific fields should differ (`access-control`, `redis-server-host`, `redis-replica-server-*`, `redis-replica-timeout`, and the `REDIS_IP` placeholder in `macOS/unbound.conf`). CI enforces a 4-way drift check in `lint` and runs `unbound-checkconf` on all four in `build`. Keep `include: "/etc/unbound/secret/cachedb.conf"` and both Cloudflare Gateway `forward-addr` lines aligned across all four.
2. **Shell compatibility.**
   - Keep `macOS/*.sh`, `tests/*.sh`, and `scripts/*.sh` strictly **bash 3.2 compatible** (macOS default `/bin/bash`): no `declare -A`, `|&`, `&>>`, `readarray`/`mapfile`, `${var,,}`/`${var^^}`, or `coproc`, and avoid GNU-only `sed -i` or `\n` in `sed` replacements.
   - Keep `kubernetes/seed-primary.sh` and the embedded CronJob scripts in `kubernetes/examples/*.yaml` strictly **POSIX `sh`** (`shellcheck -s sh` clean; run on busybox `sh`).
3. **Renovate managers & regexes.** Preserve the exact syntax matched by `renovate.json`:
   - Built-in managers (`github-actions`, `dockerfile`, `docker-compose`, `kubernetes`): action SHAs, `Dockerfile` Alpine builder digest, Compose `ghcr.io`/`redis` images (`docker-compose/compose.yaml`, `docker-compose/examples/synology/compose.yaml`), and Kubernetes manifests (`kubernetes/*.yaml`, `kubernetes/examples/*.yaml`)
   - `Dockerfile`: `ARG UNBOUND_VERSION=<X.Y.Z>` (builder and final stages)
   - `macOS/up.sh`: `ghcr.io/georgetsiokos/unbound-redis:<X.Y.Z>` (with optional `@sha256:...` digest) and `REDIS_IMAGE=redis:<tag>@sha256:<digest>`
   - `tests/*-test.sh`: `alpine:<tag>@sha256:<digest>`
   - `.github/workflows/{ci,release}.yml`: CI tool image tags/digests
   - Every Docker `custom.regex` manager in `renovate.json` must define `autoReplaceStringTemplate` containing `newDigest` (enforced by CI alongside checking that no Docker dependency is marked `digestPinningUnsupported`)
4. **No secrets or real IDs.** Never commit real Gateway location IDs, tokens, passwords, or internal hostnames. Always keep `your-location-id` in `forward-addr` and `change-me-*` placeholders (`change-me-unbound-password`, `change-me-repl-password`, `change-me-admin-password`, `change-me-secret-seed`) in `docker-compose/users.acl`, `docker-compose/cachedb-secret.conf`, and `kubernetes/secrets/*`.
5. **Verbatim legal/policy files.** Do not alter `LICENSE` terms, `licenses/*` third-party license texts, or reformat `CODE_OF_CONDUCT.md`.
6. **Scratch image constraints.** The final image has no `/bin/sh` or package manager, runs as UID/GID `65532:65532` on port `5353`, and contains only static-PIE binaries (`static-pie linked`, `Type: DYN`, no `NEEDED` or `INTERP`). Keep `ARG BUILDKIT_SBOM_SCAN_STAGE=true` and `apk upgrade --no-cache` in the `build` stage so the BuildKit SBOM includes compiled libraries and weekly rebuilds pick up patched Alpine base packages. Health checks and exec calls must use TCP probes or invoke `/usr/sbin/unbound-control` directly.
7. **DCO sign-off.** All human commits must include a `Signed-off-by:` trailer matching the commit author email (`git commit -s`); the `dco` CI check rejects commits missing a matching `Signed-off-by:` trailer.
8. **Signed commits.** `main`'s ruleset enforces `required_signatures` on all commits—unsigned commits block merging (including auto-merge) even when all CI checks and reviews pass. **ALWAYS** create verified signed commits (local GPG/SSH signing via `git commit -S`, or when committing as a GitHub App without a local signing key, create the commit via GitHub's GraphQL `createCommitOnBranch` API so GitHub signs it automatically, including a `Signed-off-by:` trailer matching the commit author email). Never push unsigned commits to a PR branch.

## Verification commands

Run relevant checks after edits:

```sh
# Shell syntax and lint (bash scripts + POSIX sh seed-primary.sh; CI also checks embedded CronJob sh scripts in kubernetes/examples/*.yaml and Renovate config/extraction)
bash -n tests/*.sh scripts/*.sh macOS/*.sh
shellcheck tests/*.sh scripts/*.sh macOS/*.sh
shellcheck -s sh kubernetes/seed-primary.sh

# Manifests and config validation
docker compose -f docker-compose/compose.yaml config --quiet
docker compose -f docker-compose/examples/synology/compose.yaml config --quiet
kubectl kustomize kubernetes >/dev/null
# Also compare non-deployment settings across the 4 unbound.conf sources and image pins across deployments (see .github/workflows/ci.yml lint job)

# Full image build and Linux end-to-end tests
docker build -t unbound-redis:dev .
IMAGE=unbound-redis:dev tests/compose-test.sh
IMAGE=unbound-redis:dev tests/k8s-test.sh

# macOS (requires Apple silicon + macOS 26+ + Apple `container`, run after macOS/up.sh)
macOS/test.sh
```
