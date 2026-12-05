#!/usr/bin/env bash
# deploy.sh — push the Traderton runtime to the VM and run the on-host
# deploy. Runs from your laptop; the on-VM deploy-on-host.sh does the actual
# compose lifecycle. Mirrors the Herobids local → remote deploy convention.
#
# Usage:
#   deploy.sh [--env <staging|production>] [--env-file <path>] \
#             [--backend-env-file <path>] [--ssh-key <path>] \
#             [--release-sha <40-character SHA>]
# Example
#   infra/hetzner/scripts/deploy.sh --env staging
#
# The VM public IP is resolved from `terraform output public_ip` (the
# <env> workspace). `.env.<env>` and the backup env file are copied from --env-file /
# their default paths (local `.env.backup.<env>` is uploaded as `.env.backup`;
# plain local `.env.backup` is a deprecated, warned fallback for staging only; production
# never falls back); the directory of runtime files is copied from
# infra/hetzner/, excluding anything with secrets or Terraform state.
#
# When `.env.backup.<env>` does not exist (and no staging fallback applies), it is
# generated (mode 600) from the Terraform outputs plan-apply.sh created: the S3
# backup bucket's URI, region and the backup-only IAM key. An existing file always
# wins and is never overwritten. Empty outputs (bucket disabled / not applied yet)
# fail with instructions.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}/.."
source "${SCRIPT_DIR}/_ssh_opts.sh"

# Make failure unmistakable: on any non-zero exit, print an explicit banner
# naming the failing line so a half-finished deploy is never mistaken for a
# success. The success banner at the end clears the trap.
trap 'echo "==> Deploy FAILED (exit $? at line $LINENO) — ${TRADERTON_ENV} may be in a partial state; re-run after fixing" >&2' ERR

BACKEND_ENV_FILE="${BACKEND_ENV_FILE:-${PWD}/.env.terraform}"
RELEASE_SHA=""
ENV_FILE_OVERRIDE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env)
      TRADERTON_ENV="${2:-}"; [[ -n "$TRADERTON_ENV" ]] || { echo 'ERROR: --env requires a value' >&2; exit 2; }
      case "$TRADERTON_ENV" in
        staging|production) ;;
        *) echo "ERROR: Unknown TRADERTON_ENV=${TRADERTON_ENV}. Must be staging or production." >&2; exit 1;;
      esac
      export TRADERTON_ENV
      resolve_ssh_key
      shift 2;;
    --env-file)
      ENV_FILE_OVERRIDE="${2:-}"; [[ -n "$ENV_FILE_OVERRIDE" ]] || { echo 'ERROR: --env-file requires a path' >&2; exit 2; }; shift 2;;
    --backend-env-file)
      BACKEND_ENV_FILE="${2:-}"; [[ -n "$BACKEND_ENV_FILE" ]] || { echo 'ERROR: --backend-env-file requires a path' >&2; exit 2; }; shift 2;;
    --ssh-key)
      TRADERTON_SSH_KEY="${2:-}"; [[ -n "$TRADERTON_SSH_KEY" ]] || { echo 'ERROR: --ssh-key requires a path' >&2; exit 2; }; shift 2;;
    --release-sha)
      RELEASE_SHA="${2:-}"; [[ -n "$RELEASE_SHA" ]] || { echo 'ERROR: --release-sha requires a value' >&2; exit 2; }; shift 2;;
    *)
      echo "ERROR: Unknown option: $1" >&2; exit 2;;
  esac
done

# ENV_FILE depends on TRADERTON_ENV, which --env (above) or _ssh_opts.sh's
# default may set — resolve it only now that argument parsing is complete.
ENV_FILE="${ENV_FILE_OVERRIDE:-${PWD}/.env.${TRADERTON_ENV}}"
# Per-env backup file only: a single shared .env.backup can silently point one
# env's backups at the other env's S3 prefix. Production never falls
# back; staging keeps the shared file as a loudly-warned deprecated fallback
# (the on-host deploy still requires its BACKUP_S3_URI to end in /<env>).
BACKUP_ENV_FILE="${PWD}/.env.backup.${TRADERTON_ENV}"
if [[ ! -f "$BACKUP_ENV_FILE" ]]; then
  # Production never falls back to the shared .env.backup: its file is generated
  # from Terraform below (or the deploy fails), so it can never reuse another
  # env's prefix.
  if [[ "$TRADERTON_ENV" != production && -f "${PWD}/.env.backup" ]]; then
    echo "WARNING: DEPRECATED: ${BACKUP_ENV_FILE} not found; falling back to the shared .env.backup. Its BACKUP_S3_URI must end in /${TRADERTON_ENV}. Rename it to .env.backup.${TRADERTON_ENV}." >&2
    BACKUP_ENV_FILE="${PWD}/.env.backup"
  fi
