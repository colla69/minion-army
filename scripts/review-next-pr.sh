#!/usr/bin/env bash
# Reviews the oldest waiting pull request into dev of one project in a new session, and merges it if the
# review approves. This script does the merge, so a review cannot reach the release branch or merge other
# work. It runs the review from dev and not from the pull request, so a pull request cannot change its
# own reviewer. With no waiting pull request, it stops before any call to Claude.
# Usage: MINION_REPO=owner/name scripts/review-next-pr.sh
{ # Bash reads this block in full before it runs it, so a change to this file during a run cannot break the run.
set -euo pipefail

source "$(dirname "$0")/lib.sh"
take_slot
if ! load_project "${MINION_REPO:?Set MINION_REPO to owner/name.}"; then
  echo "$MINION_REPO takes no part."
  exit 0
fi

# A pull request with a merge conflict holds back each newer pull request that changes one of its files.
# Without the hold, newer pull requests merge while the fix agent merges dev, and the conflict comes back.
# The hold ends when the pull request has no conflict, is closed, or after CONFLICT_HOLD_HOURS, so one
# stuck pull request cannot stop the queue. A file conflict-N in the project folder marks the hold.
CONFLICT_HOLD_HOURS=3

# Prints the held paths as "number<TAB>path" lines, and removes the holds that ended.
paths_on_hold() {
  local marker held
  for marker in "$project"/conflict-*; do
    [[ -e "$marker" ]] || continue
    held=${marker##*-}
    if [[ -n "$(find "$marker" -mmin +$((CONFLICT_HOLD_HOURS * 60)))" ]]; then
      rm -f "$marker"
      continue
    fi
    local paths
    paths=$(gh pr view "$held" --repo "$REPO" --json state,files \
      --jq 'select(.state == "OPEN") | .files[].path' 2>/dev/null || true)
    if [[ -z "$paths" ]]; then
      rm -f "$marker"
      continue
    fi
    sed "s/^/$held\t/" <<<"$paths"
  done
}

on_hold() { # pull request, its paths separated by spaces
  local held path
  while IFS=$'\t' read -r held path; do
    if [[ -n "$held" ]] && ((held < $1)) && [[ " $2 " == *" $path "* ]]; then
      echo "$REPO: pull request $1 waits for pull request $held (merge conflict)." >&2
      return 0
    fi
  done <<<"$held_paths"
  return 1
}

# A pull request whose CI waits or never started keeps no place at the head of the queue: the review
# takes the next one. CI that has not started CI_MISSING_MINUTES after the newest commit never will,
# for example after an outage of GitHub Actions, so the owner hears about it.
CI_MISSING_MINUTES=30

ci_buckets() { # pull request; prints the states of the required checks, such as "pass" or "fail pending"
  gh pr checks "$1" --repo "$REPO" --required --json bucket --jq '[.[].bucket] | unique | join(" ")' 2>/dev/null || true
}

ci_waits() { # pull request
  local buckets committed
  buckets=$(ci_buckets "$1")
  if [[ "$buckets" == *pending* ]]; then
    echo "$REPO: pull request $1 waits for CI." >&2
    return 0
  fi
  [[ -z "$buckets" ]] || return 1
  committed=$(gh pr view "$1" --repo "$REPO" --json commits --jq '.commits[-1].committedDate' || true)
  if [[ -z "$committed" ]] || (($(date +%s) - $(date -d "$committed" +%s) < CI_MISSING_MINUTES * 60)); then
    echo "$REPO: pull request $1 has no checks yet." >&2
    return 0
  fi
  hand_ci_to_owner "$1" >&2
  return 0
}

hand_ci_to_owner() { # pull request
  set_pr_label "$1" needs-input needs-review
  gh pr comment "$1" --repo "$REPO" --body "Automatic review stopped: CI never ran on the newest commit. Start it with a new push, or close and reopen the pull request. Then remove \`needs-input\` and add \`needs-review\`." >/dev/null
  echo "$REPO: pull request $1: CI never ran, for the owner."
  notify owner "$REPO pull request $1 needs you: CI never ran on its newest commit." "$(pr_link "$1")"
}

# needs-owner stops only the merge: the owner gets a review to read. The scripts add needs-owner and
# never remove it, so only the owner does. needs-input marks a real stop: the loop waits for the owner.
# A comment of the owner goes to the fix agent first, so a merge cannot pass over it.
lock_choice
held_paths=$(paths_on_hold)
number=$(OWNER=$OWNER gh pr list --repo "$REPO" --state open --base dev --limit 500 \
  --json number,author,isCrossRepository,labels,comments,reviews,files \
  --jq "$OWNER_COMMENT_WAITS"'[.[] | select(.author.login == env.OWNER) | select(.isCrossRepository | not)
    | select([.labels[].name] | index("needs-review")) | select(owner_comment_waits | not)]
    | sort_by(.number) | .[] | [.number, (.files | map(.path) | join(" "))] | @tsv' |
  while IFS=$'\t' read -r candidate paths; do
    is_claimed "pr $candidate" && continue
    on_hold "$candidate" "$paths" && continue
    ci_waits "$candidate" && continue
    echo "$candidate"
    break
  done || true)
if [[ -z "$number" ]]; then
  echo "$REPO: no pull request waits for a review."
  exit 0
fi
claim "pr $number"

head=$(gh pr view "$number" --repo "$REPO" --json headRefOid --jq .headRefOid)

hand_to_owner() { # message
  set_pr_label "$number" needs-input needs-review
  gh pr comment "$number" --repo "$REPO" --body "Automatic review stopped: $1" >/dev/null
  echo "$REPO: pull request $number: for the owner. $1"
  notify owner "$REPO pull request $number needs you: $1" "$(pr_link "$number")"
  exit 0
}

send_back() { # message
  set_pr_label "$number" changes-requested needs-review
  gh pr comment "$number" --repo "$REPO" --body "$1" >/dev/null
  echo "$REPO: pull request $number: sent back."
  exit 0
}

checks=$(ci_buckets "$number")
if [[ -z "$checks" || "$checks" == *pending* ]]; then
  echo "$REPO: pull request $number: CI is still running."
  exit 0
fi
if [[ "$checks" != "pass" ]]; then
  send_back "CI failed. Fix the failure, and the review follows."
fi

if [[ "$(gh pr view "$number" --repo "$REPO" --json mergeable --jq .mergeable)" == "CONFLICTING" ]]; then
  [[ -e "$project/conflict-$number" ]] || touch "$project/conflict-$number"
  send_back "This pull request has a merge conflict with dev. Merge dev into the branch."
fi
rm -f "$project/conflict-$number"

# The comment "Keep going" from the owner starts a new count of rounds.
rounds=$(OWNER=$OWNER gh pr view "$number" --repo "$REPO" --json reviews,comments --jq '
  ([.comments[] | select(.author.login == env.OWNER)
    | select(.body | ascii_downcase | test("^\\s*keep going\\W*$")) | .createdAt] | max // "") as $since
  | [.reviews[] | select(.body | startswith("Automatic review")) | select(.submittedAt > $since)]
  | length')
if ((rounds >= MAX_REVIEW_ROUNDS)); then
  hand_to_owner "$MAX_REVIEW_ROUNDS review rounds did not end in an approval. For $MAX_REVIEW_ROUNDS more rounds, comment \`Keep going\`, remove \`needs-input\` and add \`needs-review\`."
fi

# A gate does not stop the review. It stops only the merge: the review and the fixes run as usual, and
# on an approval the owner merges.
gates=()
if [[ " $(gh pr view "$number" --repo "$REPO" --json labels --jq '[.labels[].name] | join(" ")') " == *" needs-owner "* ]]; then
  gates+=("the owner added needs-owner.")
fi
guards=(-e "$ENGINE_OWNER_ONLY")
if [[ -n "$OWNER_ONLY_PATHS" ]]; then guards+=(-e "$OWNER_ONLY_PATHS"); fi
changed=$(gh pr diff "$number" --repo "$REPO" --name-only | grep -E "${guards[@]}" || true)
if [[ -n "$changed" ]]; then
  gates+=("it changes files that only the owner merges: $(tr '\n' ' ' <<<"$changed")")
fi

worktree=$project/review-$number
git_locked -C "$root" fetch -q origin dev "pull/$number/head"
prepare_worktree "$worktree" origin/dev
trap 'remove_worktree "$worktree"; release' EXIT

# The project checks what the review agent cannot, such as secrets or personal data in the history.
if ! run_hook pre-review "$worktree" >/dev/null 2>&1; then
  gates+=("the pre-review hook of the project found something. Run it locally.")
fi

set_agent_args review
verdict=$(
  cd "$worktree"
  claude -p "/minion:review-pr $number $head" "${agent_args[@]}" \
    --effort "$REVIEWER_EFFORT" \
    --max-budget-usd "$REVIEWER_BUDGET_USD" \
    --permission-mode default \
    --allowedTools "Read" "Glob" "Grep" "Agent" "Skill" \
    "Bash(git show:*)" "Bash(git diff:*)" "Bash(git log:*)" \
    "Bash(gh issue view:*)" "Bash(gh pr view:*)" "Bash(gh pr diff:*)" \
    "Bash(gh pr review $number --comment:*)" \
    "${REVIEWER_TOOLS[@]}" \
    | tail -n 1
) || verdict=""

# Only an exact approval of the commit that the review read can merge.
case "$verdict" in
  "VERDICT: APPROVE $head")
    current=$(gh pr view "$number" --repo "$REPO" --json headRefOid,baseRefName --jq '.baseRefName + " " + .headRefOid')
    if [[ "$current" != "dev $head" ]]; then
      echo "$REPO: pull request $number changed during the review. It stays in the queue."
      exit 0
    fi
    if ((${#gates[@]})); then
      set_pr_label "$number" needs-owner needs-review
      gh pr comment "$number" --repo "$REPO" --body "The review approved $head. Only the owner merges it, because $(IFS=';'; echo "${gates[*]}")" >/dev/null
      echo "$REPO: pull request $number: approved, for the owner to merge."
      notify owner "$REPO pull request $number needs you: the review approved it, and only you merge it, because $(IFS=';'; echo "${gates[*]}")" "$(pr_link "$number")"
      exit 0
    fi
    gh pr merge "$number" --repo "$REPO" --merge --match-head-commit "$head"
    gh pr edit "$number" --repo "$REPO" --remove-label needs-review >/dev/null
    echo "$REPO: pull request $number: merged into dev."
    notify all "$REPO pull request $number: merged into dev." "$(pr_link "$number")"
    if load_project "$REPO"; then deploy_dev; fi
    ;;
  "VERDICT: CHANGES")
    set_pr_label "$number" changes-requested needs-review
    echo "$REPO: pull request $number: changes requested."
    notify all "$REPO pull request $number: the review asked for changes." "$(pr_link "$number")"
    ;;
  "VERDICT: OWNER")
    set_pr_label "$number" needs-input needs-review
    echo "$REPO: pull request $number: for the owner."
    notify owner "$REPO pull request $number needs you: the review asks a person to decide." "$(pr_link "$number")"
    ;;
  *)
    hand_to_owner "the review ended without a clear verdict."
    ;;
esac
exit
}
