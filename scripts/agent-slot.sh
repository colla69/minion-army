#!/usr/bin/env bash
# Runs the one job that scripts/agent-loop.sh handed to this slot. Each slot is its own systemd unit, so
# a long run of one slot does not hold up the others.
# Usage: scripts/agent-slot.sh review|work|fix owner/name number
{ # Bash reads this block in full before it runs it, so a change to this file during a run cannot break the run.
set -uo pipefail

scripts=$(cd "$(dirname "$0")" && pwd)
source "$scripts/lib.sh"

if (($# != 3)); then
  echo "Usage: scripts/agent-slot.sh review|work|fix owner/name number" >&2
  exit 2
fi
load_machine_config
export MINION_REPO=$2

case "$1" in
  review) "$scripts/review-next-pr.sh" "$3" ;;
  # Workers take only new issues, and fixers only corrections, so neither kind waits for the other.
  work) "$scripts/work-next-issue.sh" "$3" ;;
  fix) "$scripts/fix-next-pr.sh" "$3" ;;
  *)
    echo "Unknown kind of slot: $1" >&2
    exit 2
    ;;
esac
exit
}