fi
for t in terraform scp ssh; do
  command -v "$t" >/dev/null 2>&1 || { echo "ERROR: $t is required." >&2; exit 1; }
done
if [[ -f "$BACKEND_ENV_FILE" ]]; then
  set -a; source "$BACKEND_ENV_FILE"; set +a
fi

# generate_backup_env_file <path> — writes .env.backup.<env> from the Terraform
# outputs (read-only terraform_output: per-env data dir, never creates a
# workspace). Secret values are only held in variables and written to the 0600
# file; they are never echoed, and terraform's stderr is shown only for the
# non-secret URI lookup. Every value is validated before it goes into a file that
# is later sourced by a shell.
generate_backup_env_file() {
  local file=$1 err uri key_id secret region tmp
  err="$(mktemp)"
  if ! uri="$(terraform_output -raw backup_s3_uri 2>"$err")"; then
    cat "$err" >&2; rm -f "$err"
    echo "ERROR: could not read the backup outputs for ${TRADERTON_ENV}." >&2
    echo "       Run 'bash plan-apply.sh --env ${TRADERTON_ENV}' first, or create ${file} by hand from .env.backup.environment.example." >&2
    return 1
  fi
  rm -f "$err"
  key_id="$(terraform_output -raw backup_access_key_id 2>/dev/null)" || key_id=""
  secret="$(terraform_output -raw backup_secret_access_key 2>/dev/null)" || secret=""
  region="$(terraform_output -raw backup_aws_region 2>/dev/null)" || region=""
  if [[ -z "$uri" || -z "$key_id" || -z "$secret" || -z "$region" ]]; then
    echo "ERROR: Terraform has no backup bucket outputs for ${TRADERTON_ENV} (backup_bucket_enabled = false, or not applied yet)." >&2
    echo "       Run 'bash plan-apply.sh --env ${TRADERTON_ENV}' to create the bucket, or create ${file} by hand from .env.backup.environment.example." >&2
    return 1
  fi
  source "${PWD}/backup-env.sh"
  assert_backup_uri_for_env "$TRADERTON_ENV" "$uri" || { echo "ERROR: the Terraform backup_s3_uri output is not valid for ${TRADERTON_ENV}." >&2; return 1; }
  [[ "$uri" =~ ^s3://[a-z0-9.-]+/[A-Za-z0-9._/-]+$ \
    && "$key_id" =~ ^[A-Z0-9]{16,128}$ \
    && "$secret" =~ ^[A-Za-z0-9/+=]{20,128}$ \
    && "$region" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] || {
    echo "ERROR: a Terraform backup output has an unexpected format (nothing written to ${file}; values are not shown)." >&2
    return 1
  }
  tmp="$(umask 077; mktemp "${file}.XXXXXX")"
  # Secret-bearing temp file: remove it on any exit or interrupt before the mv.
  trap 'rm -f "$tmp"' EXIT
  trap 'rm -f "$tmp"; exit 130' INT TERM
  {
    printf '# Generated by scripts/deploy.sh from the Terraform outputs of the %s environment. Contains secrets; never commit.\n' "$TRADERTON_ENV"
    printf '# S3 prefix for this env backups (Terraform: backup_s3_uri); must end in /<env>.\nBACKUP_S3_URI=%s\n' "$uri"
    printf '# Backup-only IAM access key (Terraform: backup_access_key_id); no delete permission.\nAWS_ACCESS_KEY_ID=%s\n' "$key_id"
    printf '# Secret key for the backup-only IAM user (Terraform: backup_secret_access_key).\nAWS_SECRET_ACCESS_KEY=%s\n' "$secret"
    printf '# AWS region of the backup bucket (Terraform: backup_aws_region).\nAWS_DEFAULT_REGION=%s\n' "$region"
    cat <<'ALERTS'
# Optional pinned AWS CLI docker image used for uploads; defaults to amazon/aws-cli:2.32.29.
BACKUP_AWS_CLI_IMAGE=
# SMTP relay hostname for alert email; see herobids send-alert.sh/alert-common.sh.
ALERT_SMTP_HOST=
# SMTP relay port; default 587.
ALERT_SMTP_PORT=587
# Optional SMTP auth user (must pair with ALERT_SMTP_PASS).
ALERT_SMTP_USER=
# Optional SMTP auth password.
ALERT_SMTP_PASS=
# From address for alert email; default traderton-<env>@localhost.
ALERT_FROM=
# To address for alert email; required for failure and stale-backup alerts (without it alerts only reach syslog).
ALERT_TO=
ALERTS
  } > "$tmp"
  chmod 600 "$tmp"
  # mv -n keeps a file that appeared in the meantime; our temp copy is then dropped.
  mv -n "$tmp" "$file"
  rm -f "$tmp"
  trap - EXIT INT TERM
  echo "==> Generated $(basename "$file") (mode 600) from Terraform outputs; add ALERT_* values if you want email alerts."
}
if [[ ! -f "$BACKUP_ENV_FILE" ]]; then
  generate_backup_env_file "$BACKUP_ENV_FILE"
fi

# When no explicit --release-sha is given, resolve the pushed HEAD and wait for
# the matching GitHub "Build and Push" run to complete, then use its SHA. This
# makes the deploy fully automated: push → deploy.sh blocks until the image is
# built/pushed, then proceeds. An explicit --release-sha still short-circuits
# the CI gate (e.g. a re-deploy of an already-built commit).
if [[ -z "$RELEASE_SHA" ]]; then
  echo "==> No --release-sha given; waiting for CI build-and-push of origin/main..."
  RELEASE_SHA="$(bash "${SCRIPT_DIR}/wait-for-build.sh" | tail -n1)"
fi

[[ "$RELEASE_SHA" =~ ^[0-9a-f]{40}$ ]] || { echo 'ERROR: could not resolve a release SHA (pass --release-sha <commit> explicitly)' >&2; exit 2; }

# Resolve the VM public IP and SSH key from the shared helpers.
resolve_ssh_key
IP=$(terraform_output -raw public_ip)
[[ "$IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "ERROR: could not resolve public_ip (got '$IP')" >&2; exit 1; }

# The runtime files that must live in /opt/traderton/<env> — explicit list,
# never a blanket copy, so secrets and Terraform state are never uploaded.
RUNTIME_FILES=(
  "Caddyfile.${TRADERTON_ENV}" compose.yaml deploy-on-host.sh
  mount-data.sh backup-env.sh backup.sh backup-job.sh backup-alert.sh backup-health.sh check-backup-success.sh
  docker-data.conf
  traderton-data.service traderton-backup.service traderton-backup-alert.service
  traderton-backup.timer traderton-backup-health.service traderton-backup-health.timer
)
[[ -f "$ENV_FILE" ]] || { echo "ERROR: $ENV_FILE not found (create from .env.environment.example)" >&2; exit 1; }
[[ -f "$BACKUP_ENV_FILE" ]] || { echo "ERROR: backup env file not found (create .env.backup.${TRADERTON_ENV} from .env.backup.environment.example)" >&2; exit 1; }

scp_args=(${SSH_OPTS})
REMOTE="root@${IP}:/opt/traderton/${TRADERTON_ENV}/"
echo "==> Uploading runtime files to ${REMOTE}"
scp "${scp_args[@]}" "${RUNTIME_FILES[@]/#/$PWD/}" "${REMOTE}"

echo "==> Uploading .env.${TRADERTON_ENV} (mode 600) to root@${IP}:/opt/traderton/${TRADERTON_ENV}/.env.${TRADERTON_ENV}"
scp "${scp_args[@]}" "$ENV_FILE" "root@${IP}:/opt/traderton/${TRADERTON_ENV}/.env.${TRADERTON_ENV}"
echo "==> Uploading $(basename "$BACKUP_ENV_FILE") as .env.backup (mode 600)"
scp "${scp_args[@]}" "$BACKUP_ENV_FILE" "root@${IP}:/opt/traderton/${TRADERTON_ENV}/.env.backup"

echo "==> Running on-host deploy (--confirm-${TRADERTON_ENV} ${RELEASE_SHA})"
ssh "${scp_args[@]}" "root@${IP}" \
  "cd /opt/traderton/${TRADERTON_ENV} && chmod 600 .env.${TRADERTON_ENV} .env.backup && ./deploy-on-host.sh --confirm-${TRADERTON_ENV} ${RELEASE_SHA}"

# Reached only when the SSH on-host deploy exited 0 (set -e aborts otherwise).
trap - ERR
echo "==> Deploy succeeded: ${TRADERTON_ENV} is running release ${RELEASE_SHA} at https://${IP}"