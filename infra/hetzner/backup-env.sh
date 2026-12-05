#!/usr/bin/env bash
# backup-env.sh — SOURCED (not executed) by the backup scripts. Defines
# resolve_traderton_env, which derives the environment from the host itself so
# backups can never run against, or be labelled as, the wrong environment.
#
# Fails closed (non-zero return, message on stderr) unless there is exactly one
# /etc/traderton-<env>/host-marker, <env> is staging|production, and
# `hostname -s` is traderton-<env>. On success exports TRADERTON_ENV.
#
# The marker root is a plain variable line (not an env override) so tests can
# rewrite it in a copy of this file, the same way they do for other paths.
traderton_marker_root=/etc

resolve_traderton_env() {
  local markers=() marker dir env
  for marker in "${traderton_marker_root}"/traderton-*/host-marker; do
    [[ -e "$marker" ]] && markers+=("$marker")
  done
  if (( ${#markers[@]} == 0 )); then
    echo "Not a Traderton host: no ${traderton_marker_root}/traderton-<env>/host-marker found" >&2
    return 1
  fi
  if (( ${#markers[@]} > 1 )); then
    echo "Ambiguous Traderton host: expected one host-marker, found ${#markers[@]}: ${markers[*]}" >&2
    return 1
  fi
  dir=$(dirname "${markers[0]}")
  env=${dir##*/traderton-}
  case "$env" in
    staging|production) ;;
    *) echo "Unsupported Traderton environment '${env}' (expected staging or production)" >&2; return 1;;
  esac
  if [[ "$(hostname -s)" != "traderton-${env}" ]]; then
    echo "Host marker says '${env}' but hostname is '$(hostname -s)' (expected traderton-${env})" >&2
    return 1
  fi
  export TRADERTON_ENV="$env"
}

# read_backup_setting <env-file> <NAME> — prints one setting exactly as the
# backup scripts will see it: by SOURCING the (already ownership/mode-checked)
# file in a subshell, never by sed. Deploy time and run time (backup.sh sources
# the same file) therefore cannot disagree, even if a later line reassigns it.
# NAME must be a plain identifier. Prints nothing if unset.
read_backup_setting() {
  [[ "$2" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
  ( set +u; source "$1" >/dev/null 2>&1 || exit 1; printf '%s' "${!2:-}" )
}
read_backup_s3_uri() { read_backup_setting "$1" BACKUP_S3_URI; }
# assert_backup_uri_for_env <env> <s3-uri> — one S3 prefix per environment.
# Fails closed (return 1, message on stderr) unless the URI starts with a
# lowercase s3://, has a non-empty bucket, has no empty path segments (//) and
# at most one trailing slash, and, compared case-insensitively, ends with
# /<env> and has no segment (bucket name included) naming the other
# environment. Messages never include the URI value.
assert_backup_uri_for_env() {
  local env=$1 uri=${2:-} other rest segment
  case "$env" in
    staging) other=production;;
    production) other=staging;;
    *) echo "Unsupported Traderton environment '${env}' (expected staging or production)" >&2; return 1;;
  esac
  if [[ -z "$uri" ]]; then
    echo 'Missing BACKUP_S3_URI in .env.backup' >&2
    return 1
  fi
  if [[ "$uri" != s3://?* ]]; then
    echo 'BACKUP_S3_URI must start with lowercase s3://<bucket>/' >&2
    return 1
  fi
  rest=${uri#s3://}
  rest=${rest%/}   # a single trailing slash is accepted
  if [[ "$rest" == /* || "$rest" == */ || "$rest" == *//* ]]; then
    echo 'BACKUP_S3_URI must have a bucket, no empty path segments (//) and at most one trailing slash' >&2
    return 1
  fi
  rest=${rest,,}
  local -a segments
  IFS='/' read -r -a segments <<< "$rest"
  for segment in "${segments[@]}"; do
    if [[ "$segment" == "$other" ]]; then
      echo "BACKUP_S3_URI references '${other}' but this is the ${env} environment; use one S3 prefix per environment" >&2
      return 1
    fi
  done
  if [[ "$rest" != */"$env" ]]; then
    echo "BACKUP_S3_URI must end with /${env} (one S3 prefix per environment)" >&2
    return 1
  fi
}
