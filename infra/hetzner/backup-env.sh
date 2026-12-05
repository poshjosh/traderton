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

# read_restic_repository <env-file> — prints RESTIC_REPOSITORY exactly as the
# backup scripts will see it: by SOURCING the (already ownership/mode-checked)
# file in a subshell, never by sed. Deploy time and run time (backup.sh sources
# the same file) therefore cannot disagree, even if a later line reassigns it.
read_restic_repository() {
  ( set +u; source "$1" >/dev/null 2>&1 || exit 1; printf '%s' "${RESTIC_REPOSITORY:-}" )
}

# assert_repository_for_env <env> <restic-repository> — one restic repository
# prefix per environment. Fails closed (return 1, message on stderr) unless the
# repository, compared case-insensitively with trailing slashes stripped, ends
# with /<env> and has no path segment naming the other environment. Messages
# never include the repository value (it may embed credentials).
assert_repository_for_env() {
  local env=$1 repository=${2:-} other normalized segment
  case "$env" in
    staging) other=production;;
    production) other=staging;;
    *) echo "Unsupported Traderton environment '${env}' (expected staging or production)" >&2; return 1;;
  esac
  if [[ -z "$repository" ]]; then
    echo 'Missing RESTIC_REPOSITORY in .env.backup' >&2
    return 1
  fi
  normalized=${repository,,}
  while [[ "$normalized" == */ ]]; do normalized=${normalized%/}; done
  # Treat ':' like '/' so "s3:production" style prefixes are caught too.
  local -a segments
  IFS='/' read -r -a segments <<< "${normalized//:/\/}"
  for segment in "${segments[@]}"; do
    if [[ "$segment" == "$other" ]]; then
      echo "RESTIC_REPOSITORY references '${other}' but this is the ${env} environment; use one restic repository prefix per environment" >&2
      return 1
    fi
  done
  if [[ "$normalized" != */"$env" ]]; then
    echo "RESTIC_REPOSITORY must end with /${env} (one restic repository prefix per environment)" >&2
    return 1
  fi
}
