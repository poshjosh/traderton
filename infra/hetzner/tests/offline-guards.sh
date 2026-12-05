#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

grep -Eq '^[[:space:]]*key=traderton/\$\{ENVIRONMENT\}/terraform\.tfstate' plan-apply.sh || \
grep -Fq 'key=traderton/${ENVIRONMENT}/terraform.tfstate' plan-apply.sh
if grep -Eq '^resource "hcloud_network(_subnet)?" ' -- *.tf; then
  echo 'Traderton must not own the Herobids network or subnet' >&2
  exit 1
fi
grep -Fq 'Requires=traderton-data.service' docker-data.conf
grep -Fq 'Before=docker.service' traderton-data.service
grep -Fq 'install -m 0644 docker-data.conf /etc/systemd/system/docker.service.d/traderton-data.conf' deploy-on-host.sh
grep -Fq 'api_hostname' main.tf
# UFW opens 22/80/443; the boundary itself is reachable only via Caddy HTTP.
grep -Fq -- 'ufw allow 22/tcp' cloud-init.sh.tftpl
grep -Fq -- 'ufw allow 80/tcp' cloud-init.sh.tftpl
grep -Fq -- 'ufw allow 443/tcp' cloud-init.sh.tftpl
grep -Fq -- 'ufw default deny incoming' cloud-init.sh.tftpl
grep -Fq -- 'ufw --force enable' cloud-init.sh.tftpl
# The old DOCKER-USER iptables chain must not remain.
if grep -Eq 'DOCKER-USER|TRADERTON_BOUNDARY|iptables-restore' cloud-init.sh.tftpl; then
  echo 'Staging firewall must use UFW (herobids convention), not a DOCKER-USER iptables chain' >&2
  exit 1
fi
grep -Fq 'ufw status' deploy-on-host.sh
grep -Fq 'UFW ${port}/tcp allow is absent' deploy-on-host.sh
grep -Fq 'for port in 80 443' deploy-on-host.sh
grep -Fq '@execution path /internal /internal/* /health /health/*' Caddyfile.staging
grep -Fq 'respond @execution 404' Caddyfile.staging
grep -Fq 'reverse_proxy site:80' Caddyfile.staging
grep -Fq 'reverse_proxy boundary:8080' Caddyfile.staging
# Alerts reuse the SMTP (send-alert) convention; no HTTPS webhook remains.
if grep -Eq 'BACKUP_ALERT_WEBHOOK_URL|curl[[:space:]]+.*hook|Content-Type: application/json|alerts\.example\.test' backup-alert.sh backup.sh backup-job.sh backup-health.sh .env.backup.example; then
  echo 'Backup alerts must use the SMTP send-alert convention, not an HTTPS webhook' >&2
  exit 1
fi
grep -Fq 'ALERT_TO' .env.backup.example
grep -Fq 'BACKUP_S3_URI' .env.backup.environment.example
# Backups use AWS S3 only: no restic anywhere except the immutable cloud-init template.
if grep -rIil restic --exclude=cloud-init.sh.tftpl --exclude-dir=tests --exclude-dir=.terraform --exclude-dir=.terraform-envs --exclude-dir=docs . .env.backup.example .env.backup.environment.example; then
  echo 'restic must not appear in infra/hetzner scripts, units or env examples' >&2
  exit 1
