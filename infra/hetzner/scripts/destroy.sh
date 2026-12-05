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
# prevent_destroy: hcloud_volume.data has `prevent_destroy = true` in main.tf.
# For the duration of the run a temporary override file (zz_destroy_override.tf)
# sets it to false; a trap removes it on exit. main.tf is never edited.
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
  --var-file <path>                   tfvars file (default: <env>.tfvars). Must contain environment = "<env>".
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

# ─── Var file: must exist and belong to this env ─────────────────────────────
# Resource addresses are *.staging in every env, so only the var file's
# `environment` value separates the envs. Check it before touching terraform.
[[ -n "$VAR_FILE" ]] || VAR_FILE="${ENVIRONMENT}.tfvars"
[[ "$VAR_FILE" == /* ]] || VAR_FILE="${TF_DIR}/${VAR_FILE}"
[[ -f "$VAR_FILE" ]] || { echo "ERROR: --var-file '${VAR_FILE}' does not exist." >&2; exit 1; }
if ! grep -Eq "^[[:space:]]*environment[[:space:]]*=[[:space:]]*\"${ENVIRONMENT}\"[[:space:]]*(#.*)?\$" "$VAR_FILE"; then
  echo "ERROR: '${VAR_FILE}' does not set environment = \"${ENVIRONMENT}\". Refusing to destroy with a mismatched var file." >&2
  exit 1
fi

command -v terraform >/dev/null 2>&1 || { echo 'ERROR: terraform is required.' >&2; exit 1; }

# ─── Backend env file, then terraform isolation ──────────────────────────────
[[ "$BACKEND_ENV_FILE" == /* ]] || BACKEND_ENV_FILE="${TF_DIR}/${BACKEND_ENV_FILE}"
if [[ -f "$BACKEND_ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$BACKEND_ENV_FILE"
  set +a
fi
# After sourcing, so the backend file cannot reintroduce these. An inherited
# TF_WORKSPACE would also override `workspace select`.
unset TF_WORKSPACE TF_CLI_ARGS TF_CLI_ARGS_init TF_CLI_ARGS_workspace
unset TF_CLI_ARGS_plan TF_CLI_ARGS_destroy
# One data dir per env (see docs/bug-reports/2026/10/08/001-*.md).
export TF_DATA_DIR=".terraform-envs/${ENVIRONMENT}"
# Start from "default" so a remembered selection cannot abort init.
rm -f "${TF_DATA_DIR}/environment"

[[ -n "${TF_BACKEND_BUCKET:-}" ]] || { echo 'ERROR: TF_BACKEND_BUCKET is not set (source --backend-env-file or export it).' >&2; exit 1; }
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
OVERRIDE_FILE="${TF_DIR}/zz_destroy_override.tf"
cleanup_override() {
  if [[ -f "$OVERRIDE_FILE" ]]; then
    rm -f "$OVERRIDE_FILE"
    echo "==> Removed temporary prevent_destroy override."
  fi
}
trap cleanup_override EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cat > "$OVERRIDE_FILE" <<'EOF'
# TEMPORARY — written by scripts/destroy.sh to lift prevent_destroy on the data
# volume for one teardown run. Auto-removed on exit; safe to delete if left behind.
resource "hcloud_volume" "data" {
  lifecycle {
    prevent_destroy = false
  }
}
EOF
echo "==> Wrote temporary prevent_destroy override (auto-removed on exit)."
terraform init "${INIT_ARGS[@]}" >/dev/null

# ─── Preview ─────────────────────────────────────────────────────────────────
VOLUME_NAME="traderton-${ENVIRONMENT}-data"
echo ""
echo "==> [${ENVIRONMENT}] Previewing resources to destroy (expect 5: ssh key, firewall, server, volume ${VOLUME_NAME}, volume attachment)..."
terraform plan -destroy -input=false -var-file="$VAR_FILE"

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
echo "==> [${ENVIRONMENT}] Running terraform destroy..."
terraform destroy -input=false -auto-approve -var-file="$VAR_FILE"

echo ""
echo "========================================"
echo " Teardown complete — ${ENVIRONMENT}"
echo "========================================"
echo "  The workspace and S3 state key are kept (now empty). Recreate with:"
echo "    infra/hetzner/plan-apply.sh --env ${ENVIRONMENT}"
echo "  DNS records and the S3 state bucket were NOT modified."
