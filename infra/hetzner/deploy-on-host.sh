#!/usr/bin/env bash
# deploy-on-host.sh — runs ON the target VM (NOT from your laptop). Performs
# the actual compose lifecycle: verifies host/marker + root, derives DATABASE_URL
# and the pinned BOUNDARY_IMAGE, `docker login ghcr.io`, pulls, migrates, starts
# boundary + caddy, and waits for readiness.
#
# This is uploaded to the VM by the LOCAL entrypoint `scripts/deploy.sh` and
# invoked there as `./deploy-on-host.sh --confirm-<env> <sha>`. Do NOT run it
# directly from your laptop — it self-guards on the host marker and will refuse.
#
# Local deploy flow: `scripts/deploy.sh` (laptop) → uploads this file → SSHes in
# → runs `./deploy-on-host.sh --confirm-<env> <sha>` on the VM.
set -euo pipefail

cd "$(dirname "$0")"
if [[ $# != 2 || ! "$1" =~ ^--confirm-(staging|production)$ ]]; then
  echo 'Usage: deploy.sh --confirm-staging|--confirm-production <40-character release SHA>' >&2
  exit 2
fi
env="${1#--confirm-}"
release_sha=$2
[[ "$release_sha" =~ ^[0-9a-f]{40}$ ]] || { echo 'Release must be a full lowercase commit SHA' >&2; exit 2; }
[[ -f "/etc/traderton-${env}/host-marker" && "$(hostname -s)" == "traderton-${env}" ]] || { echo "Not the Traderton ${env} VM" >&2; exit 1; }
[[ $(id -u) == 0 ]] || { echo "Run as root on the ${env} VM" >&2; exit 1; }
[[ -f ".env.${env}" && $(stat -c %a ".env.${env}") == 600 && $(stat -c %u ".env.${env}") == 0 ]] || { echo "Provide root-owned .env.${env} (mode 600)" >&2; exit 1; }
for key in POSTGRES_PASSWORD REDIS_URL BOUNDARY_CONSUMER_ID BOUNDARY_KEY_ID BOUNDARY_SIGNING_SECRET CREDENTIAL_ENCRYPTION_KEY GHCR_USERNAME GHCR_TOKEN; do
  grep -Eq "^${key}=.+" ".env.${env}" || { echo "Missing $key in .env.${env}" >&2; exit 1; }
done

# Backups are part of every deploy: refuse to install and enable timers that
# cannot work. .env.backup must be root-owned mode 600 and must name this
# environment's own S3 prefix (BACKUP_S3_URI must end with /<env>).
[[ -f .env.backup && $(stat -c %a .env.backup) == 600 && $(stat -c %u .env.backup) == 0 ]] || { echo "Provide root-owned .env.backup (mode 600) for the ${env} backups; upload it with scripts/deploy.sh (local .env.backup.${env})" >&2; exit 1; }
# Same validation as backup.sh at run time, and the same read: the file is
# sourced in a subshell (read_backup_s3_uri), not sed-parsed.
source ./backup-env.sh
backup_s3_uri=$(read_backup_s3_uri .env.backup) || { echo 'Could not read .env.backup' >&2; exit 1; }
assert_backup_uri_for_env "$env" "$backup_s3_uri" || exit 1
unset backup_s3_uri
# Fail the deploy now, before any unit is installed, if the pinned aws-cli
# image (same variable and default as backup-job.sh) cannot be pulled: the
# backup timers would otherwise fail at 02:00. The image reference is not a secret.
backup_aws_cli_image=$(read_backup_setting .env.backup BACKUP_AWS_CLI_IMAGE) || { echo 'Could not read .env.backup' >&2; exit 1; }
backup_aws_cli_image=${backup_aws_cli_image:-amazon/aws-cli:2.32.29}
docker pull "$backup_aws_cli_image" >/dev/null || { echo "Could not pull the backup aws-cli image '${backup_aws_cli_image}'; refusing to deploy before installing any unit" >&2; exit 1; }
unset backup_aws_cli_image
# Materialize the fixed-name files compose.yaml expects (./.env, ./Caddyfile)
# from the uploaded per-env files. A copy, not a symlink, so the materialized
# files survive even if the source is later removed. chmod 600 is applied to
# the materialized .env (not just the source) to preserve the same
# root-only-readable guarantee compose.yaml's env_file: .env relies on.
cp ".env.${env}" .env
chmod 600 .env
cp "Caddyfile.${env}" Caddyfile

ghcr_username=$(sed -n 's/^GHCR_USERNAME=//p' .env)
[[ "$ghcr_username" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo 'GHCR_USERNAME must be a lowercase ghcr.io owner' >&2; exit 1; }
# Derive the full boundary image reference from the owner + release SHA tag
# (the build-push workflow tags each commit as ghcr.io/<owner>/traderton:sha-<commit>,
# which is unique and immutable — no separate digest pin needed).
boundary_image="ghcr.io/${ghcr_username}/traderton:sha-${release_sha}"
# The public static site image is tagged with the SAME commit SHA by the
# build-push workflow (ghcr.io/<owner>/traderton-site:sha-<commit>).
site_image="ghcr.io/${ghcr_username}/traderton-site:sha-${release_sha}"
# Derive DATABASE_URL from POSTGRES_PASSWORD (URL-encode the password).
postgres_password=$(sed -n 's/^POSTGRES_PASSWORD=//p' .env)
encoded_password=$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$postgres_password")
database_url="postgres://traderton:${encoded_password}@postgres:5432/traderton"
unset postgres_password encoded_password
encryption_key=$(sed -n 's/^CREDENTIAL_ENCRYPTION_KEY=//p' .env)
[[ "$encryption_key" =~ ^[0-9a-fA-F]{64}$ ]] || { echo 'CREDENTIAL_ENCRYPTION_KEY must be 64 hex characters' >&2; exit 1; }
unset encryption_key

# TLS model: confirm UFW allows 80 and 443 (Caddy terminates TLS; the boundary
# is reachable only via Caddy on the compose network, never directly).
for port in 80 443; do
  ufw status | grep -Eq "${port}/tcp[[:space:]]+ALLOW" || { echo "UFW ${port}/tcp allow is absent" >&2; exit 1; }
done
bash ./mount-data.sh
for port in 80 443; do
  ufw status | grep -Eq "${port}/tcp[[:space:]]+ALLOW" || { echo "UFW ${port}/tcp allow is absent" >&2; exit 1; }
done
# Unit files are templates (@ENV@ placeholder); render them for this env so
# the installed paths always match /opt/traderton/<env>.
render_unit() {
  local source_file=$1 rendered
  [[ -s "$source_file" ]] || { echo "Unit template ${source_file} is missing or empty" >&2; exit 1; }
  # Render to a temp file and install atomically: a failed render must never
  # truncate a unit that is already installed.
  rendered=$(mktemp)
  if ! sed "s/@ENV@/${env}/g" "$source_file" > "$rendered" || [[ ! -s "$rendered" ]]; then
    rm -f "$rendered"
    echo "Failed to render ${source_file}" >&2
    exit 1
  fi
  install -m 0644 "$rendered" "/etc/systemd/system/${source_file}" || { rm -f "$rendered"; exit 1; }
  rm -f "$rendered"
}
render_unit traderton-data.service
install -d -m 0755 /etc/systemd/system/docker.service.d
install -m 0644 docker-data.conf /etc/systemd/system/docker.service.d/traderton-data.conf
systemctl daemon-reload
systemctl enable --now traderton-data.service
# Export the derived values so compose interpolation sees them.
export BOUNDARY_IMAGE="$boundary_image"
export SITE_IMAGE="$site_image"
export DATABASE_URL="$database_url"
docker compose --env-file .env config --quiet
# Authenticate to ghcr.io so the private boundary + site images can be pulled.
ghcr_token=$(sed -n 's/^GHCR_TOKEN=//p' .env)
printf '%s' "$ghcr_token" | docker login ghcr.io -u "$ghcr_username" --password-stdin
unset ghcr_username ghcr_token
docker compose --env-file .env pull postgres redis boundary site caddy
docker compose --env-file .env up -d postgres redis
docker compose --env-file .env --profile migrate run --rm migrate
# Record the intended release before the new image runs. If readiness below
# fails, the record is overwritten with an explicit failed marker so a stale
# success is never left claiming a release that did not come up.
printf '%s\n' "$release_sha" > "/etc/traderton-${env}/release-sha"
printf '%s\n' "$boundary_image" > "/etc/traderton-${env}/image-digest"
docker compose --env-file .env up -d boundary
ready=false
# 60 x 2s = 120s, covering the boundary healthcheck budget (20 retries x 5s = 100s)
# so a container that only just satisfies its own healthcheck is still observed ready.
for attempt in {1..60}; do
  if docker compose --env-file .env exec -T boundary node -e "fetch('http://localhost:8080/health/ready').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"; then
    ready=true
    break
  fi
  sleep 2
done
if [[ "$ready" != true ]]; then
  printf 'failed\n' > "/etc/traderton-${env}/release-sha"
  printf 'failed\n' > "/etc/traderton-${env}/image-digest"
  echo 'Boundary did not become ready' >&2
  exit 1
fi
# Bring up the public static site, then Caddy (TLS on 80/443) now that the
# boundary is healthy. Caddy depends_on both boundary + site being healthy.
docker compose --env-file .env up -d site
docker compose --env-file .env up -d caddy
# Units run scripts via /bin/bash, so the exec bit does not matter; set it anyway.
chmod 0755 mount-data.sh backup.sh backup-job.sh backup-alert.sh backup-health.sh check-backup-success.sh
for unit in traderton-backup.service traderton-backup-alert.service traderton-backup.timer traderton-backup-health.service traderton-backup-health.timer; do
  render_unit "$unit"
done
systemctl daemon-reload
systemctl enable --now traderton-backup.timer
systemctl enable --now traderton-backup-health.timer

echo "[✓] on-host deploy complete — boundary ready, site + caddy up, backups enabled (release ${release_sha})"