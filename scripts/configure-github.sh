#!/usr/bin/env bash
# Idempotent GitHub repository setup for unbound-redis, using `gh` and the
# maintainer's own authentication.
#
# Usage:
#   scripts/configure-github.sh [--allowlist-only] [--dry-run]
#
# Environment:
#   REPO=owner/name     target repository (default GeorgeTsiokos/unbound-redis)
#   HOMEPAGE=url        repository homepage (default: https://george.tsiokos.com/unbound-redis/; set HOMEPAGE= to leave unchanged)
#   GH=path             gh binary (default: gh)
#
# --dry-run prints every API call (method, path, JSON body) without sending it.
# --allowlist-only only adds this checkout's third-party actions to the live
# Actions allowlist. It removes nothing and changes no other setting, so it is
# safe to run from a feature branch.
set -euo pipefail

REPO="${REPO:-GeorgeTsiokos/unbound-redis}"
GH="${GH:-gh}"
HOMEPAGE="${HOMEPAGE-https://george.tsiokos.com/unbound-redis/}"
DRY_RUN=0
ALLOWLIST_ONLY=0

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --allowlist-only) ALLOWLIST_ONLY=1 ;;
    -h | --help)
      sed -n '2,16p' "$0"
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

# Every third-party `uses:` in the workflows, as an allowlist pattern.
# Local (./) and docker:// references are skipped; actions/* is GitHub-owned.
derive_patterns() {
  cat "$ROOT"/.github/workflows/*.yml |
    sed -n 's/^[[:space:]-]*uses:[[:space:]]*\([^[:space:]#]*\).*/\1/p' |
    grep -Ev '^(\./|docker://|actions/)' |
    sed -E 's/@.*$//' |
    awk -F/ '{ if (NF > 2) print $1 "/" $2 "/*"; else print $0 "@*" }' |
    sort -u
}

# put_allowlist PATTERNS (one per line)
put_allowlist() {
  local json="" p
  while IFS= read -r p; do
    [ -n "$p" ] && json="${json:+$json,}\"$p\""
  done <<< "$1"
  api PUT "repos/$REPO/actions/permissions/selected-actions" \
    "{\"github_owned_allowed\":true,\"verified_allowed\":false,\"patterns_allowed\":[$json]}"
}

# --------------------------------------------------------------------------
section "Target"
echo "repository: $REPO"
if [ "$DRY_RUN" = 1 ]; then
  echo "mode: dry run (no requests are sent)"
else
  echo "mode: live"
fi

patterns="$(derive_patterns || true)"
if [ -z "$patterns" ]; then
  echo "error: no third-party actions found in .github/workflows; refusing to apply an empty patterns_allowed allowlist" >&2
  exit 1
fi

if [ "$ALLOWLIST_ONLY" = 1 ]; then
  section "Actions allowlist (additions only)"
  if [ "$DRY_RUN" = 1 ]; then
    echo "(dry run: a live run also keeps every pattern already allowed)"
  else
    live="$("$GH" api "repos/$REPO/actions/permissions/selected-actions" \
      --jq '.patterns_allowed[]?')"
    added="$(comm -13 <(printf '%s\n' "$live" | sort -u) <(printf '%s\n' "$patterns" | sort -u))"
    if [ -z "$added" ]; then
      echo "every action in .github/workflows is already allowed; nothing to change"
      exit 0
    fi
    echo "adding:"
    printf '%s\n' "$added" | sed 's/^/  /'
    patterns="$(printf '%s\n%s\n' "$live" "$patterns" | sort -u)"
  fi
  put_allowlist "$patterns"
  exit 0
fi

# --------------------------------------------------------------------------
section "1. Metadata"
DESCRIPTION="Highly available DNS: Unbound with a shared Redis cache, stale-serving, and DoT upstream forwarding for Docker Compose, Kubernetes, and macOS"
if [ -n "$HOMEPAGE" ]; then
  api PATCH "repos/$REPO" "{\"description\":\"$DESCRIPTION\",\"homepage\":\"$HOMEPAGE\"}"
else
  echo "HOMEPAGE is empty; leaving the homepage unchanged"
  api PATCH "repos/$REPO" "{\"description\":\"$DESCRIPTION\"}"
