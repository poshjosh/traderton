# traderton

## Development

```sh
docker compose up --build
```

## Environments

| Environment | Status | Notes |
| --- | --- | --- |
| production (`api.traderton.com`, `traderton.com`) | Running, the only provisioned environment | Nightly Postgres/Redis backups to S3 bucket `traderton-production-backups` (Terraform-managed; `scripts/deploy.sh` generates `.env.backup.production` from the Terraform outputs). |
| staging | **Not provisioned since 2026-12-05.** VM and data volume were destroyed on purpose with `infra/hetzner/scripts/destroy.sh`. | `staging.tfvars`, `.env.staging` and the Terraform workspace/state key were kept. To re-create, follow [`infra/hetzner/docs/setup.md`](./infra/hetzner/docs/setup.md) (`bash plan-apply.sh --env staging`) and the herobids runbook `infra/hetzner/docs/runbooks/recreate-staging.md` (herobids repo). Staging has `backup_bucket_enabled = false` and starts with empty data. |
