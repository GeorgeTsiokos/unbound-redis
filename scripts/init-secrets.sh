#!/usr/bin/env bash
# Generate or verify Redis ACL passwords, replication credentials, and Unbound secret-seed
# replacing the shipped change-me-* placeholders.
#
# Usage:
#   scripts/init-secrets.sh [--force | --check] compose [dir]
#   scripts/init-secrets.sh [--force | --check] kubernetes [dir]
#
# Options:
#   --check    Verify no change-me-* placeholders remain (including secret-seed) and passwords match
#   --force    Overwrite credentials even if no change-me-* placeholders remain (rotates secrets)
#   -h,--help  Show this help message
#
# Rotation side effects (--force):
#   - Rotating secret-seed orphans all existing cached keys in Redis (new hash prefix).
#   - On Kubernetes, changing secrets updates secretGenerator hashes and triggers a rolling
#     restart of Redis and Unbound; brief auth/replication errors can occur while old and new
#     credentials coexist during rollout.
#
# Inside a git clone, mark generated files skip-worktree so secrets are not committed:
#   git update-index --skip-worktree <files>
set -euo pipefail

usage() {
  sed -n '2,21p' "$0"
}

die() { echo "error: $*" >&2; exit 1; }

FORCE=0
CHECK=0
POSITIONAL=()
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    --check) CHECK=1 ;;
    -h | --help)
      usage
      exit 0
      ;;
    -*)
      die "unknown option: $arg"
      ;;
    *)
      POSITIONAL+=("$arg")
      ;;
  esac
done

if [ "$FORCE" -eq 1 ] && [ "$CHECK" -eq 1 ]; then
  die "cannot combine --check and --force"
fi

if [ "${#POSITIONAL[@]}" -lt 1 ] || [ "${#POSITIONAL[@]}" -gt 2 ]; then
  usage >&2
  exit 2
fi

TARGET="${POSITIONAL[0]}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

rand_hex() {
  local val=""
  if command -v openssl >/dev/null 2>&1; then
    val="$(openssl rand -hex 16)"
  else
    # Ignore SIGPIPE (141) from tr when head closes the pipe after 32 bytes.
    val="$(LC_ALL=C tr -dc 'a-f0-9' </dev/urandom | head -c 32 || true)"
  fi
  [[ "$val" =~ ^[0-9a-f]{32}$ ]] || die "failed to generate 32-char hex secret"
  printf '%s' "$val"
}

check_target_files() {
  local has_placeholder=0 f
  for f in "$@"; do
    [ -f "$f" ] || die "missing expected file: $f"
    if grep -q 'change-me-' "$f"; then
      has_placeholder=1
    fi
  done
  if [ "$FORCE" -ne 1 ] && [ "$has_placeholder" -eq 0 ]; then
    die "secrets appear to be initialized already (no change-me-* placeholders found); pass --force to rotate"
  fi
}

assert_no_placeholders() {
  local f
  for f in "$@"; do
    [ -f "$f" ] || die "missing expected file: $f"
    if grep -q 'change-me-' "$f"; then
      die "placeholder change-me-* value still present in $f"
    fi
  done
}

acl_pass() {
  awk -v u="$2" '$1 == "user" && $2 == u { for (i = 3; i <= NF; i++) if ($i ~ /^>/) { print substr($i, 2); exit } }' "$1"
}

conf_val() {
  sed -n -E "s/^[[:space:]]*${2}:[[:space:]]*\"?([^\"]*)\"?[[:space:]]*$/\1/p" "$1" | awk 'NR == 1 { print }'
}

kv_val() {
  awk -v k="$2" '$1 == k { print $2; exit }' "$1"
}

write_atomic() {
  local mode="$1" dest="$2" tmp
  tmp="$(mktemp "${dest}.tmp.XXXXXX")"
  cat > "$tmp"
  chmod "$mode" "$tmp"
  mv "$tmp" "$dest"
}

case "$TARGET" in
  compose | docker-compose)
    DIR="${POSITIONAL[1]:-$ROOT/docker-compose}"
    [ -d "$DIR" ] || die "directory not found: $DIR"
    ACL_FILE="$DIR/users.acl"
    CACHEDB_FILE="$DIR/cachedb-secret.conf"

    if [ "$CHECK" -eq 1 ]; then
      assert_no_placeholders "$ACL_FILE" "$CACHEDB_FILE"
      acl_default="$(acl_pass "$ACL_FILE" default)"
      acl_admin="$(acl_pass "$ACL_FILE" admin)"
      cfg_seed="$(conf_val "$CACHEDB_FILE" secret-seed)"
      cfg_pass="$(conf_val "$CACHEDB_FILE" redis-server-password)"
      [ -n "$acl_default" ] || die "missing default user password in $ACL_FILE"
      [ -n "$acl_admin" ] || die "missing admin user password in $ACL_FILE"
      [ -n "$cfg_seed" ] || die "missing secret-seed in $CACHEDB_FILE"
      [ "$acl_default" = "$cfg_pass" ] || die "default password in $ACL_FILE does not match redis-server-password in $CACHEDB_FILE"
      echo "ok: Compose secrets initialized and aligned ($ACL_FILE, $CACHEDB_FILE)"
      exit 0
    fi

    check_target_files "$ACL_FILE" "$CACHEDB_FILE"

    umask 077
    unbound_pass="$(rand_hex)"
    admin_pass="$(rand_hex)"
    secret_seed="$(rand_hex)"

    write_atomic 600 "$ACL_FILE" <<EOF
user default on >${unbound_pass} ~* -@all +get +set +setex +expire +select +ping
user admin on >${admin_pass} ~* &* +@all
EOF

    write_atomic 600 "$CACHEDB_FILE" <<EOF