fi
if grep -Iil restic tests/*.py; then
  echo 'restic must not appear in infra/hetzner tests' >&2
  exit 1
fi
# Backup scripts and unit templates are env-agnostic: the env comes from the host
# marker (backup-env.sh) or the @ENV@ placeholder, never from a hard-coded name.
backup_templates=(traderton-data.service traderton-backup.service traderton-backup-alert.service traderton-backup-health.service traderton-backup.timer traderton-backup-health.timer)
backup_scripts=(backup-env.sh backup.sh backup-job.sh backup-alert.sh backup-health.sh check-backup-success.sh mount-data.sh)
if grep -Eni 'traderton-staging|/opt/traderton/staging|\.env\.staging|Not a staging host' "${backup_scripts[@]}" "${backup_templates[@]}"; then
  echo 'Backup scripts and unit templates must not hard-code staging' >&2
  exit 1
fi
for template in "${backup_templates[@]}"; do
  grep -Fq '@ENV@' "$template" || { echo "$template is missing the @ENV@ placeholder" >&2; exit 1; }
done
grep -Fq 'sed "s/@ENV@/${env}/g"' deploy-on-host.sh
grep -Fq 'render_unit traderton-data.service' deploy-on-host.sh
if grep -Eq 'install -m 0644 traderton-' deploy-on-host.sh; then
  echo 'Unit templates must be rendered with sed, not installed raw' >&2
  exit 1
fi
render_dir=$(mktemp -d)
trap 'rm -rf "$render_dir"' EXIT
for render_env in staging production; do
  for template in "${backup_templates[@]}"; do
    sed "s/@ENV@/${render_env}/g" "$template" > "${render_dir}/${render_env}-${template}"
    if grep -Fq '@ENV@' "${render_dir}/${render_env}-${template}"; then
      echo "@ENV@ left in rendered ${template} (${render_env})" >&2
      exit 1
    fi
    while IFS= read -r exec_line; do
      read -r -a exec_words <<< "${exec_line#ExecStart=}"
      [[ "${exec_words[0]}" == /bin/bash && "${exec_words[1]}" == "/opt/traderton/${render_env}/"* ]] || {
        echo "ExecStart in ${template} (${render_env}) must be '/bin/bash /opt/traderton/${render_env}/<script>': ${exec_line}" >&2
        exit 1
      }
      [[ -f "${exec_words[1]##*/}" ]] || { echo "ExecStart target ${exec_words[1]} has no file in the repo" >&2; exit 1; }
    done < <(grep '^ExecStart=' "${render_dir}/${render_env}-${template}" || true)
  done
  grep -Fq "WorkingDirectory=/opt/traderton/${render_env}" "${render_dir}/${render_env}-traderton-backup.service"
