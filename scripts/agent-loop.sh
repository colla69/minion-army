#!/usr/bin/env bash
# One round of the working loop: the housekeeping of each project, one look for the work that waits,
# and a start of one free slot for each job. The machine config sets the projects and how many slots
# run: WORKERS for new issues, FIXERS for corrections, REVIEWERS for reviews. A change takes effect in
# the next round. A slot that runs finishes its work, also when its number is lowered. Only this script
# looks for work, so the number of GitHub calls does not grow with the number of slots.
# Usage: scripts/agent-loop.sh
{ # Bash reads this block in full before it runs it, so a change to this file during a run cannot break the run.
set -uo pipefail

scripts=$(cd "$(dirname "$0")" && pwd)
source "$scripts/lib.sh"
source "$scripts/jobs.sh"

# Below this number of GitHub calls, a round starts nothing, so the agents that run can finish with the
# rest. GitHub does not count the call that asks for the number. A failed answer does not stop the round.
MIN_CALLS_LEFT=300
calls_left=$(gh api rate_limit --jq '[.resources.graphql.remaining, .resources.core.remaining] | min' 2>/dev/null)
if [[ "$calls_left" =~ ^[0-9]+$ ]] && ((calls_left < MIN_CALLS_LEFT)); then
  echo "Only $calls_left GitHub calls are left until the limit resets. This round starts nothing."
  exit 0
fi

load_machine_config

free_slots() { # kind, number of slots
  local i
  for ((i = 1; i <= $2; i++)); do
    if flock -n "$state/slot-$1-$i.lock" true; then echo "$1-$i"; fi
  done
}

# Adds jobs of the current project to the queue, as "kind place tie owner/name number" lines. The place
# counts the jobs of the project that run already, so the free slots go to the projects in turn.
queue=
queue_jobs() { # kind, numbers
  local place number tie=$RANDOM
  place=$(grep -ls "^$REPO " "$state/claims/$1-"* | wc -l)
  for number in $2; do
    queue+="$1 $((place++)) $tie $REPO $number"$'\n'
  done
}

# Starts a slot as its own systemd unit. Without systemd, as on macOS, scripts/run-detached.sh takes
# the same arguments and starts the slot in the background.
# The unit reads the token from a private file. It never goes on a command line.
if command -v systemd-run >/dev/null; then starter=systemd-run; else starter=$scripts/run-detached.sh; fi
start_slot() { # slot, kind, owner/name, number
  ${AGENT_START:-$starter} --user --quiet --collect --unit="minion-army-$1" \
    --working-directory="$engine" \
    --property=EnvironmentFile=-"$(machine_env_file)" \
    --setenv=PATH="$PATH" --setenv=AGENT_SLOT="$1" \
    "$scripts/agent-slot.sh" "${@:2}" </dev/null
}

# The claim goes to the slot before the slot starts, so the next round cannot hand out the job again.
hand_out() { # kind, free slots...
  local kind=$1 item=pr number
  shift
  [[ "$kind" != work ]] || item=issue
  while read -r _ _ _ REPO number; do
    (($#)) || break
    claim_for "$1" "$item $number" || continue
    if ! start_slot "$1" "$kind" "$REPO" "$number"; then
      echo "Slot $1 did not start." >&2
      rm -f "$state/claims/$1"
    fi
    shift
  done < <(grep "^$kind " <<<"$queue" | sort -s -k2,2n -k3,3n)
}

release_stale_claims
mapfile -t reviewers < <(free_slots review "$REVIEWERS")
mapfile -t workers < <(free_slots work "$WORKERS")
mapfile -t fixers < <(free_slots fix "$FIXERS")

# A merge by the owner reaches the clone and the dev environment here.
for repo in "${REPOS[@]}"; do
  if ! load_project "$repo"; then
    echo "$repo takes no part: its dev branch has no .minion/config.sh."
    continue
  fi
  deploy_dev
  MINION_REPO=$repo "$scripts/label-merged-issues.sh"
  MINION_REPO=$repo "$scripts/remove-closed-worktrees.sh"

  # A failed lookup finds no work, and the next round looks again.
  if ((${#reviewers[@]} + ${#fixers[@]})) && pulls=$(open_pulls); then
    queue_jobs fix "$(fix_jobs "${#fixers[@]}" "$pulls")"
    if ((${#reviewers[@]})); then queue_jobs review "$(review_jobs "${#reviewers[@]}" "$pulls")"; fi
  fi
  if ((${#workers[@]})); then queue_jobs work "$(issue_jobs "${#workers[@]}")"; fi
done

hand_out review "${reviewers[@]}"
hand_out work "${workers[@]}"
hand_out fix "${fixers[@]}"
exit
}
