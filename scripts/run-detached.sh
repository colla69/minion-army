#!/usr/bin/env bash
# Starts a command in the background, for a machine without systemd, such as macOS. It takes the
# arguments that scripts/agent-loop.sh gives systemd-run, and returns at once. The output goes to
# $MINION_LOGS/<unit>.log. The run goes on after the round ends: the launchd job of
# scripts/install-agent-timer.sh sets AbandonProcessGroup for this.
# Usage: scripts/run-detached.sh [--unit=NAME] [--working-directory=DIR]
#          [--property=EnvironmentFile=[-]FILE] [--setenv=NAME=VALUE]... command [arguments...]
{ # Bash reads this block in full before it runs it, so a change to this file during a run cannot break the run.
set -uo pipefail

unit=minion-army-run
directory=$PWD
env_file=
variables=()
while [[ $# -gt 0 && "$1" == --* ]]; do
  case "$1" in
    --unit=*) unit=${1#--unit=} ;;
    --working-directory=*) directory=${1#--working-directory=} ;;
    # As in systemd, a leading "-" means the file may be missing.
    --property=EnvironmentFile=*) env_file=${1#--property=EnvironmentFile=} ;;
    --setenv=*) variables+=("${1#--setenv=}") ;;
    --) shift; break ;;
    *) ;; # --user, --quiet, --collect and other flags of systemd-run mean nothing here.
  esac
  shift
done
[[ $# -gt 0 ]] || { echo "Usage: scripts/run-detached.sh [options] command [arguments...]" >&2; exit 2; }

logs=${MINION_LOGS:-$HOME/Library/Logs/minion-army}
mkdir -p "$logs"
# On Linux the journal drops old lines. Here a log past MINION_LOG_KB (10 MB) moves to .1, and the
# .1 before it goes. A slot runs one script at a time, so no other run writes to the log meanwhile.
log=$logs/$unit.log
if [[ -f "$log" ]] && (($(wc -c <"$log") > ${MINION_LOG_KB:-10240} * 1024)); then
  mv -f "$log" "$log.1"
fi
optional=false
if [[ "$env_file" == -* ]]; then optional=true; env_file=${env_file#-}; fi
if [[ -n "$env_file" && ! -f "$env_file" ]] && ! $optional; then
  echo "run-detached: the environment file $env_file is missing." >&2
  exit 1
fi

# The token stays in the file and in the environment of the run. It never goes on a command line.
(
  cd "$directory" || exit 1
  if [[ -n "$env_file" && -f "$env_file" ]]; then
    set -a
    # shellcheck source=/dev/null
    source "$env_file"
    set +a
  fi
  for variable in "${variables[@]}"; do export "${variable?}"; done
  printf '%s %s started\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$unit"
  "$@"
  printf '%s %s ended with %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$unit" "$?"
) </dev/null >>"$log" 2>&1 &
disown
exit 0
}
