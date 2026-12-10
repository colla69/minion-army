#!/usr/bin/env bash
# Gives the oldest pull request of one project back to Claude when the review requested changes, or
# when a comment of the owner has no answer yet. needs-owner changes nothing here, because it stops only
# the merge. With no such pull request, it stops before any call to Claude.
# Usage: MINION_REPO=owner/name scripts/fix-next-pr.sh
{ # Bash reads this block in full before it runs it, so a change to this file during a run cannot break the run.
set -euo pipefail

source "$(dirname "$0")/lib.sh"
take_slot
if ! load_project "${MINION_REPO:?Set MINION_REPO to owner/name.}"; then
  echo "$MINION_REPO takes no part."
  exit 0
fi

lock_choice
number=$(OWNER=$OWNER gh pr list --repo "$REPO" --state open --base dev --limit 500 \
  --json number,author,isCrossRepository,labels,comments,reviews \
  --jq "$OWNER_COMMENT_WAITS"'[.[] | select(.author.login == env.OWNER) | select(.isCrossRepository | not)
    | select(([.labels[].name] | index("changes-requested"))
      or owner_comment_waits)]
    | sort_by(.number) | .[].number' |
  while read -r candidate; do is_claimed "pr $candidate" || { echo "$candidate"; break; }; done || true)
if [[ -z "$number" ]]; then
  echo "$REPO: no pull request waits for corrections or an answer."
  exit 0
fi
claim "pr $number"

count_answers() {
  gh pr view "$number" --repo "$REPO" --json comments --jq '[.comments[] | select(.body | startswith("**Fixer:**"))] | length'
}

branch=$(gh pr view "$number" --repo "$REPO" --json headRefName --jq .headRefName)
head=$(gh pr view "$number" --repo "$REPO" --json headRefOid --jq .headRefOid)
body=$(gh pr view "$number" --repo "$REPO" --json body --jq .body)
labels=" $(gh pr view "$number" --repo "$REPO" --json labels --jq '[.labels[].name] | join(" ")') "
asked=$(OWNER=$OWNER gh pr view "$number" --repo "$REPO" --json comments,reviews --jq "$OWNER_COMMENT_WAITS owner_comment_waits")
answers=$(count_answers)
worktree=$project/fix-$number

# A worker that found no pull request leaves its worktree behind, with the branch checked out, and git
# then refuses the switch below. A clean worktree holds nothing that is not pushed, so it goes.
holder=$(git -C "$root" worktree list --porcelain |
  awk -v ref="refs/heads/$branch" '/^worktree /{path=substr($0, 10)} $0 == "branch " ref {print path}')
if [[ -n "$holder" && "$holder" != "$worktree" ]]; then
  if [[ -n "$(git -C "$holder" status --porcelain)" ]]; then
    set_pr_label "$number" needs-input changes-requested
    # The comment counts as an answer, so the next round does not stop here again.
    gh pr comment "$number" --repo "$REPO" \
      --body "The worker stopped: a leftover worktree holds \`$branch\` with changes that are not committed. Commit or remove them, then remove \`needs-input\` and add \`changes-requested\`." >/dev/null
    echo "$REPO: pull request $number: the worktree $holder holds $branch with changes that are not committed." >&2
    notify owner "$REPO pull request $number needs you: the worktree $holder holds its branch with changes that are not committed." "$(pr_link "$number")"
    exit 0
  fi
  remove_worktree "$holder"
fi

git_locked -C "$root" fetch -q origin "$branch"
prepare_worktree "$worktree" "origin/$branch"
git_locked -C "$worktree" switch -q -C "$branch" "origin/$branch"

# The fixer gets the same project commands as the worker, and the rules for fixes from dev.
set_agent_args fix
status=0
(
  cd "$worktree"
  claude -p "/minion:fix-pr $number" "${agent_args[@]}" \
    --effort "$WORKER_EFFORT" \
    --max-budget-usd "$WORKER_BUDGET_USD" \
    --permission-mode acceptEdits \
    --allowedTools "Read" "Edit" "Write" "Glob" "Grep" "Skill" \
    "Bash(git status:*)" "Bash(git diff:*)" "Bash(git log:*)" "Bash(git show:*)" \
    "Bash(git add:*)" "Bash(git rm:*)" "Bash(git mv:*)" "Bash(git commit:*)" \
    "Bash(git fetch origin dev)" "Bash(git merge origin/dev:*)" "Bash(git merge --abort)" \
    "Bash(git update-index --chmod:*)" \
    "Bash(git push:*)" \
    "Bash(gh pr view:*)" "Bash(gh pr edit:*)" "Bash(gh pr comment $number:*)" "Bash(gh pr diff:*)" "Bash(gh pr checks:*)" "Bash(gh run view:*)" "Bash(gh issue view:*)" \
    "${WORKER_TOOLS[@]}" \
    --disallowedTools "Bash(*--no-verify*)" "Bash(git push*--force*)" "Bash(git push*-f*)" "Bash(git push*+*)"
) || status=$?

