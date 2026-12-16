#!/usr/bin/env bash
# Adds the label on-dev to each open issue that a pull request merged into dev names with "Closes #N".
# GitHub closes such an issue only when the change reaches main, so the label shows what the owner can try.
# A pull request from a branch issue-N that does not name "Closes #N" did only a part of issue N. That
# issue gets needs-input, so the rest of it is not forgotten.
# It labels the issues of each pull request once, so the owner can remove the label, and it tells the
# owner about each issue it labels. It never calls Claude.
# Usage: MINION_REPO=owner/name scripts/label-merged-issues.sh
{ # Bash reads this block in full before it runs it, so a change to this file during a run cannot break the run.
set -euo pipefail

LABEL=on-dev

source "$(dirname "$0")/lib.sh"
take_lock housekeeping
if ! load_project "${MINION_REPO:?Set MINION_REPO to owner/name.}"; then
  echo "$MINION_REPO takes no part."
  exit 0
fi

# An open issue with none of the loop's labels: no agent takes it, and nothing tells the owner about it.
is_forgotten() { # issue
  local forgotten
  forgotten=$(gh issue view "$1" --repo "$REPO" --json state,labels --jq '.state == "OPEN" and
    ([.labels[].name] | any(IN("agent-ready", "in-progress", "needs-input", "on-dev")) | not)' </dev/null) || exit 1
  [[ "$forgotten" == true ]]
}

seen=$project/on-dev-seen
touch "$seen"

merged=$(gh pr list --repo "$REPO" --base dev --state merged --limit 50 --json number,body,headRefName,isCrossRepository --jq '
  sort_by(.number) | .[]
  | (if .isCrossRepository then null else (.headRefName | capture("^issue-(?<issue>[0-9]+)(-|$)").issue) end // 0) as $worked_on
  | "\(.number) \($worked_on) \([.body | scan("(?i)\\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?):?\\s+#([0-9]+)") | .[0]] | unique | join(" "))"')

open_issues=
while read -r pull_request worked_on issues; do
  [[ -n "$pull_request" ]] || continue
  grep -qx "$pull_request" "$seen" && continue
  for issue in $issues; do
    # gh issue list leaves out pull requests, so a number that names a pull request gets no label.
    [[ -n "$open_issues" ]] || open_issues=" $(gh issue list --repo "$REPO" --state open --limit 500 \
      --json number --jq '[.[].number] | join(" ")' </dev/null) "
    if [[ "$open_issues" == *" $issue "* ]]; then
      gh issue edit "$issue" --repo "$REPO" --add-label "$LABEL" </dev/null >/dev/null
      echo "Issue $issue: $LABEL (pull request $pull_request)."
      notify owner "$REPO issue $issue is on dev: you can try it." "$(issue_link "$issue")"
    fi
  done
  if [[ "$worked_on" != 0 && " $issues " != *" $worked_on "* ]] && is_forgotten "$worked_on"; then
    gh issue comment "$worked_on" --repo "$REPO" --body "Pull request #$pull_request did only a part of this issue, and it is on \`dev\` now. The pull request names what is left. For the rest, remove \`needs-input\` and add \`agent-ready\`. If nothing is left, close the issue." </dev/null >/dev/null
    gh issue edit "$worked_on" --repo "$REPO" --add-label needs-input </dev/null >/dev/null
    echo "Issue $worked_on: needs-input (pull request $pull_request did only a part)."
    notify owner "$REPO issue $worked_on needs you: pull request $pull_request did only a part of it." "$(issue_link "$worked_on")"
  fi
  # A failed call stops the script before this line, so the next round tries this pull request again.
  echo "$pull_request" >>"$seen"
done <<<"$merged"
exit
}
