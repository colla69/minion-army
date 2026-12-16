# Finds the work that waits in one project. Source this file after lib.sh, and call load_project first.
# Each round looks once and hands the work out. A script that the owner runs by hand without a number
# looks with the same functions.

# The label is the guard: on a public repository, only the owner can set it.
ISSUE_LABEL=agent-ready

# Prints each open pull request into dev that the owner wrote, oldest first, as
# "kind<TAB>number<TAB>paths". The kind is fix, review or none, so one call finds the work of the
# fixers and of the reviewers. needs-owner changes nothing here, because it stops only the merge.
# A comment of the owner goes to the fix agent first, so a merge cannot pass over it.
# Without --label, --author and --search: gh would use GitHub search, which lags by minutes.
open_pulls() {
  OWNER=$OWNER gh pr list --repo "$REPO" --state open --base dev --limit 500 \
    --json number,author,isCrossRepository,labels,comments,reviews,files \
    --jq "$OWNER_COMMENT_WAITS"'[.[] | select(.author.login == env.OWNER) | select(.isCrossRepository | not)]
      | sort_by(.number) | .[] | [.labels[].name] as $names
      | [(if ($names | index("changes-requested")) or owner_comment_waits then "fix"
          elif $names | index("needs-review") then "review" else "none" end),
        .number, (.files | map(.path) | join(" "))] | @tsv'
}

# Guards a number that a script got: an open pull request into dev, from the owner, and not from a fork.
is_own_pull() { # pull request
  [[ "$(OWNER=$OWNER gh pr view "$1" --repo "$REPO" --json author,isCrossRepository,state,baseRefName \
    --jq '.author.login == env.OWNER and (.isCrossRepository | not) and .state == "OPEN" and .baseRefName == "dev"')" == true ]]
}

# Prints the pull requests that wait for corrections or for an answer to the owner, oldest first.
fix_jobs() { # most jobs to print, lines of open_pulls
  local kind number found=0
  while IFS=$'\t' read -r kind number _; do
    ((found < $1)) || break
    [[ "$kind" == fix ]] || continue
    is_claimed "pr $number" && continue
    echo "$number"
    found=$((found + 1))
  done <<<"$2"
}

# Prints the pull requests that can get a review now, oldest first.
review_jobs() { # most jobs to print, lines of open_pulls
  local kind number paths found=0 held_paths
  held_paths=$(paths_on_hold "$2")
  while IFS=$'\t' read -r kind number paths; do
    ((found < $1)) || break
    [[ "$kind" == review ]] || continue
    is_claimed "pr $number" && continue
    on_hold "$number" "$paths" "$held_paths" && continue
    ci_waits "$number" && continue
    echo "$number"
    found=$((found + 1))
  done <<<"$2"
}

# Prints the issues that a worker can start now, oldest first. An issue whose branch could not be set
# up comes last, so it cannot keep a slot from the issues behind it.
issue_jobs() { # most jobs to print, skipped issues...
  local candidate candidates ready=() failed_before=() found=0 skipped=" ${*:2} "
  candidates=$(OWNER=$OWNER LABEL=$ISSUE_LABEL gh issue list --repo "$REPO" --state open --limit 500 \
    --json number,author,labels --jq '[.[] | select(.author.login == env.OWNER) | [.labels[].name] as $names
      | select(($names | index(env.LABEL)) and ($names | index("in-progress") | not)
        and ($names | index("needs-input") | not))] | sort_by(.number) | .[].number') || return 1
  for candidate in $candidates; do
    if [[ -e "$(setup_failed_marker "$candidate")" ]]; then failed_before+=("$candidate"); else ready+=("$candidate"); fi
  done
  for candidate in "${ready[@]}" "${failed_before[@]}"; do
    ((found < $1)) || break
    [[ "$skipped" == *" $candidate "* ]] && continue
    is_claimed "issue $candidate" && continue
    # A failed lookup prints no count, so the issue counts as blocked until the next round.
    [[ "$(unfinished_blockers "$candidate")" == 0 ]] || continue
    echo "$candidate"
    found=$((found + 1))
  done
}

# The file that marks an issue whose branch could not be set up.
setup_failed_marker() { echo "$project/skip-notified-$1"; } # issue

# Prints the number of blockers of an issue that are not done. A blocker is done when it is closed or
# has the label on-dev, because GitHub closes an issue only when its change reaches the release branch.
unfinished_blockers() { # issue
  gh api "repos/$REPO/issues/$1/dependencies/blocked_by?per_page=100" --jq \
    '[.[] | select(.state == "open" and ((.labels | map(.name) | index("on-dev")) | not))] | length'
}

# A pull request with a merge conflict holds back each newer pull request that changes one of its files.
# Without the hold, newer pull requests merge while the fix agent merges dev, and the conflict comes back.
# The hold ends when the pull request has no conflict, is closed, or after CONFLICT_HOLD_HOURS, so one
# stuck pull request cannot stop the queue. A file conflict-N in the project folder marks the hold.
CONFLICT_HOLD_HOURS=3

# Prints the held paths as "number<TAB>paths" lines, and removes the holds that ended.
paths_on_hold() { # lines of open_pulls
  local marker held paths
  for marker in "$project"/conflict-*; do
    [[ -e "$marker" ]] || continue
    held=${marker##*-}
    paths=$(awk -F '\t' -v held="$held" '$2 == held { print $3 }' <<<"$1")
    if [[ -z "$paths" || -n "$(find "$marker" -mmin +$((CONFLICT_HOLD_HOURS * 60)))" ]]; then
      rm -f "$marker"
      continue
    fi
    printf '%s\t%s\n' "$held" "$paths"
  done
}

on_hold() { # pull request, its paths separated by spaces, lines of paths_on_hold
  local held paths path
  while IFS=$'\t' read -r held paths; do
    [[ -n "$held" ]] && ((held < $1)) || continue
    for path in $paths; do
      if [[ " $2 " == *" $path "* ]]; then
        echo "$REPO: pull request $1 waits for pull request $held (merge conflict)." >&2
        return 0
      fi
    done
  done <<<"$3"
  return 1
}

# A pull request whose CI waits or never started keeps no place at the head of the queue: the review
# takes the next one. CI that has not started CI_MISSING_MINUTES after the newest commit never will,
# for example after an outage of GitHub Actions, so the owner hears about it.
CI_MISSING_MINUTES=30

ci_buckets() { # pull request; prints the states of the required checks, such as "pass" or "fail pending"
  gh pr checks "$1" --repo "$REPO" --required --json bucket --jq '[.[].bucket] | unique | join(" ")' 2>/dev/null || true
}

has_conflict() { # pull request
  [[ "$(gh pr view "$1" --repo "$REPO" --json mergeable --jq .mergeable)" == CONFLICTING ]]
}

ci_waits() { # pull request
  local buckets committed
  buckets=$(ci_buckets "$1")
  if [[ "$buckets" == *pending* ]]; then
    echo "$REPO: pull request $1 waits for CI." >&2
    return 0
  fi
  [[ -z "$buckets" ]] || return 1
  # GitHub runs no CI on a pull request with a conflict. The review sends it to the fix agent at once.
  if has_conflict "$1"; then return 1; fi
  committed=$(gh pr view "$1" --repo "$REPO" --json commits --jq '.commits[-1].committedDate' || true)
  if [[ -z "$committed" ]] || (($(date +%s) - $(epoch_of "$committed") < CI_MISSING_MINUTES * 60)); then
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
