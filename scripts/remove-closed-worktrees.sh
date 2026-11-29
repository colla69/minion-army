#!/usr/bin/env bash
# Removes the worktree fix-N of each pull request that is no longer open. A fixer that stops without a
# correction keeps its worktree, and that worktree holds the branch of the issue. If the issue comes
# back, the worker could not create that branch. A worktree with changes that are not committed stays,
# so nothing is lost. It does not call Claude.
# Usage: MINION_REPO=owner/name scripts/remove-closed-worktrees.sh
{ # Bash reads this block in full before it runs it, so a change to this file during a run cannot break the run.
set -euo pipefail

source "$(dirname "$0")/lib.sh"
take_lock housekeeping
if ! load_project "${MINION_REPO:?Set MINION_REPO to owner/name.}"; then
  echo "$MINION_REPO takes no part."
  exit 0
fi

# A failed call stops the script here, so a GitHub outage never counts a pull request as closed.
open=" $(gh pr list --repo "$REPO" --state open --limit 500 --json number --jq '[.[].number] | join(" ")') "

for worktree in "$project"/fix-*; do
  [[ -d "$worktree" ]] || continue
  number=${worktree##*/fix-}
  [[ "$open" == *" $number "* ]] && continue
  is_claimed "pr $number" && continue
  if [[ -n "$(git -C "$worktree" status --porcelain 2>/dev/null)" ]]; then
    echo "Pull request $number is closed, but $worktree holds changes that are not committed. It stays." >&2
    continue
  fi
  remove_worktree "$worktree"
  echo "Pull request $number is closed: its worktree is gone."
done
exit
}