cachedb:
    secret-seed: "${secret_seed}"
    redis-server-password: "${unbound_pass}"
EOF

    if [ "$(id -u)" -eq 0 ]; then
      chown 999:1000 "$ACL_FILE"
      chown 65532:65532 "$CACHEDB_FILE"
    fi

    echo "Updated Compose secrets (mode 0600):"
    echo "  $ACL_FILE"
    echo "  $CACHEDB_FILE"
    if [ "$(id -u)" -eq 0 ]; then
      echo "Set ownership to container UIDs (999:1000 for users.acl, 65532:65532 for cachedb-secret.conf)."
    else
      echo "Note: files are owned by $(id -un) with mode 0600."
      echo "On Linux Docker hosts, containers run as UID 999 (Redis) and UID 65532 (Unbound)"
      echo "and cannot read mode-0600 files owned by another user. Either run with sudo"
      echo "(sudo scripts/init-secrets.sh compose) or grant ownership to the container UIDs:"
      echo "  sudo chown 999:1000 \"$ACL_FILE\""
      echo "  sudo chown 65532:65532 \"$CACHEDB_FILE\""
    fi
    echo "If running from a git clone, prevent accidental commits of generated secrets:"
    echo "  git update-index --skip-worktree docker-compose/users.acl docker-compose/cachedb-secret.conf"
    ;;
  kubernetes | k8s)
    DIR="${POSITIONAL[1]:-$ROOT/kubernetes}"
    SECRETS_DIR="$DIR/secrets"
    [ -d "$SECRETS_DIR" ] || die "directory not found: $SECRETS_DIR"
    ACL_FILE="$SECRETS_DIR/users.acl"
    REPL_FILE="$SECRETS_DIR/replication.conf"
    ADMIN_FILE="$SECRETS_DIR/admin-password"
    CACHEDB_FILE="$SECRETS_DIR/cachedb.conf"

    if [ "$CHECK" -eq 1 ]; then
      assert_no_placeholders "$ACL_FILE" "$REPL_FILE" "$ADMIN_FILE" "$CACHEDB_FILE"
      acl_default="$(acl_pass "$ACL_FILE" default)"
      acl_repl="$(acl_pass "$ACL_FILE" repl)"
      acl_admin="$(acl_pass "$ACL_FILE" admin)"
      repl_user="$(kv_val "$REPL_FILE" masteruser)"
      repl_auth="$(kv_val "$REPL_FILE" masterauth)"
      admin_pw="$(tr -d '\r\n' < "$ADMIN_FILE")"
      cfg_seed="$(conf_val "$CACHEDB_FILE" secret-seed)"
      cfg_primary_pw="$(conf_val "$CACHEDB_FILE" redis-server-password)"
      cfg_replica_pw="$(conf_val "$CACHEDB_FILE" redis-replica-server-password)"
      [ -n "$acl_default" ] || die "missing default user password in $ACL_FILE"
      [ -n "$acl_repl" ] || die "missing repl user password in $ACL_FILE"
      [ -n "$acl_admin" ] || die "missing admin user password in $ACL_FILE"
      [ -n "$cfg_seed" ] || die "missing secret-seed in $CACHEDB_FILE"
      [ "$repl_user" = "repl" ] || die "masteruser in $REPL_FILE must be 'repl' (got '$repl_user')"
      [ "$acl_repl" = "$repl_auth" ] || die "repl password in $ACL_FILE does not match masterauth in $REPL_FILE"
      [ "$acl_admin" = "$admin_pw" ] || die "admin password in $ACL_FILE does not match $ADMIN_FILE"
      [ "$acl_default" = "$cfg_primary_pw" ] || die "default password in $ACL_FILE does not match redis-server-password in $CACHEDB_FILE"
      [ "$acl_default" = "$cfg_replica_pw" ] || die "default password in $ACL_FILE does not match redis-replica-server-password in $CACHEDB_FILE"
      echo "ok: Kubernetes secrets initialized and aligned ($SECRETS_DIR/*)"
      exit 0
    fi

    check_target_files "$ACL_FILE" "$REPL_FILE" "$ADMIN_FILE" "$CACHEDB_FILE"

    umask 077
    unbound_pass="$(rand_hex)"
    repl_pass="$(rand_hex)"
    admin_pass="$(rand_hex)"
    secret_seed="$(rand_hex)"

    write_atomic 600 "$ACL_FILE" <<EOF
user default on >${unbound_pass} ~* -@all +get +set +setex +expire +select +ping
user repl on >${repl_pass} -@all +psync +replconf +ping
user admin on >${admin_pass} ~* &* +@all
EOF

    write_atomic 600 "$REPL_FILE" <<EOF
masteruser repl
masterauth ${repl_pass}
EOF

    write_atomic 600 "$ADMIN_FILE" <<EOF
${admin_pass}
EOF

    write_atomic 600 "$CACHEDB_FILE" <<EOF
cachedb:
    secret-seed: "${secret_seed}"
    redis-server-password: "${unbound_pass}"
    redis-replica-server-password: "${unbound_pass}"
EOF

    echo "Updated Kubernetes secrets:"
    echo "  $ACL_FILE"
    echo "  $REPL_FILE"
    echo "  $ADMIN_FILE"
    echo "  $CACHEDB_FILE"
    echo "If running from a git clone, prevent accidental commits of generated secrets:"
    echo "  git update-index --skip-worktree kubernetes/secrets/users.acl kubernetes/secrets/replication.conf kubernetes/secrets/admin-password kubernetes/secrets/cachedb.conf"
    ;;
  *)
    die "unknown target '$TARGET' (expected 'compose' or 'kubernetes')"
    ;;
esac
