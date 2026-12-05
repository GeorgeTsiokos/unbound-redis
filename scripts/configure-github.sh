#!/usr/bin/env bash
# Idempotent GitHub repository setup for unbound-redis, using `gh` and the
# maintainer's own authentication.
#
# Usage:
#   scripts/configure-github.sh [--dry-run]
#
# Environment:
#   REPO=owner/name     target repository (default GeorgeTsiokos/unbound-redis)
#   HOMEPAGE=url        set the homepage only when given
#   CF_GATEWAY_ID=...   if set, stored as an Actions secret
#   GH=path             gh binary (default: gh)
#
# --dry-run prints every API call (method, path, JSON body) without sending it.
set -euo pipefail

REPO="${REPO:-GeorgeTsiokos/unbound-redis}"
GH="${GH:-gh}"
HOMEPAGE="${HOMEPAGE:-}"
DRY_RUN=0

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    -h | --help)
      sed -n '2,15p' "$0"
      exit 0
      ;;
    *)
      echo "unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WARNINGS=0

if [ -n "${CF_GATEWAY_ID:-}" ]; then
  if [ "$CF_GATEWAY_ID" = "your-location-id" ]; then
    echo "error: CF_GATEWAY_ID cannot be the placeholder 'your-location-id'" >&2
    exit 1
  fi
  if ! [[ "$CF_GATEWAY_ID" =~ ^[A-Za-z0-9-]+$ ]]; then
    echo "error: CF_GATEWAY_ID may only contain letters, digits and hyphens" >&2
    exit 1
  fi
