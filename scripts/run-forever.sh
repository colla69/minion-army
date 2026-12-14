#!/usr/bin/env bash
# Runs a round of the working loop, waits a minute, and starts again, as the systemd timer does on
# Linux. The launchd agent of scripts/install-agent-timer.sh starts it on macOS and keeps it alive.
# Usage: scripts/run-forever.sh
{ # Bash reads this block in full before it runs it, so a change to this file during a run cannot break the run.
set -uo pipefail

scripts=$(cd "$(dirname "$0")" && pwd)
logs=${MINION_LOGS:-$HOME/Library/Logs/minion-army}
log=$logs/minion-army-agent.log
mkdir -p "$logs"

# The token stays in this private file and in the environment. It never goes in the plist.
source "$scripts/lib.sh"
env_file=$(machine_env_file)
if [[ -f "$env_file" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$env_file"
  set +a
fi

# The Mac stays awake while the loop runs: -i against idle sleep, -s against system sleep on power.
# -w ends the assertion with this process. The display may still sleep, and a closed lid without a
# display still sleeps.
if command -v caffeinate >/dev/null; then
  caffeinate -i -s -w $$ &
fi

while true; do
  # As in run-detached.sh: past MINION_LOG_KB (10 MB), the log moves to .1.
  if [[ -f "$log" ]] && (($(wc -c <"$log") > ${MINION_LOG_KB:-10240} * 1024)); then
    mv -f "$log" "$log.1"
  fi
  "$scripts/agent-loop.sh" >>"$log" 2>&1
  sleep "${MINION_ROUND_PAUSE:-60}"
done
}
