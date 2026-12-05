# Traderton useful commands
> **Stale (2026-12-05):** staging was destroyed on purpose and is not provisioned. The staging IP and every staging command below are kept for when staging is re-created (new IP then, see `infra/hetzner/docs/setup.md`). Only production is running.


- staging ip = 2.28.19.89
- production ip = 2.31.19.195

Outputs:

api_url = "https://api.traderton.com"
backup_access_key_id = <redacted>
backup_aws_region = "us-east-1"
backup_s3_uri = "s3://traderton-production-backups/traderton/production"
backup_secret_access_key = <sensitive>
data_volume_id = "107068215"
public_ip = "2.31.19.195"
site_url = "https://traderton.com"

## Integration tests

### staging

```sh
infra/hetzner/scripts/deploy.sh --env staging  # or --env production

curl https://api.staging.traderton.com/health/ready  # production: api.traderton.com
```

```sh
# BOUNDARY_RESOLVE_IP is required when a machine's outbound DNS is broken
# (Zscaler etc.) — it pins api.staging.traderton.com to the VM IP so Node's
# fetch can reach it (mirror of `curl --resolve`). Omit it on a machine with
# working DNS.
BOUNDARY_RESOLVE_IP=2.28.19.89 scripts/shell/tests/run-live-boundary.sh --env-file infra/hetzner/.env.staging
```

```sh
ssh -i ~/.ssh/traderton_deploy_staging_key root@2.28.19.89 \
  'cd /opt/traderton/staging && docker compose --env-file .env.staging logs --tail=80 boundary'
```

### local

```sh
cd /Users/chinomso.ikwuagwu/dev_ai/traderton
POSTGRES_HOST_PORT=5435 REDIS_HOST_PORT=6381 \
scripts/shell/ops/release.sh <version> --all
```

```sh
BOUNDARY_BASE_URL=http://localhost:8080 scripts/shell/tests/run-live-boundary.sh --env-file .env
```

## ssh into remote server

```sh
ssh -i ~/.ssh/traderton_deploy_staging_key root@2.28.19.89 \
  'cd /opt/traderton/staging && docker compose --env-file .env.staging logs --tail=80 boundary'
```  

## Production backup verification
Commands from `infra/hetzner/docs/restore-backup.md` (run on the production VM as root, via ssh). Nightly backups go to S3 bucket `traderton-production-backups`.
```sh
# run a backup now (same path as the nightly timer)
systemctl start traderton-backup.service
journalctl -u traderton-backup.service --no-pager | tail
# success marker (fresh mtime after a good run)
ls -l /srv/traderton/backup-last-success
# list objects in S3 with the aws-cli docker image (do not echo .env.backup)
cd /opt/traderton/production
set -a; source .env.backup; set +a
aws_cli() { docker run --rm -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_DEFAULT_REGION -v /srv/traderton/restore-test:/data "${BACKUP_AWS_CLI_IMAGE:-amazon/aws-cli:2.32.29}" "$@"; }
mkdir -p /srv/traderton/restore-test
aws_cli s3 ls "${BACKUP_S3_URI%/}/" --recursive
```
Restore into a scratch `postgres:16` and clean up: see `restore-backup.md` steps 2 to 5.