# Removes only the labels that the pull request has.
present() { local label; for label in "$@"; do [[ "$labels" != *" $label "* ]] || echo "$label"; done; }

# The branch can move during the run, for example by a push of the owner. The push of the fixer then
# fails, and its commits stay in the worktree. The script merges the branch and pushes them.
git_locked -C "$worktree" fetch -q origin "$branch"
if [[ -n "$(git -C "$worktree" rev-list "origin/$branch..HEAD")" ]]; then
  if ! git -C "$worktree" merge -q --no-edit "origin/$branch" >/dev/null 2>&1 ||
    ! git_locked -C "$worktree" push -q origin "HEAD:$branch"; then
    git -C "$worktree" merge --abort 2>/dev/null || true
    mapfile -t old < <(present changes-requested)
    set_pr_label "$number" needs-input "${old[@]}"
    gh pr comment "$number" --repo "$REPO" \
      --body "The worker could not push its commits: \`$branch\` changed during the run, and the merge of it has a conflict. The commits stay in the worktree $worktree. Merge and push them, then remove \`needs-input\` and add \`needs-review\`." >/dev/null
    echo "$REPO: pull request $number: $branch changed during the run, and the merge has a conflict. The worktree stays at $worktree." >&2
    notify owner "$REPO pull request $number needs you: its branch changed during the fix, and the commits of the fix agent have a merge conflict with it." "$(pr_link "$number")"
    exit 1
  fi
  echo "$REPO: pull request $number: $branch changed during the run. The script merged it and pushed the commits of the fixer."
fi

now=$(gh pr view "$number" --repo "$REPO" --json headRefOid --jq .headRefOid)
now_body=$(gh pr view "$number" --repo "$REPO" --json body --jq .body)
answered=false
if (($(count_answers) > answers)); then answered=true; fi
# A change to the pull request's own diff or to its body counts as a correction. The fixer may merge dev,
# so a new head commit alone does not: a merge of dev changes nothing of the pull request's own.
own_diff() { git -C "$worktree" diff "origin/dev...$1"; }
git_locked -C "$worktree" fetch -q origin dev "$branch"
if [[ "$(own_diff "$head")" != "$(own_diff "$now")" || "$now_body" != "$body" ]]; then
  if [[ "$asked" == true && "$answered" == false ]]; then
    gh pr comment "$number" --repo "$REPO" --body "**Fixer:** I pushed $now for your comment." >/dev/null
  fi
  mapfile -t old < <(present changes-requested needs-input)
  set_pr_label "$number" needs-review "${old[@]}"
  remove_worktree "$worktree"
  echo "$REPO: pull request $number: corrected, and back in the review queue."
  notify all "$REPO pull request $number: the fix agent pushed corrections." "$(pr_link "$number")"
elif [[ "$asked" == true && "$answered" == true && "$labels" != *" changes-requested "* ]]; then
  remove_worktree "$worktree"
  echo "$REPO: pull request $number: answered the comment of the owner."
  notify owner "$REPO pull request $number: the fix agent answered your comment." "$(pr_link "$number")"
elif [[ "$asked" == false && "$labels" == *" changes-requested "* ]]; then
  # The fixer found no finding that it must fix. The review judges that again, and MAX_REVIEW_ROUNDS
  # stops a loop between the two.
  gh pr comment "$number" --repo "$REPO" \
    --body "**Fixer:** I made no change for the findings, so the pull request goes back to the review." >/dev/null
  mapfile -t old < <(present changes-requested needs-input)
  set_pr_label "$number" needs-review "${old[@]}"
  remove_worktree "$worktree"
  echo "$REPO: pull request $number: no change for the findings, back in the review queue."
else
  mapfile -t old < <(present changes-requested)
  set_pr_label "$number" needs-input "${old[@]}"
  gh pr comment "$number" --repo "$REPO" \
    --body "The worker stopped without a correction or an answer (exit code $status). Answer in a comment, or remove \`needs-input\` and add \`changes-requested\`." >/dev/null
  echo "$REPO: pull request $number: no correction. The worktree stays at $worktree." >&2
  notify owner "$REPO pull request $number needs you: the fix agent stopped without a correction or an answer." "$(pr_link "$number")"
  exit 1
fi
exit
}
