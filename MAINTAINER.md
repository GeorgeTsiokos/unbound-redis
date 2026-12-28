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

   This configures repository metadata, squash-only merges, security features, SHA-pinned Actions policy, fork PR contributor approval, the `main`-only `release` deployment environment, and the `main` ruleset. Run the full script only from an up-to-date `main`: it applies the ruleset and every other setting from the working tree.

   When a branch adds a third-party GitHub Action, run `scripts/configure-github.sh --allowlist-only` from that branch **before** opening the PR, so `patterns_allowed` includes it before PR CI executes. It only adds patterns and changes no other setting; the next full run removes unused ones.
2. Once [`renovate.json`](renovate.json) is on `main`, install the [Renovate GitHub App](https://github.com/apps/renovate) on this repository only (see [Renovate manual setup](#renovate-manual-setup) below). [Renovate](renovate.json) runs Unbound releases, published image digests, and security advisories immediately while keeping all other routine updates monthly.
3. Confirm the `main` ruleset enforces PRs, 1 approving review from [`CODEOWNERS`](.github/CODEOWNERS), last-push approval, stale review dismissal, up-to-date branches before merge, squash-only merges, linear history, signed commits, no force-push/deletion, and required checks (`lint`, `build`, `compose`, `kubernetes`, `dco`), with admin bypass restricted to PRs. Renovate and external PRs can be approved and merged without bypass, while PRs you authored need the PR bypass after CI passes. If a Renovate PR is behind `main`, use its rebase checkbox, and ask external authors to update their own branch, then approve. If you push to the branch or click **Update branch** yourself, your approval may not count and you may need the bypass.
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
4. **Weekly digest bumps:** Weekly rebuilds open a weekly `"Unbound image"` PR updating the published digest across the four deployment files. Each one needs a code-owner approval before it can merge. Optionally, once CI is trusted, enabling repository `allow_auto_merge` (and setting `"allow_auto_merge":true` in [`scripts/configure-github.sh`](scripts/configure-github.sh) so reruns do not reset it) and adding `"automerge": true` to the `"Unbound image"` `packageRule` in [`renovate.json`](renovate.json) will auto-merge each digest PR once it is approved and required checks pass.

## Governance and continuity

- **Governance model:** `unbound-redis` is currently a single-maintainer project owned by `@GeorgeTsiokos` (see [`.github/CODEOWNERS`](.github/CODEOWNERS)). All contributions follow the DCO-signed pull request workflow in [CONTRIBUTING.md](CONTRIBUTING.md), security reports use GitHub Private Vulnerability Reporting ([SECURITY.md](SECURITY.md)), and the [Apache-2.0](LICENSE) license permits anyone to fork and continue the project.
- **Operational continuity:** Designate a GitHub account successor under **GitHub Account Settings > Account > Successor settings** so repository administration can transfer if the maintainer is incapacitated. Releases, signing, and dependency updates are fully automated in GitHub Actions without local maintainer signing keys—using keyless OIDC `cosign`, native GitHub build provenance attestations, and the committed NLnet Labs G2 release key ([`keys/releases-g2.asc`](keys/releases-g2.asc))—and repository settings remain reproducible via [`scripts/configure-github.sh`](scripts/configure-github.sh).
- **OpenSSF Best Practices badge & Scorecard annotations:** Register `https://github.com/GeorgeTsiokos/unbound-redis` at [bestpractices.dev](https://www.bestpractices.dev/en) to track and maintain the Passing/Silver badge criteria (Passing clears the `CII-Best-Practices` code-scanning alert). After `2027-03-06` (90 days after repository creation), remove the temporary `maintained` annotation from [`.github/scorecard.yml`](.github/scorecard.yml) so Scorecard evaluates maintenance activity directly.
