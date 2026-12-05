# Bug Report: Backup units and scripts hard-coded to staging
- **Status:** FIXED and verified on production 2026-12-05 (see "Status" at the end)
- **Severity:** High
- **Date:** 2026-12-05
- **Summary:** Every backup unit and script named `/opt/traderton/staging`, `.env.staging`, the `traderton-staging` tag and a staging host marker. On the production host nothing could run, so production has never had a backup, and a reboot would likely have left Docker down.

## Symptom
Read-only check of the production host `traderton-production` on 2026-12-05:
- `/opt/traderton/staging` does not exist there (files live in `/opt/traderton/production`), so every unit fails with `status=203/EXEC`.
- `traderton-data.service` fails each time it is triggered (Dec 3, 4, 5). The volume is still mounted (`/dev/sdb` at `/srv/traderton`, ext4, `nofail` fstab entry) because `deploy-on-host.sh` also runs `./mount-data.sh` directly. Postgres bind-mounts `/srv/traderton/postgres`.
- `traderton-backup.timer` last ran Dec 5 03:15 and failed with "Dependency failed" (the data unit). `traderton-backup-health.timer` fails hourly with 203/EXEC.
- `/srv/traderton/backup-last-success` and `/opt/traderton/production/.env.backup` do not exist. No snapshot was ever taken.
- `restic` is installed; `sendmail` and `mail` are not, so alert emails cannot be sent (alerts degrade to syslog via `logger`).
- Several scripts were mode 0644 on the host (only `backup.sh` and `mount-data.sh` were executable), and `traderton-backup-health.service` ran its script directly via `ExecStart`.

## Latent risk
`docker-data.conf` makes `docker.service` `Requires=traderton-data.service`. Docker was running only because it started before the failing unit was installed. After a reboot Docker would very likely refuse to start and the whole production stack would stay down.

## Root Cause
`deploy-on-host.sh` installed the same staging-specific unit files on every environment, and the backup scripts hard-coded the staging marker, env file and restic tag. Staging worked because its path really is `/opt/traderton/staging`. A single local `.env.backup` for both envs also risked sending production backups to the staging restic repository, and nothing documented `restic init` or a restore.

## Fix
- New sourced `infra/hetzner/backup-env.sh` (`resolve_traderton_env`): exactly one `/etc/traderton-<env>/host-marker`, env in `staging|production`, `hostname -s == traderton-<env>`, exports `TRADERTON_ENV`; otherwise fails closed.
- `backup.sh`, `backup-job.sh`, `backup-health.sh`, `backup-alert.sh` use `.env.${TRADERTON_ENV}`, the tag `traderton-${TRADERTON_ENV}` (backup and forget, retention unchanged) and env-named alert text. Alerts still degrade to `logger` without `.env.backup` or sendmail.
- Unit files are templates with `@ENV@`; `deploy-on-host.sh` renders them with `sed` into `/etc/systemd/system/`. `ExecStart` uses `/bin/bash <script>`, so the exec bit no longer matters. `Requires=traderton-data.service` and `Before=docker.service` are unchanged.
- `deploy-on-host.sh` hard-fails before installing units when `.env.backup` is missing, not root-owned mode 600, lacks `BACKUP_S3_URI`, or when `BACKUP_S3_URI` fails `assert_backup_uri_for_env` (`backup-env.sh`): it must be an `s3://` URI ending with `/<env>` (case-insensitive, trailing slashes ignored) and have no path segment naming the other env. `backup.sh` runs the same assertion at run time, after sourcing `.env.backup`. Both read the value by sourcing the validated file (deploy: `read_backup_s3_uri`, a subshell), not by `sed`.
- `scripts/deploy.sh` uploads `backup-env.sh` and requires `.env.backup.<env>` for production (no fallback); staging may fall back to a shared `.env.backup` with a loud deprecation warning. New twin `.env.backup.environment.example`; `.env.backup.example` documents one S3 prefix per env ending in `/<env>`.
- Follow-ups from review: `restic forget` uses `--group-by host,tags` (the backup path is a random temp dir, so default `host,paths` grouping never pruned); `render_unit` renders to a temp file and installs atomically; `mount-data.sh` formats only when `blkid` exits 2 with empty output and `wipefs -n` shows no signature; `backup-alert.sh` logs and exits 1 when `backup-env.sh` is missing.
- New `infra/hetzner/docs/restore-backup.md` (restic init once per repo, restore, scratch Postgres 16, row counts).

## Files Changed
- `infra/hetzner/backup-env.sh` (new), `backup.sh`, `backup-job.sh`, `backup-health.sh`, `backup-alert.sh`, `mount-data.sh`
- `infra/hetzner/traderton-*.service`, `traderton-*.timer`
- `infra/hetzner/deploy-on-host.sh`, `infra/hetzner/scripts/deploy.sh`
- `infra/hetzner/.env.backup.example`, `.env.backup.environment.example`, `.gitignore`
- `infra/hetzner/tests/test_backup_alerts.py`, `tests/offline-guards.sh`
- `infra/hetzner/docs/restore-backup.md`, `docs/setup.md`, `infra/hetzner/README.md`