done
grep -Eq '^Requires=.*traderton-data\.service' "${render_dir}/production-traderton-backup.service"
# deploy-on-host.sh must refuse to run without a usable .env.backup (fixture host, no network).
guard_dir=$(mktemp -d)
trap 'rm -rf "$render_dir" "$guard_dir"' EXIT
mkdir "${guard_dir}/bin" "${guard_dir}/etc"
touch "${guard_dir}/etc/host-marker"
printf '#!/usr/bin/env bash\necho traderton-production\n' > "${guard_dir}/bin/hostname"
printf '#!/usr/bin/env bash\necho 0\n' > "${guard_dir}/bin/id"
printf '#!/usr/bin/env bash\nif [[ "$2" == %%a ]]; then echo 600; else echo 0; fi\n' > "${guard_dir}/bin/stat"
chmod +x "${guard_dir}"/bin/*
sed "s#/etc/traderton-\${env}/host-marker#${guard_dir}/etc/host-marker#" deploy-on-host.sh > "${guard_dir}/deploy-on-host.sh"
{
  for key in POSTGRES_PASSWORD REDIS_URL BOUNDARY_CONSUMER_ID BOUNDARY_KEY_ID BOUNDARY_SIGNING_SECRET GHCR_USERNAME GHCR_TOKEN; do echo "${key}=x"; done
  echo "CREDENTIAL_ENCRYPTION_KEY=$(printf 'e%.0s' {1..64})"
} > "${guard_dir}/.env.production"
if deploy_output=$(cd "$guard_dir" && PATH="${guard_dir}/bin:$PATH" bash deploy-on-host.sh --confirm-production 0123456789012345678901234567890123456789 2>&1); then
  echo 'Deploy accepted a host without .env.backup' >&2
  exit 1
fi
grep -Fq 'Provide root-owned .env.backup' <<< "$deploy_output" || { echo "Deploy did not fail on the missing .env.backup: ${deploy_output}" >&2; exit 1; }

grep -Fq 'ALERT_SMTP_HOST' .env.backup.example
# Local deploy helper must copy an explicit runtime list over SSH, never secrets or state.
[[ -f scripts/deploy.sh ]] || { echo 'scripts/deploy.sh missing' >&2; exit 1; }
grep -Fq 'RUNTIME_FILES=(' scripts/deploy.sh
grep -Fq 'terraform_output -raw public_ip' scripts/deploy.sh
grep -Fq 'scp ' scripts/deploy.sh
grep -Fq '_ssh_opts.sh' scripts/deploy.sh
grep -Fq './deploy-on-host.sh --confirm-${TRADERTON_ENV}' scripts/deploy.sh
# The deploy outcome must be unmistakable: an explicit success banner, plus an
# ERR trap so a failed/partial deploy never looks like a silent clean exit.
grep -Fq '==> Deploy succeeded' scripts/deploy.sh
grep -Fq '==> Deploy FAILED' scripts/deploy.sh
grep -Fq 'trap - ERR' scripts/deploy.sh
# The on-host script must print a success marker once boundary/site/caddy are up.
grep -Fq '[✓] on-host deploy complete' deploy-on-host.sh
# The uploaded runtime list must never include Terraform state, tfvars, or real env files.
if awk '/RUNTIME_FILES=\(/{f=1} f{print} f&&/\)/{exit}' scripts/deploy.sh | grep -Eq '\.env\.(staging|backup)|staging\.tfvars|\.tfstate|\.terraform'; then
  echo 'Deploy helper must not upload Terraform state, tfvars, or real env files' >&2
  exit 1
fi
for script in deploy-on-host.sh scripts/deploy.sh scripts/_ssh_opts.sh backup-env.sh backup.sh backup-job.sh backup-alert.sh backup-health.sh check-backup-success.sh plan-apply.sh mount-data.sh cloud-init.sh.tftpl tests/terraform-env-isolation.sh scripts/destroy.sh; do
  bash -n "$script"
done

# destroy.sh: select-only workspace handling, scoped prevent_destroy lift, production ack.
grep -Fq 'workspace select' scripts/destroy.sh
if grep -Fq 'workspace new' scripts/destroy.sh; then
  echo 'destroy.sh must never create a workspace' >&2
  exit 1
fi
grep -Fq 'prevent_destroy = false' scripts/destroy.sh
grep -Fq -- '--i-understand-this-is-production' scripts/destroy.sh
grep -Fq -- '-var "environment=${ENVIRONMENT}"' scripts/destroy.sh
grep -Fq -- '-out="$PLAN_FILE"' scripts/destroy.sh
grep -Fq 'terraform apply -input=false "$PLAN_FILE"' scripts/destroy.sh
grep -Fq "trap 'exit 129' HUP" scripts/destroy.sh
if grep -Eq '^[[:space:]]*terraform destroy' scripts/destroy.sh; then
  echo 'destroy.sh must apply the reviewed plan, not run terraform destroy' >&2
  exit 1
fi
grep -Fq 'zz_destroy_override.tf' plan-apply.sh

# deploy-on-host.sh must wire the public site image + service alongside the
# boundary (same SHA-tag model, pulled and brought up, caddy depends on it).
grep -Fq 'site_image="ghcr.io/${ghcr_username}/traderton-site:sha-${release_sha}"' deploy-on-host.sh
grep -Fq 'export SITE_IMAGE="$site_image"' deploy-on-host.sh
grep -Fq 'docker compose --env-file .env pull postgres redis boundary site caddy' deploy-on-host.sh
grep -Fq 'docker compose --env-file .env up -d site' deploy-on-host.sh

# Backup scripts run under systemd without the image variables deploy-on-host.sh exports,
# so compose interpolation would fail; they must use plain docker.
if grep -Eq 'docker[[:space:]]+compose|docker-compose' backup.sh backup-job.sh backup-health.sh backup-alert.sh check-backup-success.sh; then
  echo 'backup scripts must not call docker compose' >&2
  exit 1
fi

private_ip=10.77.1.20
export POSTGRES_PASSWORD=fixture
export DATABASE_URL=postgres://traderton:fixture@postgres:5432/traderton
export BOUNDARY_IMAGE="ghcr.io/poshjosh/traderton:sha-0123456789012345678901234567890123456789"
export SITE_IMAGE="ghcr.io/poshjosh/traderton-site:sha-0123456789012345678901234567890123456789"
export NODE_ENV=staging
COMPOSE_PROFILES=migrate docker compose -f compose.yaml config --no-env-resolution --format json | jq -e -r '
  (.services.boundary | has("ports") | not) and
  .services.boundary.expose == ["8080"] and
  .services.caddy.image == "caddy:2-alpine" and
  (.services.caddy.ports | map(.published) | index("80") != null) and
  (.services.caddy.ports | map(.published) | index("443") != null) and
  (.services.postgres | has("ports") | not) and
  (.services.redis | has("ports") | not) and
  .services.migrate.environment.DATABASE_URL == "postgres://traderton:fixture@postgres:5432/traderton" and
  .services.migrate.environment.NODE_ENV == "staging" and
  (.services.migrate | has("env_file") | not) and
  .services.boundary.cap_drop == ["ALL"] and
  .services.boundary.security_opt == ["no-new-privileges:true"] and
  .services.boundary.mem_limit == "1073741824" and
  .services.boundary.cpus == 1 and
  .services.boundary.pids_limit == 256 and
  (.services.site | has("ports") | not) and
  .services.site.expose == ["80"] and
  .services.site.cap_drop == ["ALL"] and
  .services.site.cap_add == ["NET_BIND_SERVICE"] and
  (.services.site | has("env_file") | not) and
  (.services.caddy.depends_on.boundary.condition == "service_healthy") and
  (.services.caddy.depends_on.site.condition == "service_healthy")
' > /dev/null

if bash deploy-on-host.sh --confirm-staging invalid >/dev/null 2>&1; then
  echo 'Deploy accepted an unpinned release' >&2
  exit 1
fi
if bash deploy-on-host.sh --confirm-staging 0123456789012345678901234567890123456789 >/dev/null 2>&1; then
  echo 'Deploy accepted a non-staging host' >&2
  exit 1
fi
# S3 backup bucket (Terraform-managed): protected, private, versioned, backup-only IAM.
awk '/^resource "aws_s3_bucket" "backups"/{f=1} f&&/prevent_destroy = true/{ok=1} f&&/^}/{exit} END{exit !ok}' main.tf || {
  echo 'aws_s3_bucket.backups must keep lifecycle prevent_destroy = true' >&2
  exit 1
}
if grep -Eqi 's3:(\*|delete|putbucketpolicy|putlifecycle)|iam:\*' main.tf; then
  echo 'main.tf must not grant s3:Delete*/s3:* or broad IAM actions to the backup user' >&2
  exit 1
