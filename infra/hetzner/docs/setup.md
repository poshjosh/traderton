# Setup Infrastructure

This guide provisions and deploys a Traderton VM on Hetzner Cloud. It works for
**any environment**; substitute `<env>` with `staging` or `production`
throughout. Each environment has its own Terraform workspace, its own
`<env>.tfvars`, its own S3 state key (`traderton/<env>/terraform.tfstate`), and
its own `.env.<env>` runtime secrets file.

> **Status (2026-12-05):** only **production** is provisioned. Staging was
> destroyed on purpose with `scripts/destroy.sh` (see [Teardown](#teardown));
> `staging.tfvars`, `.env.staging` and the staging Terraform workspace/state key
> were kept, so staging can be re-created by following this guide with
> `<env>` = `staging` (also see the herobids runbook
> `infra/hetzner/docs/runbooks/recreate-staging.md`). `staging.tfvars` has
> `backup_bucket_enabled = false`, so staging is created without a backup
> bucket unless you flip it to `true`; its data starts empty.

> Resource identifiers in `main.tf` are literally named `*.staging`
> (`hcloud_server.staging`, etc.) for historical reasons. That is only the
> Terraform address — the actual Hetzner resources are named and labelled per
> environment (`traderton-<env>`, `environment=<env>`). Do not be alarmed by the
> `.staging` suffix when provisioning production.

## Phase 0 - Prerequisites

- **Own the domain** (or have DNS access to it): e.g. `traderton.com`. You'll add A (and optionally AAAA) records later. Note that DNS changes may require access you don't have locally — if so, Phase 4 becomes a hand-off to whoever controls the zone.

- **Install the tools** if you don't have them: `terraform`, `jq`, `python3`, `docker`, `dig`, and `pnpm`. Check with `terraform -version`, `jq --version`, etc. (macOS: `brew install terraform jq python3 docker`.)

- **Get a Hetzner Cloud API token** (Hetzner Console → Security → API Tokens). You can use one token for multiple repos, if they are in the same hetzner account/project.

- **Get AWS S3 credentials** for Terraform state: an S3 bucket name, an AWS access key + secret, and a DynamoDB table (optional but recommended) name for state locking. Multiple repos can share the same bucket/table, if they use different state keys.

- **Hetzner Primary IP quota.** Each VM consumes 2 Primary IPs (one IPv4, one IPv6). If the project is near its Primary IP limit, provisioning fails with `Primary IP limit exceeded`. Free unused Primary IPs (or raise the quota) before provisioning.

## Phase 1 - Environment files

- **Create the Terraform/backend environment file.** Copy `infra/hetzner/.env.terraform.example` → `.env.terraform`, fill in the values. This file holds `HCLOUD_TOKEN` plus the S3 backend credentials (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `TF_BACKEND_BUCKET`, `TF_BACKEND_REGION`, `TF_BACKEND_DYNAMODB_TABLE`). `plan-apply.sh` and `scripts/deploy.sh` source it automatically; you do **not** put the Hetzner token or backend creds in `*.tfvars`.

  ```sh
  cd traderton/infra/hetzner
  set -a; source .env.terraform; set +a   # if you ever need the vars in your own shell
  ```

- **Create the runtime secrets file.** Copy `infra/hetzner/.env.environment.example` → `.env.<env>` (e.g. `.env.production`) and fill in the runtime secrets. There is no `.env.<env>.example`; `.env.environment.example` is the single committed template for every environment. It carries `POSTGRES_PASSWORD`, `REDIS_URL`, `BOUNDARY_CONSUMER_ID`, `BOUNDARY_KEY_ID`, `BOUNDARY_SIGNING_SECRET`, `CREDENTIAL_ENCRYPTION_KEY`, `NODE_ENV`, and `GHCR_USERNAME`/`GHCR_TOKEN`. Set `NODE_ENV=<env>` (the template defaults to `staging`). `scripts/deploy.sh` uploads this file to the VM as `.env.<env>` (mode 600).

- **(For deploy, Phase 5) the backup env file is normally generated.** `scripts/deploy.sh` writes `.env.backup.<env>` (mode 600) from the Terraform outputs of the S3 backup bucket that `plan-apply.sh` created, if the file does not exist; see [Backup bucket](#backup-bucket). An existing `.env.backup.<env>` always wins and is never overwritten, so you can still create it by hand from `.env.backup.environment.example` (`BACKUP_S3_URI` must be `s3://<bucket>/<prefix>/<env>`: lowercase `s3://`, non-empty bucket, no `//`, at most one trailing slash, ends with `/<env>`; use a dedicated backup IAM key, not the Terraform-state credentials). `scripts/deploy.sh` uploads it as `.env.backup` (production never falls back to a shared file; a plain local `.env.backup` is only a warned, deprecated fallback for staging and is used before generation), and the on-host deploy hard-fails without a root-owned mode-600 `.env.backup`, or if `BACKUP_S3_URI` does not end in `/<env>` or names the other env (`backup.sh` re-checks this on every run). Hosts have no sendmail; without one, alerts only reach syslog.

## Phase 2 - Generate deploy key and use in tfvars

### Step 1: Generate the SSH key pair (on your local machine)

Use an environment-specific key so staging and production never share a private
key:

```sh
ssh-keygen -t ed25519 -C "traderton-deploy-<env>" -f ~/.ssh/traderton_deploy_<env>_key -N ""
```

This creates:
- `~/.ssh/traderton_deploy_<env>_key`      (private — used to SSH into the VM)
- `~/.ssh/traderton_deploy_<env>_key.pub`  (public — pasted into `<env>.tfvars`)

For example, production uses `~/.ssh/traderton_deploy_production_key`.

### Step 2: Create the Terraform variables file

Copy `infra/hetzner/environment.tfvars.example` → `infra/hetzner/<env>.tfvars`,
then fill in values, including `ssh_public_key`, `api_hostname`, and
`site_hostname` for that environment.

Get the public key you generated and paste it into `<env>.tfvars` as
`ssh_public_key`:

```sh
cat ~/.ssh/traderton_deploy_<env>_key.pub
```

## Phase 3 - Provision the VM

Provision (init backend → select/create the `<env>` workspace → plan → review →
apply):

```sh
cd traderton/infra/hetzner
bash plan-apply.sh --env <env>
# review the plan output; answer 'y' to apply (or pass --yes for automation)
```

This creates (or completes) the SSH key, firewall, VM, data volume, the volume
attachment and, unless `backup_bucket_enabled = false`, the S3 backup bucket with
its backup-only IAM user (see [Backup bucket](#backup-bucket)).

**Review the plan before confirming.** On a first full provision you expect
roughly `5 to add, 0 to destroy` (14 with the backup bucket: 9 more AWS resources: bucket, public access block, versioning, encryption, lifecycle configuration, TLS-only bucket policy, IAM user, IAM user policy, access key). On a **resumed** provision (some resources
already exist from an earlier partial apply) you'll see fewer adds and
`0 to destroy` — e.g. only `hcloud_server.staging` and
`hcloud_volume_attachment.data`. If the plan proposes to **destroy or replace**
the existing SSH key, firewall, or data volume, **stop** — the data volume has
`prevent_destroy = true` and losing it means losing Postgres/Redis data.

Get the public IP (use `-raw` to get an unquoted value you can pass to `dig`,
`scp`, etc.):

```sh
# from infra/hetzner; plan-apply.sh keeps each env's Terraform data dir in .terraform-envs/<env>
TF_DATA_DIR=.terraform-envs/<env> terraform output -raw public_ip
```

## Backup bucket
Terraform creates the backup storage, so no manual AWS setup is needed (when `backup_bucket_enabled` is true, the default):
- `aws_s3_bucket.backups` named `traderton-<env>-backups` (`prevent_destroy`), public access fully blocked, versioning on, SSE-S3 (AES256), a bucket policy denying non-TLS requests (`aws:SecureTransport = false`; the backup user uses https), and lifecycle rules on the prefix `traderton/<env>/`: objects expire `backup_retention_days` (default 35) days after upload, noncurrent versions are removed one day later (so data is gone about N+1 days after upload), expired delete markers are cleaned up by a second rule, and incomplete multipart uploads are aborted after 7 days.
- IAM user `traderton-<env>-backup` with an inline policy allowing only `s3:PutObject`, `s3:GetObject`, `s3:AbortMultipartUpload` on `traderton/<env>/*`, `s3:ListBucket` limited to that prefix, and `s3:ListBucketMultipartUploads`. There is no delete permission and no access to other buckets or the other env's prefix.
- The AWS key in `.env.terraform` (same account as the state bucket) must be allowed to create buckets and IAM users.

How `.env.backup.<env>` gets made: when `scripts/deploy.sh --env <env>` finds no local `.env.backup.<env>`, it reads the outputs `backup_s3_uri`, `backup_aws_region`, `backup_access_key_id` and `backup_secret_access_key` (read-only, the env's own `TF_DATA_DIR`, never creates a workspace) and writes the file with mode 600, plus blank `ALERT_*` keys to fill in if you want email alerts. Secrets are never printed. If the outputs are empty (bucket disabled, or `plan-apply.sh` has not been run yet) it stops with a message to run `bash plan-apply.sh --env <env>` or to create the file by hand. `staging.tfvars` currently sets `backup_bucket_enabled = false` (staging is not provisioned), so a re-created staging has no bucket and `deploy.sh --env staging` stops until you flip it to `true` and re-run `plan-apply.sh --env staging` or create `.env.backup.staging` by hand.

Region: `plan-apply.sh` and `scripts/destroy.sh` pass `-var backup_aws_region=$TF_BACKEND_REGION` so backups sit in the state bucket's region. Set `BACKUP_AWS_REGION` in the shell to override; with neither set, the var file or the default (`us-east-1`) applies. The rule is: `BACKUP_AWS_REGION`, then `TF_BACKEND_REGION`, then the var file/default. Changing the region of an existing bucket would replace it, which `prevent_destroy` blocks on purpose.

Secret in state: the IAM access key secret is stored in the Terraform state (the output is marked sensitive, which only hides it from CLI output). Keep the state bucket private and encrypted and limit who can read it. The key can write and read backups but cannot delete them.

Teardown: `scripts/destroy.sh` refuses to destroy a backup bucket automatically. If the plan contains it, the script lists the actual resource addresses and aborts. `staging.tfvars` has `backup_bucket_enabled = false`, so a staging teardown plan does not contain a bucket. Production's bucket `traderton-production-backups` is never destroyed by the script. Decide what to do with the backups, empty the bucket (all object versions) and remove it deliberately, or `terraform state rm` the aws backup resources to keep it, then re-run.

## Phase 4 - Setup Domain Records (A and AAAA)

DNS for `traderton.com` is managed on AWS Route 53. If you do not have Route 53
API access locally, this phase is a **hand-off**: report the exact records
below to whoever controls the zone. Do not skip it — Caddy's automatic TLS
issuance and the Phase 5 `/health/ready` check both require `api_hostname` to
resolve to the VM.

### Check who serves the zone

```sh
dig NS traderton.com +short
# ns-49.awsdns-06.com.  ns-664.awsdns-19.net.  (Route 53)
```

### Add DNS A records

Point both hostnames from `<env>.tfvars` at the Phase 3 public IP:

- `api.traderton.com`  → `A` → `<public_ip>`   (production API)
- `traderton.com`      → `A` → `<public_ip>`   (production site)

For staging the hostnames are `api.staging.traderton.com` and
`staging.traderton.com` instead.

Optional: add `AAAA` records to the VM's public IPv6
(`terraform state show hcloud_server.staging | grep ipv6_address`) if you want
IPv6.

After the records propagate, verify:

```sh
dig @8.8.8.8 api.traderton.com +short   # expect the <public_ip>
dig @8.8.8.8 traderton.com     +short
```

An empty result means the record is not yet live — TLS and the readiness check
will fail until it resolves.

## Phase 5 - Deploy

The deploy scripts are parameterised by `<env>` end to end: `scripts/deploy.sh`
uploads `.env.<env>` and `Caddyfile.<env>` under their real names, then
`deploy-on-host.sh` (on the VM) copies them to fixed names (`.env`,
`Caddyfile`) before running `docker compose`, so `compose.yaml` itself never
needs to know which environment it's running in. `cloud-init.sh.tftpl` takes
an `environment` template variable for the marker/opt paths; the VM hostname
itself comes from `hcloud_server.staging`'s `name = "traderton-${var.environment}"`
attribute, not from cloud-init. Both staging and production can be deployed
with the same commands below.

> **Changing `cloud-init.sh.tftpl` or any Terraform variable that feeds it
> forces a VM replacement.** `user_data` is immutable on Hetzner and there is
> no `ignore_changes` rule on `hcloud_server.staging`, so the next
> `plan-apply.sh` after such a change destroys and recreates the server. The
> data volume (`hcloud_volume.data`) has `prevent_destroy = true` and is
> reattached to the new server automatically — Postgres/Redis data survives —
> but anything else on the VM's root disk (e.g. Caddy's TLS cache under
> `caddy_data`/`caddy_config`, which are Docker volumes and also survive, but
> any non-volume state does not) is lost. The public IP is often — but not
> guaranteed to be — reused by Hetzner; re-run Phase 4's `dig` check after a
> replacement to confirm the A records still point at the right IP, and clear
> the stale SSH host key before connecting:
> ```sh
> ssh-keygen -R <public_ip>
> ```

- **Set `GHCR_USERNAME` and `GHCR_TOKEN` in `.env.<env>`** to a GitHub token with `read:packages` scope, so `deploy-on-host.sh` can `docker login ghcr.io` and pull the private image. See the "Image Build And Registry" section of `traderton/infra/hetzner/README.md`.

- **Set `NODE_ENV` correctly in `.env.<env>`** — it must be `production` for the production environment (not `staging`). `deploy-on-host.sh` hard-fails if any of these eight keys is missing or empty: `POSTGRES_PASSWORD`, `REDIS_URL`, `BOUNDARY_CONSUMER_ID`, `BOUNDARY_KEY_ID`, `BOUNDARY_SIGNING_SECRET`, `CREDENTIAL_ENCRYPTION_KEY` (64 hex chars), `GHCR_USERNAME`, and `GHCR_TOKEN` (the last two are the same credentials as the previous bullet). `NODE_ENV` itself is consumed as the config overlay, not in that hard-fail check — but it must still be correct for the environment.

  **Verify `CREDENTIAL_ENCRYPTION_KEY` locally before deploying** — a wrong value only surfaces as a VM-side failure after the upload, costing a full round trip:
  ```sh
  val=$(sed -n 's/^CREDENTIAL_ENCRYPTION_KEY=//p' infra/hetzner/.env.<env>)
  [[ ${#val} -eq 64 && "$val" =~ ^[0-9a-fA-F]+$ ]] && echo OK || echo "BAD: not 64 hex chars"
  ```
  Generate a fresh one with `openssl rand -hex 32`. This key must stay stable
  once set — rotating it makes previously stored venue credentials
  undecryptable.

- **Commit any changes, then push to main.** (If `origin/main` already contains the commit you intend to deploy, no push is needed — the image for that SHA is already built.)

- **Wait** for the build-and-push action to succeed: https://github.com/poshjosh/traderton/actions — this produces the image tag `ghcr.io/<owner>/traderton:sha-<commit>`.

- **Get the git commit full SHA** (40 hex chars):

```sh
cd /Users/chinomso.ikwuagwu/dev_ai/traderton
git rev-parse origin/main
```

- **Deploy the runtime on the VM.** From your laptop:

```sh
cd traderton/infra/hetzner
bash scripts/deploy.sh --env <env>
# or pin a known-built commit: bash scripts/deploy.sh --env <env> --release-sha <40-hex-sha>
```

It resolves the VM IP via `terraform_output -raw public_ip` (env's own data dir, read-only), copies the runtime
files + `.env.<env>` (mode 600) + `.env.backup` (from `.env.backup.<env>`) to `/opt/traderton/<env>` over
SSH, then runs the on-VM `./deploy-on-host.sh --confirm-<env> <sha>`.

- **Verify Traderton is up.** Once DNS resolves and Caddy has issued TLS, using
  that environment's `api_hostname` (production: `api.traderton.com`; staging:
  `api.staging.traderton.com`):

```sh
curl https://<api_hostname>/health/ready -v
```

Expect HTTP 200. Before DNS is live you can bypass it with `--resolve`:

```sh
curl --resolve "<api_hostname>:443:<public_ip>" https://<api_hostname>/health/ready -v
# note: TLS will only succeed once Caddy has issued a cert, which itself needs
# public DNS pointing at the VM, so --resolve is mainly a post-DNS sanity check.
```

> If a deploy fails with an unexpected/stale-looking value in `.env.<env>` even
> after you've just fixed it locally, re-run from a **fresh shell** (don't
> reuse a long-running terminal/background job started before the fix) — a
> stale shell can re-upload a cached copy of the file instead of what's
> actually on disk now.

Optional live boundary test (staging only; staging is not provisioned since 2026-12-05, re-create it first):

```sh
scripts/shell/tests/run-live-boundary.sh --env-file infra/hetzner/.env.staging
```

## Teardown

Destroy one environment (server, firewall, SSH key, data volume and attachment):

```sh
# from infra/hetzner; --env is required, there is no default
bash scripts/destroy.sh --env staging --var-file staging.tfvars --backend-env-file .env.terraform
```

- Nothing needs to be stopped on the traderton side first. Terraform deletes the VM and its containers with it.
- The data volume `traderton-<env>-data` (Postgres and Redis) is **deleted permanently**. Take and verify a backup first if you need the data.
- The script asks you to type the env name and then the volume name. `--yes` skips both and works for staging only. Production needs `--i-understand-this-is-production` and always prompts.
- The var file must have a top-level `environment = "<env>"` line (not nested or commented); a mismatched file is refused. The script also passes `-var environment=<env>` and ignores `TF_VAR_environment`.
- The destroy is planned once (`plan -destroy -out`, mode 600) and that exact plan is applied. The script aborts before prompting unless the plan deletes exactly 5 resources, including `traderton-<env>-data`; if the plan contains other resources (for example the S3 backup bucket) it lists their addresses and counts and aborts, and a backup bucket is never destroyed automatically (see [Backup bucket](#backup-bucket)). It warns if `terraform state list` is not empty afterwards.
- A leftover `zz_destroy_override.tf` (interrupted run) makes both `destroy.sh` and `plan-apply.sh` refuse to run; check no destroy is active, then delete it. An explicit `--backend-env-file` must exist.
- The Terraform workspace and the S3 state key are kept (empty), and DNS records are not touched. Re-create the environment with `bash plan-apply.sh --env <env>`. Staging was torn down this way on 2026-12-05 and is not provisioned; production is unaffected.
