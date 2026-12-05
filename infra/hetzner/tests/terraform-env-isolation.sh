#!/usr/bin/env bash
# terraform-env-isolation.sh — offline test: terraform_output (scripts/_ssh_opts.sh)
# and plan-apply.sh keep staging and production Terraform state apart.
#
# Runs against a terraform stub that models the S3 backend: workspaces are per
# backend key, init rejects a selected workspace the key does not have, and
# workspace commands need a prior init in the same data dir. No network, no
# real Terraform. See
# docs/bug-reports/2026/10/08/001-terraform-output-shares-data-dir-across-envs.md.
#
# Run: bash infra/hetzner/tests/terraform-env-isolation.sh
set -euo pipefail

HETZNER_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
WORK="$(cd "$WORK" && pwd)"

MOCK_TF_DIR="${WORK}/infra"
MOCK_BIN="${WORK}/bin"
export TF_MOCK_STATE="${WORK}/s3"
export TF_MOCK_CALLS="${WORK}/terraform-calls"
mkdir -p "${MOCK_TF_DIR}" "${MOCK_BIN}"
mkdir -p "${MOCK_TF_DIR}/scripts"
cp "${HETZNER_DIR}/plan-apply.sh" "${MOCK_TF_DIR}/"
cp "${HETZNER_DIR}/scripts/destroy.sh" "${MOCK_TF_DIR}/scripts/"
printf 'environment = "staging"\n' > "${MOCK_TF_DIR}/staging.tfvars"
printf 'environment = "production" # prod\n' > "${MOCK_TF_DIR}/production.tfvars"
: > "${WORK}/ssh-key"
# The backend env file must not be able to reintroduce a workspace override.
printf 'TF_BACKEND_BUCKET=test-bucket\nTF_BACKEND_REGION=eu-central-1\nTF_WORKSPACE=production\n' > "${MOCK_TF_DIR}/.env.terraform"

