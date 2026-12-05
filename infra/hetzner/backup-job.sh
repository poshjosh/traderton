#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
source ./backup-env.sh
resolve_traderton_env || exit 1
mountpoint -q /srv/traderton
temporary_dir=$(mktemp -d /srv/traderton/backup.XXXXXXXX)
trap 'rm -rf -- "$temporary_dir"' EXIT
docker compose --env-file .env.${TRADERTON_ENV} exec -T postgres pg_dump -U traderton -d traderton -Fc > "$temporary_dir/postgres.dump"
docker compose --env-file .env.${TRADERTON_ENV} exec -T redis redis-cli --rdb /data/backup.rdb > /dev/null
docker compose --env-file .env.${TRADERTON_ENV} cp redis:/data/backup.rdb "$temporary_dir/redis.rdb" > /dev/null
restic backup --tag traderton-${TRADERTON_ENV} "$temporary_dir"
# The backup path is a random mktemp dir, so group by host+tags (not the default
# host,paths) or every snapshot is its own group and nothing is ever pruned.
restic forget --tag traderton-${TRADERTON_ENV} --group-by host,tags --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune
touch /srv/traderton/backup-last-success