fi
# The only s3: actions/keys in main.tf are the backup ones.
unexpected_actions=$(grep -Eo 's3:[A-Za-z*]+' main.tf | sort -u | grep -Evx 's3:(PutObject|GetObject|AbortMultipartUpload|ListBucket|ListBucketMultipartUploads|prefix)' || true)
[[ -z "$unexpected_actions" ]] || { echo "main.tf grants unexpected s3 actions: ${unexpected_actions}" >&2; exit 1; }
grep -Fq 'backup_bucket_name = "traderton-${var.environment}-backups"' main.tf
grep -Fq 'block_public_acls       = true' main.tf
grep -Fq 'restrict_public_buckets = true' main.tf
grep -Fq 'status = "Enabled"' main.tf
grep -Fq 'sse_algorithm = "AES256"' main.tf
grep -Fq 'sensitive   = true' main.tf
grep -Fq 'source  = "hashicorp/aws"' main.tf
grep -Fq 'registry.terraform.io/hashicorp/aws' .terraform.lock.hcl
grep -Fq 'registry.terraform.io/hetznercloud/hcloud' .terraform.lock.hcl
grep -Fq 'backup_aws_region=${TF_BACKEND_REGION}' plan-apply.sh
grep -Fq 'backup_aws_region=${TF_BACKEND_REGION}' scripts/destroy.sh
# destroy.sh lifts prevent_destroy on the bucket too, but refuses to destroy a bucket automatically.
awk '/^resource "aws_s3_bucket" "backups"/{f=1} f&&/prevent_destroy = false/{ok=1} END{exit !ok}' scripts/destroy.sh
grep -Fq 'never destroys a backup bucket automatically' scripts/destroy.sh
# deploy.sh generates .env.backup.<env> from Terraform outputs without echoing secrets.
grep -Fq 'terraform_output -raw backup_secret_access_key 2>/dev/null' scripts/deploy.sh
grep -Fq 'assert_backup_uri_for_env "$TRADERTON_ENV" "$uri"' scripts/deploy.sh
if grep -Eq 'echo[^#]*\$\{?(secret|key_id)\b' scripts/deploy.sh; then
  echo 'deploy.sh must never echo the generated backup credentials' >&2
  exit 1
fi
echo 'Offline staging guards passed'