fi
if [ -n "$HOMEPAGE" ] && ! [[ "$HOMEPAGE" =~ ^https?://[^\"\\[:space:]]+$ ]]; then
  echo "error: HOMEPAGE must be an http(s) URL without quotes, backslashes or whitespace" >&2
  exit 1
fi

section() { printf '\n=== %s ===\n' "$1"; }
warn() {
  WARNINGS=$((WARNINGS + 1))
  printf 'WARNING: %s\n' "$1" >&2
}

# api METHOD PATH [JSON_BODY]
# Returns the status of gh; callers decide whether failure is fatal.
api() {
  local method="$1" path="$2" body="${3:-}"
  if [ "$DRY_RUN" = 1 ]; then
    printf '%s %s\n' "$method" "$path"
    if [ -n "$body" ]; then
      printf '  %s\n' "$body"
    fi
    return 0
  fi
  if [ -n "$body" ]; then
    printf '%s' "$body" | "$GH" api --method "$method" "$path" --input - >/dev/null
  else
    "$GH" api --method "$method" "$path" >/dev/null
  fi
}

# api_soft LABEL METHOD PATH [BODY]: failure becomes a warning.
api_soft() {
  local label="$1"
  shift
  if ! api "$@"; then
    warn "$label failed (continuing)"
    return 1
  fi
}

# --------------------------------------------------------------------------
section "Target"
echo "repository: $REPO"
if [ "$DRY_RUN" = 1 ]; then
  echo "mode: dry run (no requests are sent)"
else
  echo "mode: live"
fi

# --------------------------------------------------------------------------
section "1. Metadata"
DESCRIPTION="Highly available DNS for Cloudflare Zero Trust: Unbound with a Redis cache, for Docker Compose, Kubernetes and macOS"
if [ -n "$HOMEPAGE" ]; then
  api PATCH "repos/$REPO" "{\"description\":\"$DESCRIPTION\",\"homepage\":\"$HOMEPAGE\"}"
else
  echo "HOMEPAGE not set; leaving the homepage unchanged"
  api PATCH "repos/$REPO" "{\"description\":\"$DESCRIPTION\"}"
fi
api PUT "repos/$REPO/topics" \
  '{"names":["unbound","redis","dns","cloudflare-zero-trust","dns-over-tls","kubernetes","docker-compose","high-availability","macos"]}'

# --------------------------------------------------------------------------
section "2. Features and merge settings"
api PATCH "repos/$REPO" \
  '{"has_issues":true,"has_discussions":true,"has_wiki":false,"has_projects":false,"allow_squash_merge":true,"allow_merge_commit":false,"allow_rebase_merge":false,"squash_merge_commit_title":"PR_TITLE","squash_merge_commit_message":"COMMIT_MESSAGES","delete_branch_on_merge":true,"allow_auto_merge":false,"allow_update_branch":true}'

# --------------------------------------------------------------------------
section "3. Security"
api_soft "vulnerability alerts" PUT "repos/$REPO/vulnerability-alerts" || true
api_soft "Dependabot security updates" PUT "repos/$REPO/automated-security-fixes" || true
api_soft "private vulnerability reporting" PUT "repos/$REPO/private-vulnerability-reporting" || true
for feature in secret_scanning secret_scanning_push_protection secret_scanning_non_provider_patterns; do
  api_soft "$feature" PATCH "repos/$REPO" \
    "{\"security_and_analysis\":{\"$feature\":{\"status\":\"enabled\"}}}" || true
done

# --------------------------------------------------------------------------
section "4. Actions policy"

# Every third-party `uses:` in the workflows, as an allowlist pattern.
# Local (./) and docker:// references are skipped; actions/* is GitHub-owned.
raw_patterns="$(
  cat "$ROOT"/.github/workflows/*.yml |
    sed -n 's/^[[:space:]-]*uses:[[:space:]]*\([^[:space:]#]*\).*/\1/p' |
    grep -Ev '^(\./|docker://|actions/)' |
    sed -E 's/@.*$//' |
    awk -F/ '{ if (NF > 2) print $1 "/" $2 "/*"; else print $0 "@*" }' |
    sort -u
)"
PATTERNS=()
while IFS= read -r pattern; do
  [ -n "$pattern" ] && PATTERNS+=("$pattern")
done <<< "$raw_patterns"

if [ "${#PATTERNS[@]}" -eq 0 ]; then
  echo "error: no third-party actions found in .github/workflows; refusing to apply an empty patterns_allowed allowlist" >&2
  exit 1
fi
echo "patterns_allowed derived from .github/workflows/*.yml:"
printf '  %s\n' "${PATTERNS[@]}"

PATTERNS_JSON=""
for p in "${PATTERNS[@]}"; do
  PATTERNS_JSON="${PATTERNS_JSON:+$PATTERNS_JSON,}\"$p\""
done

if [ "$DRY_RUN" = 1 ]; then
  api PUT "repos/$REPO/actions/permissions" \
    '{"enabled":true,"allowed_actions":"selected","sha_pinning_required":true}'
else
  perm_err=""
  if ! perm_err="$(printf '%s' '{"enabled":true,"allowed_actions":"selected","sha_pinning_required":true}' \
    | "$GH" api --method PUT "repos/$REPO/actions/permissions" --input - 2>&1 >/dev/null)"; then
    if grep -q '422' <<< "$perm_err" && grep -qi 'sha_pinning_required' <<< "$perm_err"; then
      warn "sha_pinning_required rejected (HTTP 422); retrying without it"
      api PUT "repos/$REPO/actions/permissions" \
        '{"enabled":true,"allowed_actions":"selected"}'
    else
      echo "error: PUT repos/$REPO/actions/permissions failed: $perm_err" >&2
      exit 1
    fi
  fi
fi
api PUT "repos/$REPO/actions/permissions/selected-actions" \
  "{\"github_owned_allowed\":true,\"verified_allowed\":false,\"patterns_allowed\":[$PATTERNS_JSON]}"
api PUT "repos/$REPO/actions/permissions/workflow" \
  '{"default_workflow_permissions":"read","can_approve_pull_request_reviews":false}'
api_soft "fork PR contributor approval" PUT "repos/$REPO/actions/permissions/fork-pr-contributor-approval" \
  '{"approval_policy":"all_external_contributors"}' || true

# --------------------------------------------------------------------------
section "5. Release environment (restricted to main)"
api PUT "repos/$REPO/environments/release" \
  '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
if [ "$DRY_RUN" = 1 ]; then
  echo "(dry run: would ensure branch policy {\"name\":\"main\",\"type\":\"branch\"} on repos/$REPO/environments/release/deployment-branch-policies)"
else
  has_main_policy="$("$GH" api "repos/$REPO/environments/release/deployment-branch-policies" \
    --jq '.branch_policies[]? | select(.name == "main" and .type == "branch") | .id' | head -n 1)"
  if [ -z "$has_main_policy" ]; then
    api POST "repos/$REPO/environments/release/deployment-branch-policies" \
      '{"name":"main","type":"branch"}'
  fi
fi

# --------------------------------------------------------------------------
section "6. Ruleset on the default branch"
# Admin (RepositoryRole 5) may bypass only through a pull request, so direct
# pushes stay blocked. Required contexts are job names; 15368 is GitHub Actions.
RULESET='{
  "name": "main",
  "target": "branch",
  "enforcement": "active",
  "conditions": {"ref_name": {"include": ["~DEFAULT_BRANCH"], "exclude": []}},
  "bypass_actors": [{"actor_id": 5, "actor_type": "RepositoryRole", "bypass_mode": "pull_request"}],
  "rules": [
    {"type": "deletion"},
    {"type": "non_fast_forward"},
    {"type": "required_linear_history"},
    {"type": "pull_request", "parameters": {
      "required_approving_review_count": 0,
      "dismiss_stale_reviews_on_push": true,
      "require_code_owner_review": false,
      "require_last_push_approval": false,
      "required_review_thread_resolution": true,
      "allowed_merge_methods": ["squash"]
    }},
    {"type": "required_status_checks", "parameters": {
      "strict_required_status_checks_policy": false,
      "required_status_checks": [
        {"context": "lint", "integration_id": 15368},
        {"context": "build", "integration_id": 15368},
        {"context": "compose", "integration_id": 15368},
        {"context": "kubernetes", "integration_id": 15368},
        {"context": "dco", "integration_id": 15368}
      ]
    }}
  ]
}'
RULESET="$(printf '%s' "$RULESET" | tr -s '[:space:]' ' ')"

