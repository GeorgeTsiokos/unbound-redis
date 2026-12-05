# AGENT.md

Operational reference for AI coding agents working in `unbound-redis`.

## Repository layout

| Path | Purpose |
|---|---|
| `Dockerfile` | Multi-stage build (`alpine:3.25` digest-pinned -> `scratch`) compiling static-pie Unbound with `cachedb`/`hiredis`, verified via NLnet Labs PGP G2 key |
| `ARCHITECTURE.md` | Incident rationale (F5 blotters, AKS Private Endpoints), corporate upstream guidance, and app-team cache-warmer pattern |
| `unbound.conf` | Default Unbound configuration baked into `/etc/unbound/unbound.conf` in the image |
| `docker-compose/` | Single-host Compose stack (`compose.yaml`, `unbound.conf`, `users.acl`, `cachedb-secret.conf`, `README.md`) and optional `examples/` |
| `kubernetes/` | Kustomize manifests and generators (`kustomization.yaml`, `unbound.conf`, `redis.conf`, `seed-primary.sh`, `secrets/*`, `namespace.yaml`, `network-policy.yaml`, `redis-*.yaml`, `unbound-*.yaml`, `README.md`) and optional `examples/` |
| `licenses/` | Verbatim third-party license texts bundled into `/usr/share/licenses/` in the image |
| `macOS/` | Apple `container` CLI scripts for macOS 26 Apple silicon (`up.sh`, `down.sh`, `test.sh`, `unbound.conf`, `README.md`) |
| `tests/` | End-to-end integration tests (`compose-test.sh`, `k8s-test.sh`, `kind.yaml`) |
| `scripts/` | Repository maintenance script (`configure-github.sh`) |
| `keys/releases-g2.asc` | Pinned NLnet Labs PGP release signing key G2 (`2310 1869 0C4D 903E F419 146A A144 323D EAAC DF45`) |
| `renovate.json` | Custom regex managers for Unbound and macOS Redis |
| `.github/` | CI (`ci.yml`), release (`release.yml`), DCO (`dco.yml`), Scorecard (`scorecard.yml`), Dependabot, templates |

## Critical invariants

1. **4-way `unbound.conf` sync.** Keep settings aligned across all four config sources:
   - `unbound.conf`
   - `docker-compose/unbound.conf`
   - `macOS/unbound.conf`
   - `kubernetes/unbound.conf`
   Only deployment-specific fields should differ (`access-control`, `redis-server-host`, `redis-replica-server-*`, and `REDIS_IP` placeholder in `macOS/unbound.conf`). CI enforces a 4-way drift check in `lint` and runs `unbound-checkconf` on all four in `build`. Keep `include: "/etc/unbound/secret/cachedb.conf"` and both Cloudflare Gateway `forward-addr` lines aligned across all four.
2. **Shell compatibility.**
   - Keep `macOS/*.sh`, `tests/*.sh`, and `scripts/*.sh` strictly **bash 3.2 compatible** (macOS default `/bin/bash`): no `declare -A`, `|&`, `&>>`, `readarray`/`mapfile`, `${var,,}`/`${var^^}`, or `coproc`, and avoid GNU-only `sed -i` or `\n` in `sed` replacements.
   - Keep `kubernetes/seed-primary.sh` strictly **POSIX `sh`** (`shellcheck -s sh` clean; runs on busybox `sh` in `redis:alpine`).
3. **Renovate regexes.** Preserve the exact syntax matched by `renovate.json`:
   - `Dockerfile`: `ARG UNBOUND_VERSION=<X.Y.Z>` (builder and final stages)
   - `docker-compose/compose.yaml`, `docker-compose/examples/synology/compose.yaml`, `kubernetes/unbound-deployment.yaml`, `macOS/up.sh`: `ghcr.io/georgetsiokos/unbound-redis:<X.Y.Z>` (with optional `@sha256:...` digest)
   - `macOS/up.sh`: `REDIS_IMAGE=redis:<tag>@sha256:<digest>`
   - `kubernetes/examples/cache-warmer.yaml`, `kubernetes/examples/dns-canary.yaml`: `image: busybox:<tag>@sha256:<digest>`
   - `tests/*-test.sh`: `alpine:<tag>@sha256:<digest>`
   - `.github/workflows/*.yml`: CI tool image tags/digests
4. **No secrets or real IDs.** Never commit real `CF_GATEWAY_ID` values, tokens, passwords, or internal hostnames. Always keep `your-location-id` in `forward-addr` and `change-me-*` placeholders in `docker-compose/users.acl`, `docker-compose/cachedb-secret.conf`, and `kubernetes/secrets/*`.
5. **Verbatim legal/policy files.** Do not alter `LICENSE` terms or reformat `CODE_OF_CONDUCT.md`.
6. **Scratch image constraints.** The final image has no `/bin/sh` or package manager, runs as UID/GID `65532:65532` on port `5353`, and contains only static-PIE binaries (`static-pie linked`, `Type: DYN`, no `NEEDED` or `INTERP`). Keep `ARG BUILDKIT_SBOM_SCAN_STAGE=true` in the `build` stage so the BuildKit SBOM includes compiled libraries. Health checks and exec calls must use TCP probes or invoke `/usr/sbin/unbound-control` directly.
7. **DCO sign-off.** All human commits must include a `Signed-off-by:` trailer matching the commit author email (`git commit -s`); the `dco` CI check rejects unsigned commits.

## Verification commands

Run relevant checks after edits:

```sh
# Shell syntax and lint (bash scripts + POSIX sh seed-primary.sh)
bash -n tests/*.sh scripts/*.sh macOS/*.sh
shellcheck tests/*.sh scripts/*.sh macOS/*.sh
shellcheck -s sh kubernetes/seed-primary.sh

# Manifests and config validation
docker compose -f docker-compose/compose.yaml config --quiet
docker compose -f docker-compose/examples/synology/compose.yaml config --quiet
kubectl kustomize kubernetes >/dev/null
# Also compare non-deployment settings across the 4 unbound.conf sources (see .github/workflows/ci.yml lint job)

# Full image build and Linux end-to-end tests
docker build -t unbound-redis:dev .
IMAGE=unbound-redis:dev tests/compose-test.sh
IMAGE=unbound-redis:dev tests/k8s-test.sh

# macOS (requires Apple Silicon + macOS 26 + Apple `container`, run after ./up.sh)
macOS/test.sh
```
