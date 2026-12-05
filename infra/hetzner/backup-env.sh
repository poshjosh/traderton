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