EXISTING_ID=""
if [ "$DRY_RUN" = 1 ]; then
  echo "(dry run: not querying existing rulesets; would PUT if one named \"main\" exists, else POST)"
else
  # A 404 or empty list on a fresh repository simply means no ruleset yet.
  EXISTING_ID="$("$GH" api "repos/$REPO/rulesets" \
    --jq '.[] | select(.name == "main") | .id' 2>/dev/null | head -n 1 || true)"
fi
if [ -n "$EXISTING_ID" ]; then
  echo "updating existing ruleset $EXISTING_ID"
  api PUT "repos/$REPO/rulesets/$EXISTING_ID" "$RULESET"
else
  api POST "repos/$REPO/rulesets" "$RULESET"
fi

# --------------------------------------------------------------------------
section "7. Secrets"
if [ -n "${CF_GATEWAY_ID:-}" ]; then
  if [ "$DRY_RUN" = 1 ]; then
    echo "gh secret set CF_GATEWAY_ID --app actions --repo $REPO: would set (value hidden)"
  else
    printf '%s' "$CF_GATEWAY_ID" | "$GH" secret set CF_GATEWAY_ID --app actions --repo "$REPO"
  fi
else
  echo "CF_GATEWAY_ID is not set in the environment. Re-run with it exported to store it"
  echo "as an Actions secret (it is read from stdin and never printed)."
fi

# --------------------------------------------------------------------------
section "Manual steps remaining"
cat <<EOF
1. Install the Renovate GitHub App on this repository only, after the
   initial-stack PR merges.
2. After the first release, open the GHCR package settings, set visibility to
   Public and link the package to the repository. There is no API for this.
3. Confirm no unlinked ghcr.io/georgetsiokos/unbound-redis package existed
   before the first release.
4. Scheduled workflows pause after 60 days without repository activity.
5. Set the homepage once the blog post is live:
   HOMEPAGE=<url> scripts/configure-github.sh
EOF

if [ "$WARNINGS" -gt 0 ]; then
  printf '\nFailed: %d security/configuration step(s) did not apply.\n' "$WARNINGS" >&2
  exit 1
fi
