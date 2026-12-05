#!/usr/bin/env bash
# destroy.sh — Terraform teardown for a Traderton Hetzner environment.
#
# Destroys everything tracked in the selected env's workspace: SSH key,
# firewall, server, data volume (Postgres + Redis) and the volume attachment.
# Inverse of plan-apply.sh. Mirrors the Herobids destroy.sh.
#
# DESTRUCTIVE AND IRREVERSIBLE: the data volume traderton-<env>-data is deleted
# permanently. DNS records and the S3 state are NOT touched; the (now empty)
# workspace and its state key are kept, so plan-apply.sh --env <env> recreates
# the environment.
#
# prevent_destroy: hcloud_volume.data and aws_s3_bucket.backups have
# `prevent_destroy = true` in main.tf. For the duration of the run a temporary
# override file (zz_destroy_override.tf) sets it to false on both; a trap
# removes it on exit. main.tf is never edited. A leftover override (SIGKILL/power loss) aborts the next run; plan-apply.sh
# refuses to run while it exists. Delete it by hand after checking.
#
# The destroy that runs is the exact plan that was previewed: `plan -destroy
# -out` (mode 600, under TF_DATA_DIR), checked (5 resources, volume
# traderton-<env>-data), then `apply <plan>`.
#
# Backup bucket: if the plan includes the S3 backup bucket (or any other resource
# beyond the 5 Hetzner ones), destroy.sh aborts and lists the actual addresses.
# It never destroys a backup bucket automatically: it may hold the only copies of
# the env's backups. Empty and remove it deliberately (or `terraform state rm`
# the aws_* backup resources to keep it), then re-run. Staging normally sets
# backup_bucket_enabled = false and so still sees exactly 5 resources.
# The plan file is removed on exit.
#
# Usage:
#   destroy.sh --env <staging|production> [--var-file <path>] [--backend-env-file <path>]
#              [--yes] [--i-understand-this-is-production]
#
# --env is REQUIRED (no default, on purpose). --yes skips the prompts and is
# allowed for staging only. Production needs --i-understand-this-is-production
# and always asks for confirmation.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

usage() {
  cat >&2 <<'EOF'
Usage: destroy.sh --env <staging|production> [--var-file <path>] [--backend-env-file <path>] [--yes] [--i-understand-this-is-production]

Destroys a Traderton environment (scoped to its Terraform workspace).

Options:
  --env <name>                        staging or production (REQUIRED, no default).
  --var-file <path>                   tfvars file (default: <env>.tfvars). Must have a top-level (column 0) environment = "<env>" line.
  --backend-env-file <path>           S3 backend env file (default: .env.terraform).
  --yes, --auto-approve               Skip prompts (staging only).
  --i-understand-this-is-production   Required to destroy production.

WARNING: the data volume (Postgres and Redis) is deleted permanently.
DNS records and the S3 state bucket/key are not modified.
EOF
}

ENVIRONMENT=""
VAR_FILE=""
BACKEND_ENV_FILE="${BACKEND_ENV_FILE:-.env.terraform}"
BACKEND_ENV_EXPLICIT=false
AUTO_APPROVE=false
PROD_ACK=false

# --help always works, wherever it appears.
for arg in "$@"; do
  if [[ "$arg" == "--help" || "$arg" == "-h" ]]; then usage; exit 0; fi
done

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env)
      ENVIRONMENT="${2:-}"
      [[ -n "$ENVIRONMENT" ]] || { echo 'ERROR: --env requires a value' >&2; exit 2; }
      shift 2 ;;
    --env=*) ENVIRONMENT="${1#--env=}"; shift ;;
    --var-file)
      VAR_FILE="${2:-}"
      [[ -n "$VAR_FILE" ]] || { echo 'ERROR: --var-file requires a path' >&2; exit 2; }
      shift 2 ;;
    --backend-env-file)
      BACKEND_ENV_FILE="${2:-}"
      BACKEND_ENV_EXPLICIT=true
      [[ -n "$BACKEND_ENV_FILE" ]] || { echo 'ERROR: --backend-env-file requires a path' >&2; exit 2; }
      shift 2 ;;
    --yes|--auto-approve) AUTO_APPROVE=true; shift ;;
    --i-understand-this-is-production) PROD_ACK=true; shift ;;
    *) echo "ERROR: Unknown option: $1" >&2; usage; exit 2 ;;
  esac
done

if [[ -z "$ENVIRONMENT" ]]; then
  echo 'ERROR: destroy requires an explicit --env staging|production (there is no default).' >&2
  exit 2
fi
[[ "$ENVIRONMENT" =~ ^(staging|production)$ ]] || {
  echo "ERROR: --env must be 'staging' or 'production', got '${ENVIRONMENT}'." >&2
  exit 2
}

