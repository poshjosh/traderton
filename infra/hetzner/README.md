# Traderton — Hetzner Infrastructure

Deployment and operations infrastructure for Traderton's external trading
boundary, provisioned on Hetzner Cloud. Traderton owns its own VM, firewall and
data volume with **no dependency on Herobids Terraform state**; the two meet
only at a URL (`TRADERTON_BOUNDARY_URL`), HMAC-authenticated over HTTPS.

This README is a reference to the directory and its entry points. For the
end-to-end runbook, follow [`docs/setup.md`](./docs/setup.md).

## What's here

| Artifact | Purpose |
| --- | --- |
| `main.tf`, `backend.tf`, `environment.tfvars.example` | Terraform: Hetzner VM, firewall, data volume; S3 remote state + DynamoDB locking. Environment selected by `--env`, which picks `<env>.tfvars`, the workspace, and state key `traderton/<env>/terraform.tfstate`. |
| `plan-apply.sh` | `init` → `workspace` (select or create) → `plan` (review) → `apply`, with an interactive confirm + `--yes`. Mirrors Herobids `provision.sh`; only extra guard is a bold warning when the plan DESTROYS resources. |
| `scripts/destroy.sh` | Tears down one environment: `--env staging\|production` is required (no default); `init` → `workspace select` (never creates) → `plan -destroy -out` (mode 600 under the env's `TF_DATA_DIR`, pinned with `-var environment=<env>`) → the plan is checked (exactly 5 deletions incl. volume `traderton-<env>-data`, else abort) → type the env name and the data volume name → `apply` of that exact plan → warns if `state list` is not empty. Temporarily lifts `prevent_destroy` on the data volume via `zz_destroy_override.tf`; a leftover override makes `destroy.sh` and `plan-apply.sh` refuse to run until deleted. An explicit `--backend-env-file` must exist. **Permanently deletes the Postgres/Redis volume.** Production needs `--i-understand-this-is-production`; `--yes` is staging-only. Keeps the empty workspace and S3 state. |
| `scripts/deploy.sh` | Local helper: resolves the VM IP via `terraform_output -raw public_ip` (`scripts/_ssh_opts.sh`; read-only, never creates a workspace), scp's the runtime files + `.env.<env>` + the per-env backup file (`.env.backup.<env>`, uploaded as `.env.backup`), then runs the on-host deploy. |
| `deploy-on-host.sh` | Runs **on the VM**: verifies host/marker, refuses to continue without a root-owned mode-600 `.env.backup` (or one whose `BACKUP_S3_URI` is not an `s3://` URI ending in `/<env>`), renders the `@ENV@` systemd unit templates, `docker login ghcr.io`, pulls the pinned aws-cli backup image (hard-fails before installing any unit if it cannot), pulls and starts Postgres/Redis/boundary, applies migrations, checks readiness. |
| `compose.yaml`, `Caddyfile.staging` | Runtime stack: Postgres/Redis/boundary + Caddy TLS (port 80/443). The boundary publishes no host port — reachable only through Caddy. |
| `cloud-init.sh.tftpl` | First-boot provisioning: Docker, Compose, UFW (22/80/443). |
| `backup-env.sh`, `backup.sh`, `backup-job.sh`, `backup-alert.sh`, `backup-health.sh`, `*.service`, `*.timer` | Daily Postgres/Redis backup uploaded to AWS S3 (AWS CLI run from a pinned docker image, size-verified before the success marker is touched) + SMTP alerts (syslog fallback when no sendmail) + freshness checks. `backup-env.sh` derives the env from the host marker + hostname; units are `@ENV@` templates rendered by `deploy-on-host.sh`. One S3 prefix (`.../<env>`) per env; retention is a bucket lifecycle rule. Restore: [`docs/restore-backup.md`](./docs/restore-backup.md). |
| `.env.*.example` | Committed templates for `.env.terraform`, `.env.<env>` (`.env.environment.example`), `.env.backup.<env>` (`.env.backup.environment.example`; `.env.backup.example` is the on-host name) (real values are gitignored). |
| `tests/` | Offline guards (`offline-guards.sh`), plus `terraform test` and Python unit tests. |

## Workflow at a glance

First time setup

- Follow the instructions in `infra/hetzner/docs/setup.md`

Routine flow

- **Image** — pushed to ghcr.io automatically on push to `main` (`.github/workflows/build-push.yml`). No manual build.
- **Deploy** — `bash scripts/deploy.sh --env staging` (`docs/setup.md` "Phase 5"). With no `--release-sha`, the script waits for CI to build-and-push `origin/main`, then deploys that SHA; pass `--release-sha <sha>` to skip the wait and re-deploy an already-built commit.
- **Wire Herobids** — set `TRADERTON_BOUNDARY_URL` + matching HMAC creds (`docs/setup.md` "Phase 3 — Wire them together").

## Environment model

Everything is environment-driven via `--env <staging|production>`; there is no
per-environment subdirectory. The same `main.tf`/`compose.yaml`/`Caddyfile`
serve every environment, differing only through `<env>.tfvars` and the runtime
`.env.*` files. See [`docs/setup.md`](./docs/setup.md) for the exact inputs.

Terraform's local data dir is per environment as well: `plan-apply.sh` and
`terraform_output` use `infra/hetzner/.terraform-envs/<env>/` (gitignored),
never the shared `.terraform/`. The S3 key is fixed at `init` time, and `init`
rejects a workspace selection left over from the other env. For a manual
session, use the same dir, e.g.
`TF_DATA_DIR=.terraform-envs/staging terraform output -raw public_ip` after a
`plan-apply.sh --env staging` run.

## Variables

See `environment.tfvars.example` for the full, commented set. Key inputs:
`environment`, `location`, `server_type`, `ssh_public_key`, `api_hostname`,
`site_hostname`, `data_volume_size_gb`.

## Local checks

Run before considering infra changes complete (no remote backend or cloud access):

```sh
terraform -chdir=infra/hetzner fmt -check
terraform -chdir=infra/hetzner validate -no-color
terraform -chdir=infra/hetzner test -no-color
bash infra/hetzner/tests/offline-guards.sh
bash infra/hetzner/tests/terraform-env-isolation.sh
python3 -m unittest discover -s infra/hetzner/tests -p 'test_*.py'
```

`validate`/`test` need the Hetzner provider schema; a local-only
`terraform init -backend=false` against an existing provider cache is
sufficient. Never use a remote-backend init as a substitute for an approved
infrastructure change. Offline checks do not establish real project/zone/route
compatibility — a reviewed plan and live verification remain mandatory before
any apply or deploy.
