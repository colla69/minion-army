#!/usr/bin/env bash
# Keeps each open agent pull request into dev up to date: GitHub merges dev into a branch that is
# behind. A pull request with a merge conflict goes back to the fixer, which merges dev by hand.
# This runs before the review, so the review reads a branch that holds the latest dev.
# It leaves a pull request that a slot works on, so the branch does not move during the run.
# It does not call Claude.
# Usage: MINION_REPO=owner/name scripts/update-pr-branches.sh
{ # Bash reads this block in full before it runs it, so a change to this file during a run cannot break the run.
set -euo pipefail

source "$(dirname "$0")/lib.sh"
take_lock housekeeping
if ! load_project "${MINION_REPO:?Set MINION_REPO to owner/name.}"; then
  echo "$MINION_REPO takes no part."
  exit 0
fi

prs=$(OWNER=$OWNER gh pr list --repo "$REPO" --state open --base dev --limit 500 \
  --json number,author,isCrossRepository,headRefName,mergeable,labels \
  --jq '.[] | select(.author.login == env.OWNER) | select(.isCrossRepository | not)
        | [.number, .headRefName, .mergeable, ([.labels[].name] | join(","))] | @tsv')

while IFS=$'\t' read -r number branch mergeable labels; do
  [[ -n "$number" ]] || continue
  # A slot works on this branch. A merge of dev now would make its push fail. The next round updates it.
  is_claimed "pr $number" && continue
  case "$mergeable" in
    CONFLICTING)
      # Only a pull request that waits for a review goes back. The fixer already has the others.
      if [[ ",$labels," == *",needs-review,"* ]]; then
        set_pr_label "$number" changes-requested needs-review
        gh pr comment "$number" --repo "$REPO" \
          --body "This pull request has a merge conflict with dev. Merge dev into the branch." >/dev/null
        echo "Pull request $number: merge conflict, sent back."
      fi
      ;;
    MERGEABLE)
      behind=$(gh api "repos/$REPO/compare/$branch...dev" --jq .ahead_by)
      if ((behind > 0)); then
        if gh pr update-branch "$number" --repo "$REPO" >/dev/null 2>&1; then
          echo "Pull request $number: merged $behind new commit(s) of dev into the branch."
        else
          echo "Pull request $number: the update of the branch failed." >&2
        fi
      fi
      ;;
    *) ;; # GitHub still computes the state. The next round checks again.
  esac
done <<<"$prs"
exit
}
