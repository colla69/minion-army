#!/usr/bin/env bash
# Gives the oldest waiting issue of one project to Claude, in its own worktree, up to a pull request into dev.
# An issue waits until each issue that blocks it is on dev or closed. A given number skips this check:
# scripts/agent-loop.sh makes it before it hands out the issue.
# With no waiting issue, it stops before any call to Claude, so a run costs nothing.
# Usage: MINION_REPO=owner/name scripts/work-next-issue.sh [issue number]
{ # Bash reads this block in full before it runs it, so a change to this file during a run cannot break the run.
set -euo pipefail

source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/jobs.sh"
LABEL=$ISSUE_LABEL
take_slot
if ! load_project "${MINION_REPO:?Set MINION_REPO to owner/name.}"; then
  echo "$MINION_REPO takes no part."
  exit 0
fi

# An issue whose branch cannot be set up, for example because another worktree holds it, is skipped,
# and the slot tries the next issue. So one bad issue cannot block the queue of the project.
skipped=()
while true; do
  lock_choice
  issue=${1:-$(issue_jobs 1 "${skipped[@]}")}
  if [[ -z "$issue" ]]; then
    echo "$REPO: no issue waits."
    exit 0
  fi
  if is_claimed "issue $issue"; then
    echo "$REPO: another slot works on issue $issue."
    exit 0
  fi
  claim "issue $issue"

  # The label is the guard: on a public repository, only the owner can set it.
  labelled=$(gh issue view "$issue" --repo "$REPO" --json labels,author \
    --jq "(.author.login == \"$OWNER\") and (.labels | map(.name) | index(\"$LABEL\") != null)")
  if [[ "$labelled" != "true" ]]; then
    echo "$REPO: issue $issue is not from $OWNER with the label $LABEL." >&2
    exit 1
  fi

  branch=issue-$issue
  worktree=$project/$branch
  # The owner hears about a skipped issue once, not in every round. A good setup resets this.
  told=$(setup_failed_marker "$issue")
  # An issue that comes back after needs-input goes on from the branch that the worker pushed before.
  start=origin/dev
  if git_locked -C "$root" fetch -q origin "+refs/heads/$branch:refs/remotes/origin/$branch" 2>/dev/null; then
    start=origin/$branch
  fi
  prepare_worktree "$worktree" "$start"
  # Git refuses to reset a branch that another worktree holds only since 2.42, so the script checks it
  # itself. Otherwise an older git, as in Debian 12, resets the branch of a fixer's worktree.
  if holder=$(branch_holder "$branch") && [[ -n "$holder" && "$holder" != "$worktree" ]]; then
    error="the worktree $holder holds it"
  elif error=$(git_locked -C "$worktree" switch -q -C "$branch" 2>&1); then
    rm -f "$told"
    break
  fi
  remove_worktree "$worktree"
  release
  echo "$REPO: issue $issue: the branch $branch could not be set up, so the slot skips the issue: $error" >&2
  if [[ ! -e "$told" ]]; then
    touch "$told"
    notify owner "$REPO issue $issue needs you: no slot can start it, because its branch $branch could not be set up: $error" \
      "$(issue_link "$issue")"
  fi
  [[ -z "${1:-}" ]] || exit 1
  skipped+=("$issue")
done

gh issue edit "$issue" --repo "$REPO" --add-label in-progress >/dev/null

# Only the listed tools run, so the worker cannot merge. The project adds its own commands, such as its
# build and its tests, in WORKER_TOOLS.
set_agent_args work
status=0
(
  cd "$worktree"
  claude -p "/minion:work-issue $issue" "${agent_args[@]}" \
    --effort "$WORKER_EFFORT" \
    --max-budget-usd "$WORKER_BUDGET_USD" \
    --permission-mode acceptEdits \
    --allowedTools "Read" "Edit" "Write" "Glob" "Grep" "Agent" "Skill" \
    "Bash(git status:*)" "Bash(git diff:*)" "Bash(git log:*)" "Bash(git show:*)" \
    "Bash(git add:*)" "Bash(git rm:*)" "Bash(git mv:*)" "Bash(git commit:*)" \
    "Bash(git fetch origin dev)" "Bash(git merge origin/dev:*)" \
    "Bash(git push:*)" \
    "Bash(gh issue view:*)" "Bash(gh issue comment:*)" "Bash(gh pr create:*)" "Bash(gh pr view:*)" \
    "Bash(gh pr edit:*)" "Bash(gh pr checks:*)" "Bash(gh run view:*)" \
    "${WORKER_TOOLS[@]}" \
    --disallowedTools "Bash(*--no-verify*)" "Bash(git push*--force*)" "Bash(git push*-f*)" "Bash(git push*+*)"
) || status=$?

# Without an answer from GitHub, nobody knows whether the pull request exists. The claim then stays, so
# the next round removes in-progress, and a worker goes on from the pushed branch.
if ! pulls=$(OWNER=$OWNER gh pr list --repo "$REPO" --state open --base dev --limit 500 \
  --json author,headRefName,url --jq '.[] | select(.author.login == env.OWNER) | [.headRefName, .url] | @tsv'); then
  trap - EXIT
  echo "$REPO: issue $issue: GitHub did not list the pull requests. The issue goes back to the queue." >&2
  exit 1
fi
gh issue edit "$issue" --repo "$REPO" --remove-label in-progress --remove-label "$LABEL" >/dev/null
# The worker can name its branch issue-N-something, for example when an old branch issue-N exists.
pull_request=
while IFS=$'\t' read -r head url; do
  if [[ "$head" == "$branch" || "$head" == "$branch"-* ]]; then
    pull_request=$url
    break
  fi
done <<<"$pulls"
if [[ -n "$pull_request" ]]; then
  gh pr edit "$pull_request" --repo "$REPO" --add-label needs-review >/dev/null
  echo "$REPO: issue $issue: $pull_request"
  notify all "$REPO issue $issue: the worker opened a pull request." "$pull_request"
  remove_worktree "$worktree"
else
  gh issue edit "$issue" --repo "$REPO" --add-label needs-input >/dev/null
  gh issue comment "$issue" --repo "$REPO" \
    --body "**Worker:** I stopped without a pull request (exit code $status). Answer in a comment or in the issue body. Then remove \`needs-input\` and add \`$LABEL\`." >/dev/null
  echo "$REPO: issue $issue: no pull request. The worktree stays at $worktree." >&2
  notify owner "$REPO issue $issue needs you: the worker stopped without a pull request. It may have asked a question." "$(issue_link "$issue")"
  exit 1
fi
exit
}
