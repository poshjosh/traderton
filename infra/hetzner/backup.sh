#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
source ./backup-env.sh
resolve_traderton_env || exit 1
[[ $(id -u) == 0 ]] || { echo 'Run backup as root' >&2; exit 1; }
[[ -f .env.backup && $(stat -c %a .env.backup) == 600 && $(stat -c %u .env.backup) == 0 ]] || { echo 'Provide root-owned .env.backup (mode 600)' >&2; exit 1; }
set -a
source .env.backup
set +a
for key in RESTIC_REPOSITORY RESTIC_PASSWORD AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY; do
  [[ -n "${!key:-}" ]] || { echo "Missing backup credential $key" >&2; exit 1; }
done
# Fail closed if this host's repository is not this env's own prefix (/<env>).
assert_repository_for_env "$TRADERTON_ENV" "$RESTIC_REPOSITORY" || exit 1
bash ./backup-job.sh