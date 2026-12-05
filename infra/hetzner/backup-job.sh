#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
source ./backup-env.sh
resolve_traderton_env || exit 1
mountpoint -q /srv/traderton
# Provided by backup.sh (sourced from .env.backup); never printed.
: "${BACKUP_S3_URI:?BACKUP_S3_URI is required}"
: "${AWS_ACCESS_KEY_ID:?AWS_ACCESS_KEY_ID is required}"
: "${AWS_SECRET_ACCESS_KEY:?AWS_SECRET_ACCESS_KEY is required}"
: "${AWS_DEFAULT_REGION:?AWS_DEFAULT_REGION is required}"
# The host has no AWS CLI (and cloud-init cannot change), so run it from a pinned image.
aws_cli_image=${BACKUP_AWS_CLI_IMAGE:-amazon/aws-cli:2.32.29}
temporary_dir=$(mktemp -d /srv/traderton/backup.XXXXXXXX)
trap 'rm -rf -- "$temporary_dir"' EXIT
# Plain docker only: compose interpolates the whole file, and the
# required image variables are only exported by deploy-on-host.sh, not under systemd.
running_container_id() {
  local service=$1 output count
  output=$(docker ps -q --filter "label=com.docker.compose.service=${service}" --filter status=running)
  count=$(grep -c . <<< "$output" || true)
  [[ "$count" == 1 ]] || { echo "Expected exactly one running ${service} container, found ${count}" >&2; return 1; }
  printf '%s\n' "$output"
}
postgres_container=$(running_container_id postgres)
redis_container=$(running_container_id redis)
# pipefail is on and each dump is a single redirected command, so a failing pg_dump aborts the job.
docker exec -i "$postgres_container" pg_dump -U traderton -d traderton -Fc > "$temporary_dir/postgres.dump"
docker exec "$redis_container" redis-cli --rdb /data/backup.rdb > /dev/null
docker cp "${redis_container}:/data/backup.rdb" "$temporary_dir/redis.rdb" > /dev/null

# Credentials are passed by name only (-e NAME), so they never appear in argv or output.
aws_cli() {
  docker run --rm -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_DEFAULT_REGION \
    -v "$temporary_dir:/data:ro" "$aws_cli_image" "$@"
}
# Strip exactly one trailing slash so keys never contain empty segments
# (backup.sh has already rejected anything with more).
bucket_and_prefix=${BACKUP_S3_URI#s3://}
bucket_and_prefix=${bucket_and_prefix%/}
bucket=${bucket_and_prefix%%/*}
prefix=${bucket_and_prefix#*/}
run_stamp=$(date -u +%Y%m%dT%H%M%SZ)
destination_key_prefix="${prefix}/${run_stamp}"
files=(postgres.dump redis.rdb)
# Reject any empty file before uploading anything.
for file in "${files[@]}"; do
  local_size=$(wc -c < "$temporary_dir/$file")
  (( local_size > 0 )) || { echo "Backup file $file is empty" >&2; exit 1; }
done
for file in "${files[@]}"; do
  aws_cli s3 cp "/data/$file" "s3://${bucket}/${destination_key_prefix}/${file}" --sse AES256 --only-show-errors
done
for file in "${files[@]}"; do
  local_size=$(wc -c < "$temporary_dir/$file")
  remote_size=$(aws_cli s3api head-object --bucket "$bucket" --key "${destination_key_prefix}/${file}" --query ContentLength --output text)
  [[ "$remote_size" =~ ^[0-9]+$ ]] && (( remote_size > 0 && remote_size == local_size )) \
    || { echo "Uploaded object $file failed size verification" >&2; exit 1; }
done
touch /srv/traderton/backup-last-success
