# Restore a Traderton backup

A backup is unproven until it has been restored. Run this on the VM of the environment you are checking (as root). Each environment has its own restic repository (one prefix per env; `RESTIC_REPOSITORY` must end with `/<env>`, for example `.../traderton/staging`, `.../traderton/production`) and its own snapshot tag, `traderton-<env>`.

Every restic command below needs `RESTIC_PASSWORD` and the S3 keys (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`) in the environment; `set -a; source .env.backup; set +a` provides all of them (plus `RESTIC_REPOSITORY`). Without them restic prompts for a password or fails to reach the bucket.

Retention: each backup runs `restic forget --tag traderton-<env> --group-by host,tags --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune`. The `--group-by host,tags` matters because the backup path is a random temp dir; with restic's default `host,paths` grouping every snapshot would be its own group and nothing would ever be pruned. Repositories written before this fix hold only snapshots that were never pruned; the first run after deploy applies the policy to them.

The snapshot holds `postgres.dump` (`pg_dump -Fc`) and `redis.rdb`.

## One-time: initialise the repository

`restic init` is done once per repository, by hand; nothing in the repo runs it. The first `restic backup` fails until it exists.

```sh
cd /opt/traderton/<env>
set -a; source .env.backup; set +a   # do not echo it; it holds secrets
restic init
```

Use a different `RESTIC_PASSWORD` and repository prefix for each env.

## 1. List snapshots

```sh
cd /opt/traderton/<env>
set -a; source .env.backup; set +a
restic snapshots --tag traderton-<env>
```

## 2. Restore the latest snapshot to a temp dir

```sh
restic restore latest --tag traderton-<env> --target /srv/traderton/restore-test
find /srv/traderton/restore-test -name postgres.dump
```

## 3. pg_restore into a scratch Postgres

Match the compose Postgres major version (16, see `compose.yaml`). Use a throwaway container with no published port and no volume.

```sh
dump=$(find /srv/traderton/restore-test -name postgres.dump | head -n1)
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

Compare a table or two with the live database (`docker compose --env-file .env.<env> exec -T postgres psql -U traderton -d traderton -c 'select count(*) from <table>'`). Counts should match, allowing for rows written since the snapshot.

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