## Verification
- Offline only: `offline-guards.sh` (placeholder, staging-string, render and `bash -n` checks), `terraform-env-isolation.sh`, the Python unit tests for both envs plus fail-closed cases, `terraform fmt -check`.
- Not verified: behaviour on a real host, a real S3 bucket, systemd rendering, mail delivery. These belong to Phase 0.4 (deploy, one backup run, object listing and test restore).

## Owner decision (2026-12-05): S3 for both envs, restic removed
Backups go to AWS S3 for staging and production, with no restic anywhere, to avoid divergence and confusion for future agents. The restic-specific parts above (`restic backup`/`forget`, `RESTIC_*`, `restic init`) are superseded:
- `backup-job.sh` still dumps Postgres (`-Fc`) and Redis, then uploads both files to `s3://<bucket>/<prefix>/<env>/<UTC timestamp>/` with the AWS CLI run from a pinned `amazon/aws-cli` docker image (`BACKUP_AWS_CLI_IMAGE`, default pinned). cloud-init is untouched because `user_data` is immutable on Hetzner and a change would replace the VM. After upload every object is checked with `head-object` (size > 0 and equal to the local file); only then is `/srv/traderton/backup-last-success` touched.
- `.env.backup` now carries `BACKUP_S3_URI`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_DEFAULT_REGION`, optional `BACKUP_AWS_CLI_IMAGE`. The per-env guard is `assert_backup_uri_for_env` (must start with `s3://`, end with `/<env>`, no other-env segment).
- Retention is an S3 lifecycle rule (objects expire 35 days after upload, noncurrent versions one day later, delete markers cleaned by a second rule, plus abort incomplete multipart uploads), not client-side pruning. Use a dedicated IAM key without delete rights, never the Terraform-state credentials. See `infra/hetzner/docs/restore-backup.md`.
- The `restic` apt package stays in `cloud-init.sh.tftpl` and may be installed on existing hosts; it is unused.

## Follow-up (2026-12-05): bucket and credentials are created by Terraform
Owner decision: no manual AWS setup. `main.tf` now creates `traderton-<env>-backups` (private, versioned, SSE-S3, TLS-only bucket policy, `prevent_destroy`, lifecycle retention on `traderton/<env>/`; 9 AWS resources, 14 with the 5 Hetzner ones) and a backup-only IAM user (put/get/abort multipart and prefix-limited list, no delete), gated by `backup_bucket_enabled` (default true; staging.tfvars sets false while it is torn down). `scripts/deploy.sh` generates a missing `.env.backup.<env>` (mode 600, secrets never printed, validated against `assert_backup_uri_for_env`) from the Terraform outputs and fails with a `plan-apply.sh --env <env>` hint when they are empty; an existing file always wins and production still never uses the shared file. `plan-apply.sh`/`destroy.sh` pass `-var backup_aws_region` from `BACKUP_AWS_REGION`, else `TF_BACKEND_REGION`. `destroy.sh` lists the real addresses when the plan is not the expected 5 deletions and never destroys a backup bucket automatically. Verified offline only (shell and Python tests, `terraform validate`/`test` with mock providers in a temp copy); nothing was applied to real infrastructure, and the generation path has not been run against real Terraform outputs.

## Found in production verification: backup job used `docker compose`
On the production host the systemd-run `backup-job.sh` failed with `error while interpolating services.migrate.image: required variable BOUNDARY_IMAGE is missing a value`. `docker compose ... exec/cp` interpolates the whole `compose.yaml`, and `BOUNDARY_IMAGE`, `SITE_IMAGE` and `DATABASE_URL` are exported only by `deploy-on-host.sh`, so every nightly backup would have failed. A manual run with those set to `unused` completed, which showed the rest of the job was sound.
Fix: `backup-job.sh` no longer calls `docker compose`. It finds the running container per service with `docker ps -q --filter label=com.docker.compose.service=<svc> --filter status=running`, requires exactly one (otherwise fails naming the service and the count), then uses `docker exec -i <id> pg_dump ...`, `docker exec <id> redis-cli --rdb /data/backup.rdb` and `docker cp <id>:/data/backup.rdb`. Empty-file checks now run for both files before any upload. `backup.sh`, `backup-health.sh`, `backup-alert.sh` and `check-backup-success.sh` were checked and never used compose. `tests/offline-guards.sh` now rejects `docker compose` in the backup scripts; unit tests cover pg_dump failure, zero/two containers and the rdb copy. Verified offline only; not yet re-run on the host.
## Status
Fixed and verified on production 2026-12-05: the nightly path was run via systemd (`traderton-backup.service`), a second upload succeeded, and a backup was restored into a scratch `postgres:16` container.
Follow-ups still open:
- `cloud-init.sh.tftpl` still installs the unused `restic` package. Editing it would force a VM replacement (`user_data` is immutable), so it is left as is.
- `destroy.sh`: partial-destroy handling and the `state list` exit-code check.
- The aws-cli backup image is pinned by tag (`amazon/aws-cli:2.32.29`), not by digest.
