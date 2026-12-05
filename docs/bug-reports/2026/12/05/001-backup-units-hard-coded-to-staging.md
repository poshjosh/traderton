# Bug Report: Backup units and scripts hard-coded to staging
- **Status:** FIXED (code and offline tests; production deploy and live verification pending, plan Phase 0.4)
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
- `deploy-on-host.sh` hard-fails before installing units when `.env.backup` is missing, not root-owned mode 600, lacks `RESTIC_REPOSITORY`, or names the other env.
- `scripts/deploy.sh` uploads `backup-env.sh` and prefers `.env.backup.<env>` (falls back to `.env.backup` with a warning). New twin `.env.backup.environment.example`; `.env.backup.example` documents one repo prefix per env.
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
- Not verified: behaviour on a real host, a real restic repository, systemd rendering, mail delivery. These belong to Phase 0.4 (deploy, one backup run, snapshot listing and test restore).
