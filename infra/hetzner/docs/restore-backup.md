# Restore a Traderton backup
A backup is unproven until it has been restored. Run this on the VM of the environment you are checking (as root). Backups go to AWS S3 for both environments, one prefix per env: `BACKUP_S3_URI` must be `s3://<bucket>/<prefix>/<env>`: lowercase `s3://`, a non-empty bucket, no empty path segments (`//`), at most one trailing slash, and it must end with `/<env>`. No segment may name the other environment, and that includes the bucket name (a bucket called `traderton-production` is refused on staging). Each run uploads `postgres.dump` (`pg_dump -Fc`) and `redis.rdb` to `<BACKUP_S3_URI>/<UTC timestamp>/` with SSE-S3, then checks every object's size before touching `/srv/traderton/backup-last-success`.
The host has no AWS CLI. Uploads and the commands below use the pinned image `amazon/aws-cli:2.32.29` (override with `BACKUP_AWS_CLI_IMAGE`). The `restic` package that cloud-init installed on already-provisioned hosts is unused and may remain installed.
## Bucket and IAM setup
Done once, by hand, outside this repo:
- Use a dedicated IAM user and access key for backups, one per env if you can. Scope it to `s3:PutObject`, `s3:GetObject` and `s3:ListBucket` on the backup prefix only (no `s3:DeleteObject`). Never reuse the Terraform-state credentials.
- Bucket names: the bucket name is compared like any path segment. A bucket named exactly `production` is refused on staging (and `staging` on production), case-insensitively. A name that merely contains the word, such as `acme-production-backups`, is not a whole segment and is accepted, so avoid it anyway if you want the guard to stay obvious.
- Enable bucket versioning and default SSE-S3 (AES256) encryption.
- Retention is a bucket lifecycle rule, not client-side pruning: expire objects under each env prefix after 35 days (with versioning, also expire noncurrent versions), and abort incomplete multipart uploads after 7 days.
Sample IAM policy for one env (replace `BUCKET` and, for production, `staging` with `production`). There is no delete permission:
```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:PutObject", "s3:GetObject"],
      "Resource": "arn:aws:s3:::BUCKET/traderton/staging/*"
    },
    {
      "Effect": "Allow",
      "Action": "s3:ListBucket",
      "Resource": "arn:aws:s3:::BUCKET",
      "Condition": {"StringLike": {"s3:prefix": "traderton/staging/*"}}
    }
  ]
}
```
Note `s3 ls "${BACKUP_S3_URI%/}/"` lists with prefix `traderton/staging/`, which matches the condition.
## Load the settings
```sh
cd /opt/traderton/<env>
set -a; source .env.backup; set +a   # do not echo it; it holds secrets
aws_cli() { docker run --rm -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_DEFAULT_REGION -v /srv/traderton/restore-test:/data "${BACKUP_AWS_CLI_IMAGE:-amazon/aws-cli:2.32.29}" "$@"; }
mkdir -p /srv/traderton/restore-test
```
## 1. List backups
```sh
aws_cli s3 ls "${BACKUP_S3_URI%/}/" --recursive
```
## 2. Download the latest backup to a temp dir
Pick a timestamp directory from the listing (the newest is last).
```sh
stamp=<UTC timestamp, e.g. 20261205T020000Z>
aws_cli s3 cp "${BACKUP_S3_URI%/}/$stamp/" /data/ --recursive
dump=/srv/traderton/restore-test/postgres.dump
ls -l /srv/traderton/restore-test
```
## 3. pg_restore into a scratch Postgres

Match the compose Postgres major version (16, see `compose.yaml`). Use a throwaway container with no published port and no volume.

```sh
docker run -d --name traderton-restore-scratch -e POSTGRES_PASSWORD=scratch postgres:16
until docker exec traderton-restore-scratch pg_isready -U postgres; do sleep 1; done
docker exec traderton-restore-scratch createdb -U postgres traderton
docker exec -i traderton-restore-scratch pg_restore -U postgres -d traderton --no-owner < "$dump"
```

## 4. Verify row counts

```sh
docker exec traderton-restore-scratch psql -U postgres -d traderton -c '\dt'
docker exec traderton-restore-scratch psql -U postgres -d traderton -c 'select count(*) from <table>'
```

Compare a table or two with the live database (`docker compose --env-file .env.<env> exec -T postgres psql -U traderton -d traderton -c 'select count(*) from <table>'`). Counts should match, allowing for rows written since the backup.

## 5. Clean up

```sh
docker rm -f traderton-restore-scratch
rm -rf /srv/traderton/restore-test
```

## Alert delivery

Hosts do not have `sendmail` or `mail` installed. `backup-alert.sh` then degrades to a `daemon.err` syslog line tagged `traderton-backup`:

```sh
journalctl -t traderton-backup --no-pager | tail
```

Without a mail path (and `ALERT_TO` in `.env.backup`), a failed or stale backup is visible only in syslog. Install a sendmail-compatible relay if you need email.
