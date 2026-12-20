# Maintainer setup

## First publish (new or forked repository)

Before the first release on a new or forked repository:

1. **Check for an existing GHCR package:** If `ghcr.io/<owner>/unbound-redis` already exists from an earlier repository, the new repository's `GITHUB_TOKEN` will not have write access to it. Either **delete the old package** (cleanest, and removes legacy tags) or **grant the new repository write access** under the package's **Actions access** settings.
2. **Sequence the initial push safely** (do not push to `main` while the empty repository is still private with Actions enabled, or the first push triggers `release.yml`, creates an unrestricted `release` environment, fails GitHub provenance attestation on private repos without artifact attestations, and fails Scorecard `publish_results: true`):
   1. Disable Actions on the empty repository.
   2. Push the squashed initial commit to `main`.
   3. Make the repository public.
   4. Run [`scripts/configure-github.sh`](scripts/configure-github.sh) (re-enables Actions with the SHA-pinned allowlist and restricts `release` to `main`; on a fork, pass `REPO=<owner>/<name>`):

      ```sh
      scripts/configure-github.sh
      ```

   5. Trigger the initial release:

      ```sh
      gh workflow run release.yml
      ```

3. **Verify package visibility after the first release:** Personal-account GHCR packages can default to private. Confirm **both** `unbound-redis` and `unbound-redis-signatures` are set to **Public** in package settings, then verify anonymously (logged out of `ghcr.io`; on a fork, replace `georgetsiokos`/`GeorgeTsiokos` with your owner name—the version tag below is illustrative):

   ```sh
   docker logout ghcr.io
   docker pull ghcr.io/georgetsiokos/unbound-redis:1.26.2

   COSIGN_REPOSITORY=ghcr.io/georgetsiokos/unbound-redis-signatures \
     cosign verify ghcr.io/georgetsiokos/unbound-redis:1.26.2 \
     --certificate-oidc-issuer https://token.actions.githubusercontent.com \
     --certificate-identity-regexp '^https://github\.com/GeorgeTsiokos/unbound-redis/\.github/workflows/release\.yml@refs/heads/main$'

   gh attestation verify oci://ghcr.io/georgetsiokos/unbound-redis:1.26.2 \
     --repo GeorgeTsiokos/unbound-redis
   ```

## Ongoing repository setup

For repository owners re-applying settings on an already-public repository, in order:

1. Run [`scripts/configure-github.sh`](scripts/configure-github.sh) (pass `--dry-run` first to inspect API calls; safe to rerun):

   ```sh
   scripts/configure-github.sh
   ```

   This configures repository metadata, squash-only merges, security features, SHA-pinned Actions policy, fork PR contributor approval, the `main`-only `release` deployment environment, and the `main` ruleset.
2. Once [`renovate.json`](renovate.json) is on `main`, install the [Renovate GitHub App](https://github.com/apps/renovate) on this repository only (see [Renovate manual setup](#renovate-manual-setup) below). [Renovate](renovate.json) runs Unbound releases, published image digests, and security advisories immediately while keeping all other routine updates monthly.
3. Confirm the `main` ruleset enforces PRs, squash-only merges, linear history, signed commits, no force-push/deletion, and required checks (`lint`, `build`, `compose`, `kubernetes`, `dco`), with admin bypass restricted to PRs and review requirements set as intended.
4. Repository homepage defaults to `https://george.tsiokos.com/unbound-redis/` (override via `HOMEPAGE=<url> scripts/configure-github.sh`, or pass `HOMEPAGE=` to leave it unchanged).
5. Run [`macOS/test.sh`](macOS/test.sh) locally on a Mac after `macOS/up.sh` (GitHub macOS runners lack nested virtualization for `container`).
6. Re-enable scheduled workflows in the Actions tab (or push a commit) if Monday releases or OpenSSF Scorecard pause after 60 days of inactivity.
7. Because floating tags (`latest`, `<major.minor>`, `<version>`) are pushed sequentially, a transient failure mid-loop can leave tags partially updated; rerunning the failed `publish` job (or dispatching `gh workflow run release.yml`) reconciles them.
8. In the repository homepage's **About** gear settings, uncheck **Releases** (container releases publish to **Packages**).

## Renovate manual setup

The Mend Renovate App installation and portal checks cannot be scripted via the GitHub API:

1. **Install the GitHub App:** Open [github.com/apps/renovate](https://github.com/apps/renovate), click **Install** (or **Configure**), choose **Only select repositories**, select `unbound-redis`, and click **Save**.
2. **Verify in the Mend Developer Portal:** Sign in at [developer.mend.io](https://developer.mend.io/) with GitHub, open `unbound-redis`, and confirm the repository is enabled and job runs succeed. Because [`renovate.json`](renovate.json) is already on `main`, Renovate skips the onboarding PR.
3. **Keep configuration in [`renovate.json`](renovate.json):** Do not add UI-side schedule, grouping, or alert overrides in the Mend portal—[`renovate.json`](renovate.json) is the single source of truth, and [`scripts/configure-github.sh`](scripts/configure-github.sh) enables GitHub Vulnerability Alerts (`PUT repos/$REPO/vulnerability-alerts`) read by `vulnerabilityAlerts`. Use [developer.mend.io](https://developer.mend.io/) only to inspect job logs or trigger a manual run outside the monthly schedule.
4. **Optional automerge for weekly digest bumps:** Weekly rebuilds open a weekly `"Unbound image"` PR updating the published digest across the four deployment files. Once CI is trusted, enabling repository `allow_auto_merge` (and setting `"allow_auto_merge":true` in [`scripts/configure-github.sh`](scripts/configure-github.sh) so reruns do not reset it) and adding `"automerge": true` to the `"Unbound image"` `packageRule` in [`renovate.json`](renovate.json) will auto-merge those digest PRs after required checks pass.
