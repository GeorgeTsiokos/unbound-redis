# Maintainer setup

For repository owners setting up a fresh clone or fork, in order:

1. Run [`scripts/configure-github.sh`](scripts/configure-github.sh) after the initial commit is on `main` (pass `--dry-run` first to inspect API calls; safe to rerun):

   ```sh
   CF_GATEWAY_ID=<your-location-id> scripts/configure-github.sh
   ```

   This configures repository metadata, squash-only merges, security features, SHA-pinned Actions policy, fork PR contributor approval, the `main`-only `release` deployment environment, the `main` ruleset, and the Actions `CF_GATEWAY_ID` secret (not exposed to Dependabot).
2. After the first PR merges, install the [Renovate GitHub App](https://github.com/apps/renovate) on this repository only. Renovate updates `ARG UNBOUND_VERSION` in `Dockerfile`, digest-pins `ghcr.io/georgetsiokos/unbound-redis` across `docker-compose/compose.yaml`, `kubernetes/unbound-deployment.yaml`, and `macOS/up.sh`, and updates `REDIS_IMAGE` in `macOS/up.sh`; [Dependabot](.github/dependabot.yml) manages all other updates.
3. After the first release runs, set the GHCR package visibility to **Public** and link it to this repository in GitHub's package UI (no API exists for this), then verify anonymous `docker pull` and `cosign verify`.
4. Confirm the `main` ruleset enforces PRs, squash-only merges, linear history, no force-push/deletion, and required checks (`lint`, `build`, `compose`, `kubernetes`, `dco`), with admin bypass restricted to PRs and review requirements set as intended.
5. Set the repository homepage once live:

   ```sh
   HOMEPAGE=https://george.tsiokos.com/posts/2026/12/unbound-redis-dns-cache/ scripts/configure-github.sh
   ```

6. Run [`macOS/test.sh`](macOS/test.sh) locally on a Mac after `./up.sh` (GitHub macOS runners lack nested virtualization for `container`).
7. Re-enable scheduled workflows in the Actions tab (or push a commit) if Monday releases or OpenSSF Scorecard pause after 60 days of inactivity.