if [[ "$ENVIRONMENT" == "production" ]]; then
  if [[ "$PROD_ACK" != "true" ]]; then
    printf '\033[1;31mERROR: Refusing to destroy PRODUCTION without --i-understand-this-is-production.\033[0m\n' >&2
    exit 1
  fi
  if [[ "$AUTO_APPROVE" == "true" ]]; then
    echo 'ERROR: --yes is not allowed for production; the prompts are mandatory.' >&2
    exit 1
  fi
fi

cd "$TF_DIR"

# ─── Stale override: refuse to run ───────────────────────────────────────────
# A leftover zz_destroy_override.tf means prevent_destroy is already lifted.
OVERRIDE_FILE="${TF_DIR}/zz_destroy_override.tf"
if [[ -e "$OVERRIDE_FILE" ]]; then
  echo "ERROR: ${OVERRIDE_FILE} already exists (left by an interrupted destroy, or another run is active)." >&2
  echo "       It disables prevent_destroy on the data volume. Check no destroy is running, delete it, and re-run." >&2
  exit 1
fi

# ─── Var file: must exist and belong to this env ─────────────────────────────
# Resource addresses are *.staging in every env, so only the var file's
# `environment` value separates the envs. Check it before touching terraform.
[[ -n "$VAR_FILE" ]] || VAR_FILE="${ENVIRONMENT}.tfvars"
[[ "$VAR_FILE" == /* ]] || VAR_FILE="${TF_DIR}/${VAR_FILE}"
[[ -f "$VAR_FILE" ]] || { echo "ERROR: --var-file '${VAR_FILE}' does not exist." >&2; exit 1; }
# Only column-0 assignments count (not indented/nested keys, not comments), and
# none may name another env. This is a sanity check; the real protection is the
# explicit -var environment=<env> passed to terraform below.
ENV_LINE_RE='^environment[[:space:]]*='
ENV_OK_RE="^environment[[:space:]]*=[[:space:]]*\"${ENVIRONMENT}\"[[:space:]]*(#.*)?\$"
if ! grep -Eq "$ENV_OK_RE" "$VAR_FILE" || grep -E "$ENV_LINE_RE" "$VAR_FILE" | grep -Evq "$ENV_OK_RE"; then
  echo "ERROR: '${VAR_FILE}' must set a top-level environment = \"${ENVIRONMENT}\" (and no other environment). Refusing to destroy with a mismatched var file." >&2
  exit 1
fi

command -v terraform >/dev/null 2>&1 || { echo 'ERROR: terraform is required.' >&2; exit 1; }

# ─── Backend env file, then terraform isolation ──────────────────────────────
[[ "$BACKEND_ENV_FILE" == /* ]] || BACKEND_ENV_FILE="${TF_DIR}/${BACKEND_ENV_FILE}"
if [[ ! -f "$BACKEND_ENV_FILE" && "$BACKEND_ENV_EXPLICIT" == "true" ]]; then
  echo "ERROR: --backend-env-file '${BACKEND_ENV_FILE}' does not exist." >&2
  exit 1
fi
if [[ -f "$BACKEND_ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$BACKEND_ENV_FILE"
  set +a
fi
# After sourcing, so the backend file cannot reintroduce these. An inherited
# TF_WORKSPACE would also override `workspace select`.
unset TF_WORKSPACE TF_CLI_ARGS TF_CLI_ARGS_init TF_CLI_ARGS_workspace
unset TF_CLI_ARGS_plan TF_CLI_ARGS_destroy TF_CLI_ARGS_apply TF_CLI_ARGS_show TF_CLI_ARGS_state
# An inherited TF_VAR_environment must not pick the env; -var below does.
unset TF_VAR_environment
# One data dir per env (see docs/bug-reports/2026/10/08/001-*.md).
export TF_DATA_DIR=".terraform-envs/${ENVIRONMENT}"
# Start from "default" so a remembered selection cannot abort init.
rm -f "${TF_DATA_DIR}/environment"

[[ -n "${TF_BACKEND_BUCKET:-}" ]] || { echo 'ERROR: TF_BACKEND_BUCKET is not set (source --backend-env-file or export it).' >&2; exit 1; }
# Same backup-region rule as plan-apply.sh: BACKUP_AWS_REGION wins, else
# TF_BACKEND_REGION; the -var beats the var file, and with neither set none is passed.
REGION_ARGS=()
if [[ -n "${BACKUP_AWS_REGION:-}" ]]; then
  REGION_ARGS=(-var "backup_aws_region=${BACKUP_AWS_REGION}")
elif [[ -n "${TF_BACKEND_REGION:-}" ]]; then
  REGION_ARGS=(-var "backup_aws_region=${TF_BACKEND_REGION}")
fi
TF_BACKEND_REGION="${TF_BACKEND_REGION:-us-east-1}"

INIT_ARGS=(-input=false -reconfigure \
  "-backend-config=bucket=${TF_BACKEND_BUCKET}" \
  "-backend-config=key=traderton/${ENVIRONMENT}/terraform.tfstate" \
  "-backend-config=region=${TF_BACKEND_REGION}" \
)
if [[ -n "${TF_BACKEND_DYNAMODB_TABLE:-}" ]]; then
  INIT_ARGS+=("-backend-config=dynamodb_table=${TF_BACKEND_DYNAMODB_TABLE}")
fi

echo "==> [${ENVIRONMENT}] Running terraform init..."
terraform init "${INIT_ARGS[@]}"

# ─── Workspace: select only, never create ────────────────────────────────────
echo "==> Selecting terraform workspace: ${ENVIRONMENT}"
terraform workspace select "$ENVIRONMENT" >/dev/null 2>&1 || {
  echo "ERROR: Terraform workspace '${ENVIRONMENT}' does not exist. Nothing to destroy." >&2
  exit 1
}
ACTIVE_WS="$(terraform workspace show)"
if [[ "$ACTIVE_WS" != "$ENVIRONMENT" ]]; then
  echo "ERROR: Active workspace '${ACTIVE_WS}' does not match --env '${ENVIRONMENT}'. Aborting." >&2
  exit 1
fi

# ─── Lift prevent_destroy on the data volume (temporary override) ────────────
PLAN_FILE="${TF_DIR}/${TF_DATA_DIR}/destroy.tfplan"
cleanup() {
  rm -f "$PLAN_FILE"
  if [[ -f "$OVERRIDE_FILE" ]]; then
    rm -f "$OVERRIDE_FILE"
    echo "==> Removed temporary prevent_destroy override."
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

cat > "$OVERRIDE_FILE" <<'EOF'
# TEMPORARY — written by scripts/destroy.sh to lift prevent_destroy on the data
# volume for one teardown run. Auto-removed on exit; safe to delete if left behind.
resource "hcloud_volume" "data" {
  lifecycle {
    prevent_destroy = false
  }
}
# The bucket stays protected in practice: destroy.sh aborts if the plan contains it.
resource "aws_s3_bucket" "backups" {
  lifecycle {
    prevent_destroy = false
  }
}
EOF
echo "==> Wrote temporary prevent_destroy override (auto-removed on exit)."
terraform init "${INIT_ARGS[@]}" >/dev/null

# ─── Preview: a saved plan, so what runs is what was reviewed ────────────────
VOLUME_NAME="traderton-${ENVIRONMENT}-data"
EXPECTED_DESTROY_COUNT=5
mkdir -p "${TF_DIR}/${TF_DATA_DIR}"
rm -f "$PLAN_FILE"
echo ""
echo "==> [${ENVIRONMENT}] Previewing resources to destroy (expect ${EXPECTED_DESTROY_COUNT}: ssh key, firewall, server, volume ${VOLUME_NAME}, volume attachment)..."
(umask 077; terraform plan -destroy -input=false -var-file="$VAR_FILE" -var "environment=${ENVIRONMENT}" ${REGION_ARGS[@]+"${REGION_ARGS[@]}"} -out="$PLAN_FILE")
chmod 600 "$PLAN_FILE"

plan_matches_expectation() {
  local shown
  if command -v jq >/dev/null 2>&1; then
    shown="$(terraform show -json "$PLAN_FILE")" || return 1
    jq -e --arg vol "$VOLUME_NAME" --argjson n "$EXPECTED_DESTROY_COUNT" '
      [.resource_changes[]? | select(.mode == "managed" and .change.actions != ["no-op"])] as $c
      | ($c | length) == $n
        and all($c[]; .change.actions == ["delete"])
        and ([$c[] | select(.type == "hcloud_volume")] | length) == 1
        and any($c[]; .type == "hcloud_volume" and .change.before.name == $vol)
    ' >/dev/null <<<"$shown"
  else
    shown="$(terraform show -no-color "$PLAN_FILE")" || return 1
    grep -Eq "^Plan: 0 to add, 0 to change, ${EXPECTED_DESTROY_COUNT} to destroy\." <<<"$shown" \
      && grep -Eq "name[[:space:]]*=[[:space:]]*\"${VOLUME_NAME}\"[[:space:]]*->[[:space:]]*null" <<<"$shown"
  fi
}
# explain_unexpected_plan — prints what the plan actually contains (address +
# action; or the "will be ..." lines without jq) and sets BUCKET_IN_PLAN.
BUCKET_IN_PLAN=false
explain_unexpected_plan() {
  local listing="" total=""
  if command -v jq >/dev/null 2>&1; then
    local shown
    shown="$(terraform show -json "$PLAN_FILE" 2>/dev/null)" || shown=""
    listing="$(jq -r '.resource_changes[]? | select(.mode == "managed" and .change.actions != ["no-op"])
      | "  - \(.address // .type) (\(.change.actions | join(",")))"' <<<"$shown" 2>/dev/null)" || listing=""
    total="$(jq -r '[.resource_changes[]? | select(.mode == "managed" and .change.actions != ["no-op"])] | length' <<<"$shown" 2>/dev/null)" || total=""
    if jq -e '[.resource_changes[]? | select(.type == "aws_s3_bucket" and .change.actions != ["no-op"])] | length > 0' >/dev/null 2>&1 <<<"$shown"; then
      BUCKET_IN_PLAN=true
    fi
  else
    local text
    text="$(terraform show -no-color "$PLAN_FILE" 2>/dev/null)" || text=""
    listing="$(grep -E '^[[:space:]]*# .+ will be |^[[:space:]]*# .+ must be ' <<<"$text" | sed -E 's/^[[:space:]]*# /  - /' || true)"
    total="$(grep -Ec '^[[:space:]]*# .+ will be |^[[:space:]]*# .+ must be ' <<<"$text" || true)"
    if grep -Eq 'aws_s3_bucket\.backups' <<<"$text"; then BUCKET_IN_PLAN=true; fi
  fi
  echo "       The plan contains ${total:-?} resource change(s); expected exactly ${EXPECTED_DESTROY_COUNT} deletions:" >&2
  if [[ -n "$listing" ]]; then echo "$listing" >&2; else echo "  (could not list the plan's resources)" >&2; fi
}
if ! plan_matches_expectation; then
  echo "ERROR: the destroy plan is not the expected one (exactly ${EXPECTED_DESTROY_COUNT} resources, all deletions, including volume '${VOLUME_NAME}')." >&2
  explain_unexpected_plan
  if [[ "$BUCKET_IN_PLAN" == "true" ]]; then
    echo "       This environment has an S3 backup bucket in state (aws_s3_bucket.backups). destroy.sh never destroys a backup bucket automatically:" >&2
    echo "       it may hold the only copies of this environment's backups. Decide their fate first, empty the bucket (all object versions)" >&2
    echo "       and remove it deliberately, or 'terraform state rm' the aws_* backup resources to keep it, then re-run. Nothing was destroyed." >&2
  else
    echo "       Wrong state, workspace or Hetzner project? Nothing was destroyed." >&2
  fi
  exit 1
fi

echo ""
printf '\033[1m'
echo "WARNING: the data volume '${VOLUME_NAME}' (Postgres and Redis data) will be PERMANENTLY DELETED."
echo "         This cannot be undone."
printf '\033[0m'

# ─── Confirmation ────────────────────────────────────────────────────────────
if [[ "$AUTO_APPROVE" == "true" ]]; then
  echo "==> --yes passed: skipping confirmation prompts (staging)."
else
  read -rp "Type the environment name '${ENVIRONMENT}' to confirm: " CONFIRM_ENV || {
    echo ""; echo 'Aborted (no interactive input). Use --yes for staging automation.' >&2; exit 1; }
  if [[ "$CONFIRM_ENV" != "$ENVIRONMENT" ]]; then
    echo "Aborted: input did not match '${ENVIRONMENT}'."
    exit 1
  fi
  read -rp "Type the data volume name '${VOLUME_NAME}' to confirm its permanent deletion: " CONFIRM_VOL || {
    echo ""; echo 'Aborted (no interactive input).' >&2; exit 1; }
  if [[ "$CONFIRM_VOL" != "$VOLUME_NAME" ]]; then
    echo "Aborted: input did not match '${VOLUME_NAME}'."
    exit 1
  fi
fi

# ─── Destroy ─────────────────────────────────────────────────────────────────
echo ""
echo "==> [${ENVIRONMENT}] Applying the reviewed destroy plan..."
terraform apply -input=false "$PLAN_FILE"

# Anything still in state after a "successful" destroy (e.g. wrong Hetzner token
# dropping resources on refresh) may be running orphaned.
if remaining="$(terraform state list)"; then
  if [[ -n "$remaining" ]]; then
    printf '\033[1;31m'
    echo "WARNING: resources remain in state after destroy:"
    echo "$remaining"
    printf '\033[0m'
  fi
else
  echo "WARNING: could not run 'terraform state list' to confirm the state is empty." >&2
fi

echo ""
echo "========================================"
echo " Teardown complete — ${ENVIRONMENT}"
echo "========================================"
echo "  The workspace and S3 state key are kept (now empty). Recreate with:"
echo "    infra/hetzner/plan-apply.sh --env ${ENVIRONMENT}"
echo "  DNS records and the S3 state bucket were NOT modified."