fi
api PUT "repos/$REPO/topics" \
  '{"names":["unbound","redis","dns","cloudflare-zero-trust","dns-over-tls","kubernetes","docker-compose","high-availability","macos"]}'

# --------------------------------------------------------------------------
section "2. Features and merge settings"
api PATCH "repos/$REPO" \
  '{"has_issues":true,"has_discussions":true,"has_wiki":false,"has_projects":false,"allow_squash_merge":true,"allow_merge_commit":false,"allow_rebase_merge":false,"squash_merge_commit_title":"PR_TITLE","squash_merge_commit_message":"COMMIT_MESSAGES","delete_branch_on_merge":true,"allow_auto_merge":true,"allow_update_branch":true}'

# --------------------------------------------------------------------------
section "3. Security"
# Enables GitHub vulnerability alerts read by Renovate's vulnerabilityAlerts manager.
api_soft "vulnerability alerts" PUT "repos/$REPO/vulnerability-alerts" || true
api_soft "private vulnerability reporting" PUT "repos/$REPO/private-vulnerability-reporting" || true
for feature in secret_scanning secret_scanning_push_protection secret_scanning_non_provider_patterns; do
  api_soft "$feature" PATCH "repos/$REPO" \
    "{\"security_and_analysis\":{\"$feature\":{\"status\":\"enabled\"}}}" || true
done
# .github/workflows/codeql.yml fails while CodeQL default setup is enabled.
if [ "$DRY_RUN" = 1 ]; then
  echo "(dry run: would PATCH repos/$REPO/code-scanning/default-setup to not-configured if it is configured)"
elif ! setup_state="$("$GH" api "repos/$REPO/code-scanning/default-setup" --jq .state)"; then
  warn "reading CodeQL default setup failed (continuing)"
elif [ "$setup_state" = "configured" ]; then
  api_soft "disabling CodeQL default setup" PATCH "repos/$REPO/code-scanning/default-setup" \
    '{"state":"not-configured"}' || true
fi

# --------------------------------------------------------------------------
section "4. Actions policy"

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
echo "patterns_allowed derived from .github/workflows/*.yml:"
printf '%s\n' "$patterns" | sed 's/^/  /'
put_allowlist "$patterns"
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
    --jq '[.branch_policies[]? | select(.name == "main" and .type == "branch") | .id][0] // empty')"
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
    {"type": "required_signatures"},
    {"type": "pull_request", "parameters": {
      "required_approving_review_count": 1,
      "dismiss_stale_reviews_on_push": true,
      "require_code_owner_review": true,
      "require_last_push_approval": true,
      "required_review_thread_resolution": true,
      "require_extra_approval_for_unattributed_changes": true,
      "allowed_merge_methods": ["squash"]
    }},
    {"type": "required_status_checks", "parameters": {
      "strict_required_status_checks_policy": true,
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
    --jq '[.[] | select(.name == "main") | .id][0] // empty' 2>/dev/null || true)"
fi
if [ -n "$EXISTING_ID" ]; then
  echo "updating existing ruleset $EXISTING_ID"
  api PUT "repos/$REPO/rulesets/$EXISTING_ID" "$RULESET"
else
  api POST "repos/$REPO/rulesets" "$RULESET"
fi

# --------------------------------------------------------------------------
section "Manual steps remaining"
cat <<EOF
1. Install the Renovate GitHub App at https://github.com/apps/renovate
   (Only select repositories -> unbound-redis) and verify runs at
   https://developer.mend.io/ (see MAINTAINER.md).
2. After the first release, confirm BOTH GHCR packages (unbound-redis and
   unbound-redis-signatures) are Public and verify with an anonymous docker pull +
   cosign verify + gh attestation verify (see MAINTAINER.md).
3. Scheduled workflows pause after 60 days without repository activity.
4. In About (gear icon), uncheck Releases (releases publish to GHCR Packages).
EOF

if [ "$WARNINGS" -gt 0 ]; then
  printf '\nFailed: %d security/configuration step(s) did not apply.\n' "$WARNINGS" >&2
  exit 1
fi