cat > "${MOCK_BIN}/terraform" <<'STUB'
#!/usr/bin/env bash
data_dir="${TF_DATA_DIR:-.terraform}"
echo "tf[${data_dir}] $*" >> "${TF_MOCK_CALLS}"
[[ -z "${TF_WORKSPACE:-}${TF_CLI_ARGS:-}${TF_CLI_ARGS_plan:-}${TF_CLI_ARGS_destroy:-}${TF_CLI_ARGS_apply:-}${TF_CLI_ARGS_show:-}${TF_CLI_ARGS_state:-}${TF_VAR_environment:-}" ]] || echo "LEAK TF_WORKSPACE='${TF_WORKSPACE:-}' TF_CLI_ARGS='${TF_CLI_ARGS:-}' PLAN='${TF_CLI_ARGS_plan:-}' DESTROY='${TF_CLI_ARGS_destroy:-}' TF_VAR_environment='${TF_VAR_environment:-}'" >> "${TF_MOCK_CALLS}"
selected="${TF_WORKSPACE:-$(cat "${data_dir}/environment" 2>/dev/null || echo default)}"
key="$(cat "${data_dir}/key" 2>/dev/null || true)"
ws_file() { printf '%s/%s.workspaces' "${TF_MOCK_STATE}" "${1//\//_}"; }
has_ws() { [[ "$2" == "default" ]] || grep -qx "$2" "$(ws_file "$1")" 2>/dev/null; }
need_init() { [[ -n "${key}" ]] || { echo "Error: Backend initialization required" >&2; exit 1; }; }
case "$1" in
  init)
    for a in "$@"; do [[ "$a" == -backend-config=key=* ]] && key="${a#-backend-config=key=}"; done
    has_ws "${key}" "${selected}" || { echo "Error: Currently selected workspace \"${selected}\" does not exist" >&2; exit 1; }
    mkdir -p "${data_dir}"; printf '%s' "${key}" > "${data_dir}/key" ;;
  workspace)
    need_init
    case "$2" in
      select)
        has_ws "${key}" "$3" || { echo "Error: workspace \"$3\" doesn't exist" >&2; exit 1; }
        printf '%s' "$3" > "${data_dir}/environment" ;;
      new)
        echo "$3" >> "$(ws_file "${key}")"
        printf '%s' "$3" > "${data_dir}/environment" ;;
      show) echo "${selected}" ;;
    esac ;;
  output)
    need_init
    has_ws "${key}" "${selected}" && [[ "${selected}" != "default" ]] || { echo "Error: output from workspace '${selected}'" >&2; exit 1; }
    printf '203.0.113.%s' "$([[ "${key}" == traderton/staging/* ]] && echo 10 || echo 20)" ;;
  plan)
    need_init
    echo "ran plan key=${key} workspace=${selected}" >> "${TF_MOCK_CALLS}"
    out=""; kind=normal; tf_env=""; prev=""
    for a in "$@"; do
      [[ "$a" == -out=* ]] && out="${a#-out=}"
      [[ "$a" == -destroy ]] && kind=destroy
      [[ "$prev" == -var && "$a" == environment=* ]] && tf_env="${a#environment=}"
      prev="$a"
    done
    # A saved plan records its kind and env; real terraform bakes -var in too.
    [[ -z "${out}" ]] || printf 'kind=%s\nenv=%s\n' "${kind}" "${tf_env}" > "${out}"
    echo "Plan: 0 to add, 0 to change, 5 to destroy." ;;
  show)
    need_init
    planfile="${*: -1}"
    kind="$(sed -n 's/^kind=//p' "${planfile}")"; tf_env="$(sed -n 's/^env=//p' "${planfile}")"
    vol="${TF_MOCK_PLAN_VOLUME:-traderton-${tf_env}-data}"; count="${TF_MOCK_PLAN_COUNT:-5}"
    # TF_MOCK_PLAN_EXTRA: comma-separated addresses of extra deletions (e.g. aws_s3_bucket.backups).
    extras=(); [[ -z "${TF_MOCK_PLAN_EXTRA:-}" ]] || IFS=',' read -r -a extras <<< "${TF_MOCK_PLAN_EXTRA}"
    total=$((count + ${#extras[@]}))
    if [[ "${kind}" != destroy ]]; then echo '{"resource_changes":[]}'; exit 0; fi
    if [[ "$2" == -json ]]; then
      printf '{"resource_changes":['
      printf '{"mode":"managed","type":"hcloud_volume","address":"hcloud_volume.data","change":{"actions":["delete"],"before":{"name":"%s"}}}' "${vol}"
      for ((i = 1; i < count; i++)); do printf ',{"mode":"managed","type":"hcloud_thing","address":"hcloud_thing.n%s","change":{"actions":["delete"],"before":{}}}' "$i"; done
      for addr in ${extras[@]+"${extras[@]}"}; do printf ',{"mode":"managed","type":"%s","address":"%s","change":{"actions":["delete"],"before":{}}}' "${addr%%.*}" "${addr}"; done
      printf ']}\n'
    else
      echo "  # hcloud_volume.data will be destroyed"
      echo "  - name = \"${vol}\" -> null"
      for addr in ${extras[@]+"${extras[@]}"}; do echo "  # ${addr} will be destroyed"; done
      echo "Plan: 0 to add, 0 to change, ${total} to destroy."
    fi ;;
  state)
    need_init
    printf '%s' "${TF_MOCK_STATE_LIST:-}" ;;
  apply)
    need_init
    planfile="${*: -1}"
    mode="$(stat -f %Lp "${planfile}" 2>/dev/null || stat -c %a "${planfile}" 2>/dev/null || echo missing)"
    if grep -q '^kind=destroy' "${planfile}" 2>/dev/null; then
      echo "ran destroy key=${key} workspace=${selected} cwd=$(basename "$PWD") override=$([[ -f zz_destroy_override.tf ]] && echo present || echo absent) planmode=${mode} plandir=$(basename "$(dirname "${planfile}")")" >> "${TF_MOCK_CALLS}"
      [[ -z "${TF_MOCK_FAIL_DESTROY:-}" ]] || { echo "Error: destroy failed" >&2; exit 1; }
    else
      echo "ran apply key=${key} workspace=${selected}" >> "${TF_MOCK_CALLS}"
    fi ;;
esac
exit 0
STUB
chmod +x "${MOCK_BIN}/terraform"

FAILED=0
pass() { echo "  ✓ $1"; }
fail() { echo "  ✗ $1" >&2; FAILED=1; }
check() { local desc="$1"; shift; if "$@"; then pass "$desc"; else fail "$desc"; fi; }
calls_contain() { grep -Fq -- "$1" "${TF_MOCK_CALLS}"; }
calls_only_in() { ! grep '^tf\[' "${TF_MOCK_CALLS}" | grep -qv "^tf\[$1\] "; }

# reset_state — staging exists under the staging key, production under the
# production key; the shared .terraform/ still selects production (as after a
# production deploy).
reset_state() {
  rm -rf "${TF_MOCK_STATE}" "${MOCK_TF_DIR}/.terraform" "${MOCK_TF_DIR}/.terraform-envs"
  mkdir -p "${TF_MOCK_STATE}" "${MOCK_TF_DIR}/.terraform"
  echo staging > "${TF_MOCK_STATE}/traderton_staging_terraform.tfstate.workspaces"
  echo production > "${TF_MOCK_STATE}/traderton_production_terraform.tfstate.workspaces"
  printf 'production' > "${MOCK_TF_DIR}/.terraform/environment"
  printf 'traderton/production/terraform.tfstate' > "${MOCK_TF_DIR}/.terraform/key"
  : > "${TF_MOCK_CALLS}"
}

# run_output <env> — terraform_output -raw public_ip, with hostile inherited env.
run_output() {
  RUN_EXIT=0
  RUN_OUTPUT="$(env -u TF_DATA_DIR -u TF_BACKEND_DYNAMODB_TABLE \
    PATH="${MOCK_BIN}:${PATH}" TF_DIR="${MOCK_TF_DIR}" TRADERTON_ENV="$1" TRADERTON_SSH_KEY="${WORK}/ssh-key" \
    TF_BACKEND_BUCKET=test-bucket TF_BACKEND_REGION=eu-central-1 TF_WORKSPACE=production TF_CLI_ARGS=-lock=false \
    bash -c 'source "$0"; terraform_output -raw public_ip' "${HETZNER_DIR}/scripts/_ssh_opts.sh" 2>&1)" || RUN_EXIT=$?
}

run_plan_apply() {
  RUN_EXIT=0
  RUN_OUTPUT="$(env -u TF_DATA_DIR -u TF_BACKEND_DYNAMODB_TABLE \
    PATH="${MOCK_BIN}:${PATH}" TF_WORKSPACE=production TF_CLI_ARGS=-lock=false \
    bash "${MOCK_TF_DIR}/plan-apply.sh" "$@" </dev/null 2>&1)" || RUN_EXIT=$?
}

echo "terraform_output"
reset_state
run_output staging
check "staging read after a production run succeeds" [ "${RUN_EXIT}" = 0 ]
check "returns staging's output" [ "${RUN_OUTPUT}" = "203.0.113.10" ]
check "runs only in .terraform-envs/staging" calls_only_in ".terraform-envs/staging"
check "inherited TF_WORKSPACE/TF_CLI_ARGS never reach terraform" bash -c '! grep -q LEAK "$0"' "${TF_MOCK_CALLS}"
check "shared .terraform/ is left untouched" [ "$(cat "${MOCK_TF_DIR}/.terraform/environment")" = "production" ]

: > "${TF_MOCK_CALLS}"
run_output production
check "production read in the same session returns production's output" [ "${RUN_OUTPUT}" = "203.0.113.20" ]
check "production read runs only in .terraform-envs/production" calls_only_in ".terraform-envs/production"

reset_state
: > "${TF_MOCK_STATE}/traderton_staging_terraform.tfstate.workspaces"
run_output staging
check "missing workspace: exits non-zero" [ "${RUN_EXIT}" != 0 ]
check "missing workspace: points at plan-apply.sh" grep -Fq 'Run plan-apply.sh --env staging' <<<"${RUN_OUTPUT}"
check "missing workspace: never creates it" bash -c '! grep -Fq "workspace new" "$0"' "${TF_MOCK_CALLS}"
check "missing workspace: never runs output" bash -c '! grep -Fq "] output " "$0"' "${TF_MOCK_CALLS}"

echo "plan-apply.sh"
reset_state
run_plan_apply --env staging --yes
check "staging plan/apply after a production run succeeds" [ "${RUN_EXIT}" = 0 ]
check "runs only in .terraform-envs/staging" calls_only_in ".terraform-envs/staging"
check "first call is init of the staging key" bash -c 'grep -m1 "^tf\[" "$0" | grep -Fq "init -input=false -reconfigure -backend-config=bucket=test-bucket -backend-config=key=traderton/staging/terraform.tfstate"' "${TF_MOCK_CALLS}"
check "applies the staging key + workspace" calls_contain "ran apply key=traderton/staging/terraform.tfstate workspace=staging"
check "does not create an existing workspace" bash -c '! grep -Fq "workspace new" "$0"' "${TF_MOCK_CALLS}"
check "inherited TF_WORKSPACE/TF_CLI_ARGS (shell or backend file) never reach terraform" bash -c '! grep -q LEAK "$0"' "${TF_MOCK_CALLS}"
check "shared .terraform/ is left untouched" [ "$(cat "${MOCK_TF_DIR}/.terraform/environment")" = "production" ]

reset_state
: > "${TF_MOCK_STATE}/traderton_staging_terraform.tfstate.workspaces"
mkdir -p "${MOCK_TF_DIR}/.terraform-envs/staging"
printf 'staging' > "${MOCK_TF_DIR}/.terraform-envs/staging/environment"
run_plan_apply --env staging --yes
check "new or reset environment: succeeds even with a remembered selection" [ "${RUN_EXIT}" = 0 ]
check "new or reset environment: creates the workspace under the staging key" [ "$(cat "${TF_MOCK_STATE}/traderton_staging_terraform.tfstate.workspaces")" = "staging" ]
check "new or reset environment: production key unchanged (no cross-keyed workspace)" [ "$(cat "${TF_MOCK_STATE}/traderton_production_terraform.tfstate.workspaces")" = "production" ]

# Backup region rule: BACKUP_AWS_REGION > TF_BACKEND_REGION > none (var file/default).
reset_state
run_plan_apply --env staging --yes
check "plan-apply: passes TF_BACKEND_REGION as -var backup_aws_region" calls_contain "plan -input=false -no-color -var-file=${MOCK_TF_DIR}/staging.tfvars -var backup_aws_region=eu-central-1 -out="
reset_state
BACKUP_AWS_REGION=us-west-2 run_plan_apply --env staging --yes
check "plan-apply: BACKUP_AWS_REGION overrides TF_BACKEND_REGION" bash -c 'grep -Fq -- "-var backup_aws_region=us-west-2 " "$0" && ! grep -Fq -- "backup_aws_region=eu-central-1" "$0"' "${TF_MOCK_CALLS}"
printf 'TF_BACKEND_BUCKET=test-bucket\n' > "${WORK}/no-region.env"
reset_state
env -u TF_BACKEND_REGION -u BACKUP_AWS_REGION -u TF_DATA_DIR PATH="${MOCK_BIN}:${PATH}" bash "${MOCK_TF_DIR}/plan-apply.sh" --env staging --yes --backend-env-file "${WORK}/no-region.env" </dev/null >/dev/null 2>&1
check "plan-apply: no region set anywhere passes no -var (var file/default applies)" bash -c '! grep -Fq "backup_aws_region" "$0" && grep -Fq "plan -input=false" "$0"' "${TF_MOCK_CALLS}"
run_destroy() {
  # run_destroy <stdin-text> <args...>
  local input="$1"; shift
  RUN_EXIT=0
  RUN_OUTPUT="$(env -u TF_DATA_DIR -u TF_BACKEND_DYNAMODB_TABLE \
    PATH="${DESTROY_PATH:-${MOCK_BIN}:${PATH}}" TF_WORKSPACE=production TF_CLI_ARGS=-lock=false \
    TF_CLI_ARGS_plan=-lock=false TF_CLI_ARGS_destroy=-lock=false TF_VAR_environment=production \
    bash "${MOCK_TF_DIR}/scripts/destroy.sh" "$@" <<<"${input}" 2>&1)" || RUN_EXIT=$?
}
no_tf_calls() { [[ ! -s "${TF_MOCK_CALLS}" ]]; }
destroy_count() { grep -c '^ran destroy' "${TF_MOCK_CALLS}" || true; }
override_gone() { [[ ! -e "${MOCK_TF_DIR}/zz_destroy_override.tf" ]]; }

# Stale-override and plan-file helpers.
plan_file_gone() { [[ ! -e "${MOCK_TF_DIR}/.terraform-envs/$1/destroy.tfplan" ]]; }
no_leak() { ! grep -q LEAK "${TF_MOCK_CALLS}"; }
no_destroy_run() { [[ "$(destroy_count)" = 0 ]]; }
ABS_STAGING_VARS="${MOCK_TF_DIR}/staging.tfvars"
ABS_PROD_VARS="${MOCK_TF_DIR}/production.tfvars"

echo "destroy.sh"
reset_state
run_destroy "" --help
check "--help works without --env" [ "${RUN_EXIT}" = 0 ]
check "--help prints usage text" grep -Fq 'Usage: destroy.sh --env' <<<"${RUN_OUTPUT}"
check "--help makes zero terraform calls" no_tf_calls
run_destroy "" 
check "no --env: fails" [ "${RUN_EXIT}" != 0 ]
check "no --env: zero terraform calls" no_tf_calls
run_destroy "" --env qa --yes
check "invalid --env: fails with zero terraform calls" bash -c '[ "$1" != 0 ] && [ ! -s "$2" ]' _ "${RUN_EXIT}" "${TF_MOCK_CALLS}"

run_destroy "production
traderton-production-data" --env production
check "production without ack: refuses" [ "${RUN_EXIT}" != 0 ]
check "production without ack: zero terraform calls" no_tf_calls
run_destroy "" --env production --yes --i-understand-this-is-production
check "production with --yes: refuses" [ "${RUN_EXIT}" != 0 ]
check "production with --yes: zero terraform calls" no_tf_calls
run_destroy "" --env production --var-file staging.tfvars --i-understand-this-is-production
check "wrong var-file environment: refused" [ "${RUN_EXIT}" != 0 ]
check "wrong var-file environment: zero terraform calls" no_tf_calls
run_destroy "" --env staging --var-file production.tfvars --yes
check "staging with production var-file: refused" [ "${RUN_EXIT}" != 0 ]
check "staging with production var-file: zero terraform calls" no_tf_calls
run_destroy "" --env staging --var-file missing.tfvars --yes
check "missing var-file: refused" [ "${RUN_EXIT}" != 0 ]
check "missing var-file: zero terraform calls" no_tf_calls

# Guard-evasion var files: environment only nested, only in a comment, or conflicting.
printf 'tags = {\n  environment = "staging"\n}\n' > "${MOCK_TF_DIR}/nested.tfvars"
printf '# environment = "staging"\nname = "x"\n' > "${MOCK_TF_DIR}/commented.tfvars"
printf 'environment = "staging"\nenvironment = "production"\n' > "${MOCK_TF_DIR}/conflict.tfvars"
for evasion in nested commented conflict; do
  run_destroy "" --env staging --var-file "${evasion}.tfvars" --yes
  check "var-file with ${evasion} environment: refused with zero terraform calls" bash -c '[ "$1" != 0 ] && [ ! -s "$2" ]' _ "${RUN_EXIT}" "${TF_MOCK_CALLS}"
done

# D4: explicit --backend-env-file that is missing fails before terraform.
reset_state
run_destroy "" --env staging --yes --backend-env-file "${WORK}/nope.env"
check "explicit missing --backend-env-file: refused" [ "${RUN_EXIT}" != 0 ]
check "explicit missing --backend-env-file: says so" grep -Fq 'does not exist' <<<"${RUN_OUTPUT}"
check "explicit missing --backend-env-file: zero terraform calls" no_tf_calls
mv "${MOCK_TF_DIR}/.env.terraform" "${WORK}/env.terraform.bak"
run_destroy "" --env staging --yes
check "missing DEFAULT backend env file: tolerated by the file check (stops at the bucket check)" grep -Fq 'TF_BACKEND_BUCKET is not set' <<<"${RUN_OUTPUT}"
check "missing DEFAULT backend env file: zero terraform calls" no_tf_calls
reset_state
TF_BACKEND_BUCKET=test-bucket run_destroy "" --env staging --yes
check "missing DEFAULT backend env file: succeeds with the bucket exported" [ "${RUN_EXIT}" = 0 ]
mv "${WORK}/env.terraform.bak" "${MOCK_TF_DIR}/.env.terraform"

# D3: stale override.
reset_state
echo '# stale' > "${MOCK_TF_DIR}/zz_destroy_override.tf"
run_destroy "" --env staging --yes
check "stale override: destroy.sh aborts" [ "${RUN_EXIT}" != 0 ]
check "stale override: message names the file" grep -Fq 'zz_destroy_override.tf already exists' <<<"${RUN_OUTPUT}"
check "stale override: zero terraform calls" no_tf_calls
check "stale override: file is left for the operator" [ -e "${MOCK_TF_DIR}/zz_destroy_override.tf" ]
run_plan_apply --env staging --yes
check "stale override: plan-apply.sh refuses" [ "${RUN_EXIT}" != 0 ]
check "stale override: plan-apply.sh message" grep -Fq 'zz_destroy_override.tf exists' <<<"${RUN_OUTPUT}"
check "stale override: plan-apply.sh makes zero terraform calls" no_tf_calls
rm -f "${MOCK_TF_DIR}/zz_destroy_override.tf"

reset_state
run_destroy "" --env staging --yes
check "staging --yes: succeeds" [ "${RUN_EXIT}" = 0 ]
check "staging --yes: runs only in .terraform-envs/staging" calls_only_in ".terraform-envs/staging"
check "staging --yes: first call is init of the staging key" bash -c 'grep -m1 "^tf\[" "$0" | grep -Fq "init -input=false -reconfigure -backend-config=bucket=test-bucket -backend-config=key=traderton/staging/terraform.tfstate"' "${TF_MOCK_CALLS}"
check "staging --yes: never creates a workspace" bash -c '! grep -Fq "workspace new" "$0"' "${TF_MOCK_CALLS}"
check "staging --yes: plan gets -destroy, -var-file=<abs>, -var environment=staging and the backup region from TF_BACKEND_REGION" calls_contain "plan -destroy -input=false -var-file=${ABS_STAGING_VARS} -var environment=staging -var backup_aws_region=eu-central-1 -out=${MOCK_TF_DIR}/.terraform-envs/staging/destroy.tfplan"
check "staging --yes: applies the saved plan file (terraform rejects -var with a plan file)" calls_contain "apply -input=false ${MOCK_TF_DIR}/.terraform-envs/staging/destroy.tfplan"
check "staging --yes: no direct 'terraform destroy'" bash -c '! grep -Eq "\] destroy " "$0"' "${TF_MOCK_CALLS}"
check "staging --yes: destroy runs exactly once" [ "$(destroy_count)" = 1 ]
check "staging --yes: applied with override present, plan file mode 600 under TF_DATA_DIR" calls_contain "ran destroy key=traderton/staging/terraform.tfstate workspace=staging cwd=infra override=present planmode=600 plandir=staging"
check "staging --yes: override removed afterwards" override_gone
check "staging --yes: plan file removed afterwards" plan_file_gone staging
check "staging --yes: state list checked after destroy" calls_contain "state list"
check "staging --yes: empty state, no leftover warning" bash -c '! grep -Fq "remain in state" <<<"$0"' "${RUN_OUTPUT}"
check "staging --yes: TF_WORKSPACE/TF_CLI_ARGS*/TF_VAR_environment never reach terraform" no_leak
check "staging --yes: workspace and state key are kept" [ "$(cat "${TF_MOCK_STATE}/traderton_staging_terraform.tfstate.workspaces")" = "staging" ]
check "staging --yes: shared .terraform/ is left untouched" [ "$(cat "${MOCK_TF_DIR}/.terraform/environment")" = "production" ]
check "staging --yes: production key never initialised" bash -c '! grep -Fq "traderton/production" "$0"' "${TF_MOCK_CALLS}"

# TF_VAR_environment=production with a correct var file: terraform still gets -var environment=<env>.
check "TF_VAR_environment=production never reaches terraform; -var pins the env" bash -c 'grep -Fq -- "-var environment=staging" "$0" && ! grep -Fq "environment=production" "$0"' "${TF_MOCK_CALLS}"

# The var file may carry trailing comments and still pass the guard.
reset_state
run_destroy "production
traderton-production-data" --env production --var-file "${ABS_PROD_VARS}" --i-understand-this-is-production
check "production: plan carries -var-file=<abs> and -var environment=production" calls_contain "plan -destroy -input=false -var-file=${ABS_PROD_VARS} -var environment=production -var backup_aws_region=eu-central-1 -out="
check "production with ack and confirmations: destroys the production key" calls_contain "ran destroy key=traderton/production/terraform.tfstate workspace=production cwd=infra override=present planmode=600 plandir=production"
check "production: runs only in .terraform-envs/production" calls_only_in ".terraform-envs/production"
check "production: override removed" override_gone
check "production: plan file removed" plan_file_gone production
check "production: no leaked env vars" no_leak

# D6: leftover state after destroy is reported.
reset_state
TF_MOCK_STATE_LIST='hcloud_server.staging' run_destroy "" --env staging --yes
check "remaining state: warns and names the resource" bash -c 'grep -Fq "remain in state" <<<"$0" && grep -Fq hcloud_server.staging <<<"$0"' "${RUN_OUTPUT}"

# D2: the plan is checked before prompting.
reset_state
TF_MOCK_PLAN_VOLUME=traderton-other-data run_destroy "" --env staging --yes
check "plan with a different volume: aborts" [ "${RUN_EXIT}" != 0 ]
check "plan with a different volume: clear message" grep -Fq 'not the expected one' <<<"${RUN_OUTPUT}"
check "plan with a different volume: never applies" no_destroy_run
check "plan with a different volume: override removed" override_gone
check "plan with a different volume: plan file removed" plan_file_gone staging
# The plan lists what it actually contains; a backup bucket gets its own refusal.
reset_state
TF_MOCK_PLAN_EXTRA=aws_s3_bucket.backups,aws_iam_user.backup run_destroy "" --env staging --yes
check "plan with the backup bucket: aborts without apply" bash -c '[ "$1" != 0 ] && [ "$(grep -c "^ran destroy" "$2" || true)" = 0 ]' _ "${RUN_EXIT}" "${TF_MOCK_CALLS}"
check "plan with the backup bucket: lists the actual addresses" bash -c 'grep -Fq "aws_s3_bucket.backups" <<<"$0" && grep -Fq "aws_iam_user.backup" <<<"$0" && grep -Fq "hcloud_volume.data" <<<"$0"' "${RUN_OUTPUT}"
check "plan with the backup bucket: states the change count" grep -Fq 'contains 7 resource change(s)' <<<"${RUN_OUTPUT}"
check "plan with the backup bucket: explains the bucket is never destroyed automatically" grep -Fq 'never destroys a backup bucket automatically' <<<"${RUN_OUTPUT}"
check "plan with the backup bucket: tells the operator to empty and remove it deliberately" grep -Fq 'empty the bucket' <<<"${RUN_OUTPUT}"
check "plan with the backup bucket: override removed" override_gone
check "plan with the backup bucket: plan file removed" plan_file_gone staging
reset_state
TF_MOCK_PLAN_EXTRA=aws_iam_user.backup run_destroy "" --env staging --yes
check "plan with a non-bucket extra: aborts and lists it, without the bucket message" bash -c '[ "$1" != 0 ] && grep -Fq "aws_iam_user.backup" <<<"$2" && ! grep -Fq "never destroys a backup bucket" <<<"$2"' _ "${RUN_EXIT}" "${RUN_OUTPUT}"
reset_state
TF_MOCK_PLAN_COUNT=6 run_destroy "" --env staging --yes
check "plan with 6 deletions: aborts without apply" bash -c '[ "$1" != 0 ] && [ "$(grep -c "^ran destroy" "$2" || true)" = 0 ]' _ "${RUN_EXIT}" "${TF_MOCK_CALLS}"
reset_state
TF_MOCK_PLAN_COUNT=4 run_destroy "" --env staging --yes
check "plan with 4 deletions: aborts without apply" bash -c '[ "$1" != 0 ] && [ "$(grep -c "^ran destroy" "$2" || true)" = 0 ]' _ "${RUN_EXIT}" "${TF_MOCK_CALLS}"
# Text fallback when jq is missing: a PATH of symlinks to the basic tools only.
NOJQ_BIN="${WORK}/nojq-bin"
mkdir -p "${NOJQ_BIN}"
for tool in bash env grep sed cat rm mkdir chmod dirname basename stat; do
  ln -sf "$(command -v "$tool")" "${NOJQ_BIN}/${tool}"
done
reset_state
DESTROY_PATH="${MOCK_BIN}:${NOJQ_BIN}" run_destroy "" --env staging --yes
check "no jq: text check accepts the expected plan" [ "${RUN_EXIT}" = 0 ]
check "no jq: used the text form of show" bash -c '! grep -Fq "show -json" "$0" && grep -Fq "] show -no-color" "$0"' "${TF_MOCK_CALLS}"
reset_state
DESTROY_PATH="${MOCK_BIN}:${NOJQ_BIN}" TF_MOCK_PLAN_EXTRA=aws_s3_bucket.backups run_destroy "" --env staging --yes
check "no jq: a bucket in the plan is refused and listed" bash -c '[ "$1" != 0 ] && grep -Fq "aws_s3_bucket.backups" <<<"$2" && grep -Fq "never destroys a backup bucket automatically" <<<"$2"' _ "${RUN_EXIT}" "${RUN_OUTPUT}"
reset_state
DESTROY_PATH="${MOCK_BIN}:${NOJQ_BIN}" TF_MOCK_PLAN_VOLUME=traderton-other-data run_destroy "" --env staging --yes
check "no jq: text check rejects a wrong volume" bash -c '[ "$1" != 0 ] && [ "$(grep -c "^ran destroy" "$2" || true)" = 0 ]' _ "${RUN_EXIT}" "${TF_MOCK_CALLS}"

# SIGHUP / SIGTERM while waiting at the prompt: cleanup still runs.
for sig in HUP TERM; do
  reset_state
  fifo="${WORK}/stdin-fifo"; rm -f "$fifo"; mkfifo "$fifo"
  env -u TF_DATA_DIR PATH="${MOCK_BIN}:${PATH}" bash "${MOCK_TF_DIR}/scripts/destroy.sh" --env staging < "$fifo" > "${WORK}/sig.out" 2>&1 &
  sig_pid=$!
  exec 9> "$fifo"
  for _ in $(seq 1 100); do grep -q 'Type the environment name' "${WORK}/sig.out" 2>/dev/null && break; sleep 0.1; done
  sig_present=$([[ -e "${MOCK_TF_DIR}/zz_destroy_override.tf" ]] && echo yes || echo no)
  kill -"$sig" "$sig_pid"
  sig_exit=0; wait "$sig_pid" || sig_exit=$?
  exec 9>&-
  check "SIG${sig}: override existed while waiting" [ "$sig_present" = yes ]
  check "SIG${sig}: exits non-zero without destroying" bash -c '[ "$1" != 0 ] && [ "$(grep -c "^ran destroy" "$2" || true)" = 0 ]' _ "$sig_exit" "${TF_MOCK_CALLS}"
  check "SIG${sig}: override removed" override_gone
  check "SIG${sig}: plan file removed" plan_file_gone staging
done

reset_state
TF_MOCK_FAIL_DESTROY=1 run_destroy "" --env staging --yes
check "failing apply: exits non-zero" [ "${RUN_EXIT}" != 0 ]
check "failing apply: override still removed" override_gone
check "failing apply: plan file still removed" plan_file_gone staging

reset_state
: > "${TF_MOCK_STATE}/traderton_staging_terraform.tfstate.workspaces"
run_destroy "" --env staging --yes
check "missing workspace: exits non-zero" [ "${RUN_EXIT}" != 0 ]
check "missing workspace: says nothing to destroy" grep -Fq 'Nothing to destroy' <<<"${RUN_OUTPUT}"
check "missing workspace: never calls destroy" [ "$(destroy_count)" = 0 ]
check "missing workspace: never creates it" bash -c '! grep -Fq "workspace new" "$0"' "${TF_MOCK_CALLS}"
check "missing workspace: no override left" override_gone

reset_state
run_destroy "staging
wrong-volume" --env staging
check "wrong volume name: aborts without destroy" bash -c '[ "$1" != 0 ] && [ "$(grep -c "^ran destroy" "$2" || true)" = 0 ]' _ "${RUN_EXIT}" "${TF_MOCK_CALLS}"
check "wrong volume name: override removed" override_gone
check "wrong volume name: plan file removed" plan_file_gone staging
reset_state
run_destroy "production" --env staging
check "wrong env confirmation: aborts without destroy" bash -c '[ "$1" != 0 ] && [ "$(grep -c "^ran destroy" "$2" || true)" = 0 ]' _ "${RUN_EXIT}" "${TF_MOCK_CALLS}"

reset_state
run_destroy "staging
traderton-staging-data" --env staging
check "correct confirmations: destroys once" bash -c '[ "$1" = 0 ] && [ "$(grep -c "^ran destroy" "$2")" = 1 ]' _ "${RUN_EXIT}" "${TF_MOCK_CALLS}"

if [[ "${FAILED}" != 0 ]]; then
  echo "Terraform env isolation tests FAILED" >&2
  echo "--- last terraform calls ---" >&2
  cat "${TF_MOCK_CALLS}" >&2
  exit 1
fi
echo "Terraform env isolation tests passed"
