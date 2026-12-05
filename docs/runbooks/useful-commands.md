# Traderton useful commands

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